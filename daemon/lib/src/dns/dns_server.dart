import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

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
  );

  /// Default bound of [bind]'s `maxPendingQueries` (decision 015, F15).
  static const int defaultMaxPendingQueries = 1000;

  /// Binds UDP and TCP on every address of [addresses], on [port]. With port
  /// 0, a free port is picked (the same one for every socket). Throws a
  /// [SocketException] if any socket cannot be bound; nothing stays open.
  ///
  /// At most [maxPendingQueries] queries (UDP and TCP together) wait for an
  /// answer; beyond, a query gets SERVFAIL at once instead of waiting, so a
  /// flood cannot make the daemon pile up work and memory (decision 015,
  /// F15).
  static Future<DnsServer> bind({
    required DnsResolver resolver,
    required List<InternetAddress> addresses,
    required int port,
    Duration tcpIdleTimeout = const Duration(seconds: 10),
    int maxTcpConnections = 64,
    int maxPendingQueries = defaultMaxPendingQueries,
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
          final socket = await RawDatagramSocket.bind(
            address,
            chosen,
            reuseAddress: Platform.isMacOS,
          );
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
      );
      udp.forEach(server._serveUdp);
      tcp.forEach(server._serveTcp);
      return server;
    }
  }

  final DnsResolver resolver;

  /// The bound port (useful when 0 was requested).
  final int port;
  final Duration tcpIdleTimeout;
  final int _maxTcpConnections;
  final int _maxPendingQueries;

  final _udpSockets = <RawDatagramSocket>[];
  final _tcpServers = <ServerSocket>[];
  final _tcpClients = <Socket>{};
  bool _closed = false;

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
    _udpSockets.add(socket);
    socket.listen(
      (event) {
        if (event != RawSocketEvent.read) return;
        Datagram? datagram;
        while ((datagram = socket.receive()) != null) {
          final d = datagram!;
          unawaited(_answerUdp(socket, d));
        }
      },
      // Windows reports ICMP "port unreachable" from a previous send as an
      // error on the socket: ignore, the server must keep running.
      onError: (Object _) {},
    );
  }

  Future<void> _answerUdp(RawDatagramSocket socket, Datagram datagram) async {
    final response = await _resolve(datagram.data, DnsTransport.udp);
    if (response == null || _closed) return;
    try {
      socket.send(response, datagram.address, datagram.port);
    } on SocketException {
      // Client gone: nothing to do.
    }
  }

  void _serveTcp(ServerSocket server) {
    _tcpServers.add(server);
    server.listen((client) {
      if (_tcpClients.length >= _maxTcpConnections) {
        client.destroy();
        return;
      }
      _tcpClients.add(client);
      _TcpConnection(this, client).start();
    }, onError: (Object _) {});
  }

  /// Stops listening and closes every connection.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final s in _udpSockets) {
      s.close();
    }
    for (final s in _tcpServers) {
      await s.close();
    }
    for (final c in _tcpClients.toList()) {
      c.destroy();
    }
    _tcpClients.clear();
  }
}

/// One TCP client: 2-byte length-prefixed messages (RFC 1035 §4.2.2,
/// RFC 7766), several queries per connection, answered as they complete.
final class _TcpConnection {
  _TcpConnection(this._server, this._socket);

  final DnsServer _server;
  final Socket _socket;
  final _buffer = BytesBuilder();
  Timer? _idle;
  int _pending = 0;

  void start() {
    // A write to a client that already hung up fails later, through `done`
    // ("Broken pipe"). Unobserved, that error would stop the whole daemon:
    // any local process could kill it with a few TCP queries.
    unawaited(_socket.done.then<void>((_) {}, onError: (Object _) => _close()));
    _resetIdle();
    _socket.listen(
      _onData,
      onError: (Object _) => _close(),
      onDone: _close,
      cancelOnError: true,
    );
  }

  void _onData(Uint8List data) {
    _buffer.add(data);
    var bytes = _buffer.takeBytes();
    while (bytes.length >= 2) {
      final length = (bytes[0] << 8) | bytes[1];
      if (bytes.length < 2 + length) break;
      final message = Uint8List.sublistView(bytes, 2, 2 + length);
      bytes = Uint8List.sublistView(bytes, 2 + length);
      unawaited(_answer(Uint8List.fromList(message)));
    }
    _buffer.add(bytes);
    _resetIdle();
  }

  Future<void> _answer(Uint8List message) async {
    _pending++;
    try {
      final response = await _server._resolve(message, DnsTransport.tcp);
      if (response == null || _server._closed) return;
      _socket
        ..add([(response.length >> 8) & 0xFF, response.length & 0xFF])
        ..add(response);
    } on Object {
      _close();
    } finally {
      _pending--;
      _resetIdle();
    }
  }

  void _resetIdle() {
    _idle?.cancel();
    _idle = Timer(_server.tcpIdleTimeout, () {
      if (_pending == 0) _close();
    });
  }

  void _close() {
    _idle?.cancel();
    _server._tcpClients.remove(_socket);
    _socket.destroy();
  }
}
