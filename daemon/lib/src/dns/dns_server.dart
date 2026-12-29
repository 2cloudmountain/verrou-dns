import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/dns/dns_resolver.dart';

/// Local DNS server: UDP and TCP on the given addresses and port (PLAN §5.1).
///
/// The port is configurable so tests run on a random high port, without
/// admin rights. In production: `127.0.0.1:53` and `[::1]:53`.
final class DnsServer {
  DnsServer._(
    this.resolver,
    this.port,
    this.tcpIdleTimeout,
    this._maxTcpConnections,
    this._maxPendingQueries,
    this._log,
    this._onError,
  );

  /// Default bound of [bind]'s `maxPendingQueries` (decision 015, F15).
  static const int defaultMaxPendingQueries = 1000;

  /// Datagrams read in a row before anything else may run.
  static const _udpBatch = 64;

  /// Binds UDP and TCP on every address of [addresses], on [port]. With port
  /// 0, a free port is picked (the same one for every socket). Throws a
  /// [SocketException] if any socket cannot be bound; nothing stays open.
  ///
  /// At most [maxPendingQueries] queries (UDP and TCP together) wait for an
  /// answer; beyond, a query gets SERVFAIL at once instead of waiting, so a
  /// flood cannot make the daemon pile up work and memory (decision 015,
  /// F15).
  ///
  /// A socket the system closes later is opened again; [onError] gets the
  /// problem as long as that fails, then `null`.
  static Future<DnsServer> bind({
    required DnsResolver resolver,
    required List<InternetAddress> addresses,
    required int port,
    Duration tcpIdleTimeout = const Duration(seconds: 10),
    int maxTcpConnections = 64,
    int maxPendingQueries = defaultMaxPendingQueries,
    void Function(String message)? log,
    void Function(String? error)? onError,
  }) async {
    if (addresses.isEmpty) {
      throw ArgumentError.value(addresses, 'addresses', 'is empty');
    }
    // A random port may be free for UDP but taken for TCP: retry a few times.
    for (var attempt = 0; ; attempt++) {
      final udp = <RawDatagramSocket>[];
      final tcp = <ServerSocket>[];
      var chosen = port;
      try {
        for (final address in addresses) {
          // Windows: reuseAddress false, a conflict on the port must fail,
          // not share the port with another DNS server (spike S6, M5).
          // macOS: SO_REUSEADDR (BSD semantics) lets the daemon bind
          // 127.0.0.1:53 even when a user program holds *:53, and the
          // precise address wins; two identical binds still fail (decision
          // 015, F8, to check in the VM: M-17).
          final socket = await _bindUdp(address, chosen);
          udp.add(socket);
          chosen = socket.port;
          tcp.add(await ServerSocket.bind(address, chosen));
        }
      } on SocketException {
        for (final s in udp) {
          s.close();
        }
        for (final s in tcp) {
          await s.close();
        }
        if (port == 0 && attempt < 5) continue;
        rethrow;
      }
      final server = DnsServer._(
        resolver,
        chosen,
        tcpIdleTimeout,
        maxTcpConnections,
        maxPendingQueries,
        log ?? (_) {},
        onError ?? (_) {},
      );
      udp.forEach(server._serveUdp);
      tcp.forEach(server._serveTcp);
      return server;
    }
  }

  static Future<RawDatagramSocket> _bindUdp(
    InternetAddress address,
    int port,
  ) => RawDatagramSocket.bind(address, port, reuseAddress: Platform.isMacOS);

  final DnsResolver resolver;

  /// The bound port (useful when 0 was requested).
  final int port;
  final Duration tcpIdleTimeout;
  final int _maxTcpConnections;
  final int _maxPendingQueries;
  final void Function(String message) _log;
  final void Function(String? error) _onError;

  final _udpSockets = <InternetAddress, RawDatagramSocket>{};
  final _tcpServers = <InternetAddress, ServerSocket>{};

  /// The least recently active first.
  final _tcpClients = <_TcpConnection>{};
  bool _closed = false;

  /// Sockets being opened again (« UDP 127.0.0.1 »).
  final _lost = <String>{};

  /// Those already logged: one line each, not one per loss.
  final _reported = <String>{};

  /// Queries waiting for their answer, UDP and TCP together.
  int _pending = 0;

  /// Answers [message], or SERVFAIL at once when too many queries are
  /// already waiting. `null`: nothing to send back.
  Future<Uint8List?> _resolve(Uint8List message, DnsTransport transport) async {
    if (_pending >= _maxPendingQueries) return _servFail(message);
    _pending++;
    try {
      return await resolver.resolve(message, transport);
    } on Object {
      // The resolver does not throw; if it ever did, the error must not
      // escape (it would stop the daemon). Fail-closed.
      return _servFail(message);
    } finally {
      _pending--;
    }
  }

  static Uint8List? _servFail(Uint8List message) {
    try {
      return DnsQuery.parse(message).emptyResponse(DnsRcode.servFail);
    } on DnsFormatException {
      return null;
    }
  }

  void _serveUdp(RawDatagramSocket socket) {
    final address = socket.address;
    _udpSockets[address] = socket;
    socket.listen(
      (event) {
        if (event != RawSocketEvent.read) return;
        for (var i = 0; i < _udpBatch; i++) {
          final datagram = socket.receive();
          if (datagram == null) return;
          unawaited(_answerUdp(address, datagram));
        }
        // A local program that sends faster than this reads must not hold the
        // whole engine: the timers and the other sockets get their turn, and
        // the system drops what does not fit in its buffer meanwhile.
        socket.readEventsEnabled = false;
        Timer.run(() {
          if (!_closed && identical(_udpSockets[address], socket)) {
            socket.readEventsEnabled = true;
          }
        });
      },
      // Windows reports ICMP "port unreachable" from a previous send as an
      // error on the socket: the server must keep running.
      onError: (Object _) {},
      // dart:io closes the socket after any error, a failed send included.
      onDone: () => unawaited(
        _reopen(
          'UDP ${address.address}',
          () async => _serveUdp(await _bindUdp(address, port)),
        ),
      ),
    );
    if (_closed) socket.close();
  }

  /// Opens a lost socket again, every second until it works: without it,
  /// nothing would answer any more.
  Future<void> _reopen(String what, Future<void> Function() open) async {
    if (_closed) return;
    if (_reported.add(what)) {
      _log('DNS local : $what interrompu par le système, réouverture.');
    }
    _lost.add(what);
    while (!_closed) {
      try {
        await open();
        _lost.remove(what);
        if (_lost.isEmpty) _onError(null);
        return;
      } on SocketException catch (e) {
        _onError(
          'DNS local : $what interrompu (${e.osError?.message ?? e.message})',
        );
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
  }

  /// Closes the listening sockets as an error of the system does.
  @visibleForTesting
  Future<void> loseSockets() async {
    for (final socket in _udpSockets.values.toList()) {
      socket.close();
    }
    for (final server in _tcpServers.values.toList()) {
      await server.close();
    }
  }

  Future<void> _answerUdp(InternetAddress address, Datagram datagram) async {
    final response = await _resolve(datagram.data, DnsTransport.udp);
    if (response == null || _closed) return;
    try {
      // The socket of now: the first one may have been replaced meanwhile.
      _udpSockets[address]?.send(response, datagram.address, datagram.port);
    } on SocketException {
      // Client gone: nothing to do.
    }
  }

  void _serveTcp(ServerSocket server) {
    final address = server.address;
    _tcpServers[address] = server;
    server.listen(
      (client) {
        if (!_closed && _tcpClients.length >= _maxTcpConnections) {
          // Full: a connection waiting for nothing makes room, otherwise a
          // few silent ones would keep every other client out.
          _tcpClients.where((c) => c.isIdle).firstOrNull?.close();
        }
        if (_closed || _tcpClients.length >= _maxTcpConnections) {
          client.destroy();
          return;
        }
        _TcpConnection(this, client).start();
      },
      onError: (Object _) {},
      onDone: () => unawaited(
        _reopen(
          'TCP ${address.address}',
          () async => _serveTcp(await ServerSocket.bind(address, port)),
        ),
      ),
    );
    if (_closed) unawaited(server.close());
  }

  /// Stops listening and closes every connection.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final s in _udpSockets.values) {
      s.close();
    }
    for (final s in _tcpServers.values) {
      await s.close();
    }
    for (final c in _tcpClients.toList()) {
      c.close();
    }
  }
}

/// One TCP client: 2-byte length-prefixed messages (RFC 1035 §4.2.2,
/// RFC 7766), several queries per connection, answered as they complete.
///
/// Reads nothing more while [_maxPending] queries wait for their answer or
/// [_maxUnsent] bytes for the client: one that asks and never reads would
/// otherwise fill the memory.
final class _TcpConnection {
  _TcpConnection(this._server, this._socket);

  static const _maxPending = 64;
  static const int _maxUnsent = 256 * 1024;

  final DnsServer _server;
  final Socket _socket;
  late final StreamSubscription<Uint8List> _reading;

  /// Received, not handled yet.
  Uint8List _received = Uint8List(0);

  /// Answers waiting for the socket, and their size with those being sent.
  final _outbox = <Uint8List>[];
  int _unsent = 0;
  bool _sending = false;

  Timer? _idle;
  int _pending = 0;
  bool _closed = false;

  /// The client sent all its queries, and may still wait for the answers.
  bool _ended = false;

  /// Waits for no answer.
  bool get isIdle => _pending == 0 && _unsent == 0;

  bool get _full => _pending >= _maxPending || _unsent >= _maxUnsent;

  void start() {
    // A write to a client that already hung up fails later, through `done`
    // ("Broken pipe"). Unobserved, that error would stop the whole daemon:
    // any local process could kill it with a few TCP queries.
    unawaited(_socket.done.then<void>((_) {}, onError: (Object _) => close()));
    _active();
    _reading = _socket.listen(
      _onData,
      onError: (Object _) => close(),
      onDone: () {
        _ended = true;
        _closeIfOver();
      },
      cancelOnError: true,
    );
  }

  void _onData(Uint8List data) {
    _received = _received.isEmpty
        ? data
        : (BytesBuilder(copy: false)
                ..add(_received)
                ..add(data))
              .takeBytes();
    _handleReceived();
  }

  /// Answers the complete messages received, as long as there is room.
  void _handleReceived() {
    var bytes = _received;
    while (!_closed && !_full && bytes.length >= 2) {
      final length = (bytes[0] << 8) | bytes[1];
      if (bytes.length < 2 + length) break;
      final message = Uint8List.fromList(
        Uint8List.sublistView(bytes, 2, 2 + length),
      );
      bytes = Uint8List.sublistView(bytes, 2 + length);
      // Only a whole message counts as activity: one byte now and then must
      // not keep the connection.
      _active();
      unawaited(_answer(message));
    }
    _received = bytes;
    if (_closed) return;
    if (_full && !_reading.isPaused) {
      _reading.pause();
    } else if (!_full && _reading.isPaused) {
      _reading.resume();
    }
  }

  Future<void> _answer(Uint8List message) async {
    _pending++;
    final response = await _server._resolve(message, DnsTransport.tcp);
    _pending--;
    if (_closed) return;
    if (response != null) {
      // The length and the message in one write (RFC 7766 §8).
      final framed = Uint8List(2 + response.length)
        ..[0] = response.length >> 8
        ..[1] = response.length & 0xFF
        ..setRange(2, 2 + response.length, response);
      _outbox.add(framed);
      _unsent += framed.length;
      if (!_sending) unawaited(_send());
    }
    _active();
    _handleReceived();
    _closeIfOver();
  }

  /// Sends the answers, at the pace of the client.
  Future<void> _send() async {
    _sending = true;
    try {
      while (_outbox.isNotEmpty) {
        var size = 0;
        for (final part in _outbox) {
          _socket.add(part);
          size += part.length;
        }
        _outbox.clear();
        await _socket.flush();
        if (_closed) return;
        _unsent -= size;
        _active();
        _handleReceived();
      }
    } on Object {
      close(); // Client gone.
    } finally {
      _sending = false;
    }
    _closeIfOver();
  }

  void _closeIfOver() {
    if (_ended && isIdle) close();
  }

  /// Something was achieved: the idle time starts again.
  void _active() {
    if (_closed) return;
    _server._tcpClients
      ..remove(this)
      ..add(this);
    _idle?.cancel();
    _idle = Timer(_server.tcpIdleTimeout, () {
      if (_pending == 0) close();
    });
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _idle?.cancel();
    _server._tcpClients.remove(this);
    _socket.destroy();
  }
}
