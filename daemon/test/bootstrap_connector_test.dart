import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/net/bootstrap_connector.dart';

void main() {
  group('shortConnectError', () {
    test('keeps the OS message and code, not the address and port', () {
      final error = SocketException(
        'Connection refused',
        osError: const OSError('Connection refused.\r\n', 10061),
        address: InternetAddress('192.0.2.1'),
        port: 443,
      );
      expect(shortConnectError(error), 'Connection refused (10061)');
    });

    test('names a timeout by its step', () {
      expect(
        shortConnectError(
          TimeoutException('connect', const Duration(seconds: 2)),
        ),
        'timeout connect',
      );
    });

    test('a TLS error keeps its type and message', () {
      expect(
        shortConnectError(const HandshakeException('Connection terminated')),
        'HandshakeException: Connection terminated',
      );
    });
  });

  test('when every address fails, the error names each address once and the '
      'same error once (readable engine log, 2026-12-14)', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = server.port;
    await server.close();
    final connector = BootstrapConnector(
      addresses: ['127.0.0.1', '127.0.0.2', '127.0.0.3'],
      timeoutPerAddress: const Duration(milliseconds: 150),
    );

    final task = await connector.call(
      Uri.parse('http://doh.test.invalid:$port/'),
      null,
      null,
    );
    Object? failure;
    try {
      (await task.socket).destroy();
    } on SocketException catch (e) {
      failure = e;
    }

    final message = (failure! as SocketException).message;
    expect(message, startsWith('no bootstrap address reachable for '));
    for (final ip in ['127.0.0.1', '127.0.0.2', '127.0.0.3']) {
      expect(ip.allMatches(message), hasLength(1), reason: message);
    }
    expect(message, isNot(contains('address =')));
    expect(message, isNot(contains('SocketException')));
  });
}
