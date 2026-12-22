import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/net/raw_socket_adapter.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

/// 2026-12-21: the installed engine ran out of file descriptors (launchd
/// allows 256) and every app lost DNS for hours. Each failure below left a
/// socket open for good. A local server that accepts TCP and never answers
/// (seen on the owner's network, decision 006 §8) counts the connections
/// the client still holds: they must all be closed.
void main() {
  late _SilentServer silent;

  setUp(() async => silent = await _SilentServer.start());
  tearDown(() => silent.close());

  group('a TLS handshake that never completes', () {
    test('is closed when its address times out', () async {
      final connector = BootstrapConnector(
        addresses: ['127.0.0.1'],
        timeoutPerAddress: const Duration(milliseconds: 150),
      );
      for (var i = 0; i < 5; i++) {
        final task = await connector.call(
          Uri.parse('https://dns.test.invalid:${silent.port}/'),
          null,
          null,
        );
        await expectLater(task.socket, throwsA(isA<SocketException>()));
      }
      expect(silent.accepted, 5);
      await silent.expectAllClosed();
    });

    test('is closed when the connection is cancelled', () async {
      final connector = BootstrapConnector(
        addresses: ['127.0.0.1'],
        timeoutPerAddress: const Duration(seconds: 30),
      );
      final task = await connector.call(
        Uri.parse('https://dns.test.invalid:${silent.port}/'),
        null,
        null,
      );
      final socket = task.socket.then<Object?>(
        (s) => s,
        onError: (Object e) {
          return e;
        },
      );
      await silent.waitAccepted(1);
      task.cancel();
      expect(await socket, isA<SocketException>());
      await silent.expectAllClosed();
    });
  });

  test('DoH calls that time out leave no socket open', () async {
    final upstream = DohUpstream(
      DohEndpoint(
        label: 'Silent',
        url: Uri.parse('http://doh.test.invalid:${silent.port}/abc123/PC'),
        bootstrapIps: ['127.0.0.1'],
      ),
      timeout: const Duration(milliseconds: 200),
    );
    addTearDown(upstream.close);
    for (var i = 0; i < 5; i++) {
      await expectLater(
        upstream.exchange(buildQuery('example.com', DnsType.a)),
        throwsA(isA<UpstreamException>()),
      );
    }
    expect(silent.accepted, greaterThanOrEqualTo(5));
    // Not upstream.close(): the engine keeps the upstream for months.
    await silent.expectAllClosed();
  });

  test('DoH calls that time out over TLS leave no socket open', () async {
    final upstream = DohUpstream(
      DohEndpoint(
        label: 'Silent',
        url: Uri.parse('https://doh.test.invalid:${silent.port}/abc123/PC'),
        bootstrapIps: ['127.0.0.1'],
      ),
      timeout: const Duration(milliseconds: 300),
      timeoutPerAddress: const Duration(milliseconds: 100),
    );
    addTearDown(upstream.close);
    for (var i = 0; i < 3; i++) {
      await expectLater(
        upstream.exchange(buildQuery('example.com', DnsType.a)),
        throwsA(isA<UpstreamException>()),
      );
    }
    expect(silent.accepted, greaterThanOrEqualTo(3));
    await silent.expectAllClosed();
  });

  test('a reset does not cancel a connection being opened by another call '
      '("connection cancelled", 2026-12-22)', () async {
    final logs = <String>[];
    final upstream = DohUpstream(
      DohEndpoint(
        label: 'Silent',
        url: Uri.parse('https://doh.test.invalid:${silent.port}/abc123/PC'),
        bootstrapIps: ['127.0.0.1'],
      ),
      timeout: const Duration(seconds: 1),
      timeoutPerAddress: const Duration(seconds: 5),
      debugLog: logs.add,
    );
    addTearDown(upstream.close);
    final call = expectLater(
      upstream.exchange(buildQuery('example.com', DnsType.a)),
      throwsA(isA<UpstreamException>()),
    );
    await silent.waitAccepted(1);
    upstream.resetConnections();
    await call;
    expect(logs, isNot(contains(contains('retrying'))));
    expect(silent.accepted, 1);
    await silent.expectAllClosed();
  });

  test('NextDNS API calls that time out leave no socket open', () async {
    final transport = IoHttpTransport(
      timeout: const Duration(milliseconds: 200),
      connectionFactory: BootstrapConnector(addresses: ['127.0.0.1']).call,
    );
    addTearDown(transport.close);
    for (var i = 0; i < 5; i++) {
      await expectLater(
        transport.send(
          HttpCall(
            method: 'GET',
            url: Uri.parse('http://api.test.invalid:${silent.port}/profiles'),
          ),
        ),
        throwsA(isA<TransportException>()),
      );
    }
    expect(silent.accepted, 5);
    await silent.expectAllClosed();
  });

  group('RawSocketAdapter', () {
    test('writes and reads a large payload in both directions '
        '(write buffering and read pauses)', () async {
      final echo = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(echo.close);
      echo.listen((s) => s.cast<List<int>>().pipe(s));
      final raw = await RawSocket.connect(
        InternetAddress.loopbackIPv4,
        echo.port,
      );
      final socket = RawSocketAdapter(raw);
      final payload = Uint8List.fromList(
        List.generate(4 * 1024 * 1024, (i) => i % 251),
      );

      final received = BytesBuilder(copy: false);
      final readAll = Completer<void>();
      late StreamSubscription<Uint8List> subscription;
      subscription = socket.listen((chunk) {
        received.add(chunk);
        // A slow reader: the adapter must stop reading meanwhile.
        subscription.pause(Future<void>.delayed(Duration.zero));
      }, onDone: readAll.complete);
      socket.add(payload);
      await socket.flush();
      await socket.close();
      await readAll.future.timeout(const Duration(seconds: 20));

      expect(received.length, payload.length);
      expect(received.takeBytes(), payload);
      await subscription.cancel();
      socket.destroy();
    });

    test('destroy closes the connection and ends both directions', () async {
      final raw = await RawSocket.connect(
        InternetAddress.loopbackIPv4,
        silent.port,
      );
      final socket = RawSocketAdapter(raw);
      final ended = Completer<void>();
      socket.listen((_) {}, onDone: ended.complete);
      await silent.waitAccepted(1);

      socket.destroy();

      await ended.future.timeout(const Duration(seconds: 2));
      await silent.expectAllClosed();
    });
  });
}

/// Accepts TCP, reads everything, never answers. Counts the connections
/// the client has not closed.
final class _SilentServer {
  _SilentServer._(this._server) {
    _server.listen((socket) {
      accepted++;
      _open.add(socket);
      socket.listen(
        (_) {},
        onDone: () {
          _open.remove(socket);
          socket.destroy();
        },
        onError: (Object _) {
          _open.remove(socket);
          socket.destroy();
        },
      );
    });
  }

  static Future<_SilentServer> start() async =>
      _SilentServer._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final ServerSocket _server;
  final _open = <Socket>{};
  int accepted = 0;

  int get port => _server.port;

  Future<void> waitAccepted(int count) async {
    for (var i = 0; i < 200 && accepted < count; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(accepted, greaterThanOrEqualTo(count));
  }

  /// Gives the client a moment, then expects every connection closed.
  Future<void> expectAllClosed() async {
    for (var i = 0; i < 300 && _open.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(_open, isEmpty, reason: 'connections the client left open');
  }

  Future<void> close() async {
    for (final s in _open) {
      s.destroy();
    }
    await _server.close();
  }
}
