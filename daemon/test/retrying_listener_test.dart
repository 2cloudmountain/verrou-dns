import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/net/retrying_listener.dart';

/// Real sockets on 127.0.0.1 and random high ports.
void main() {
  late List<String> logs;
  late List<String?> errors;
  late List<void Function()> lost;

  RetryingListener<ServerSocket> listenerOn(int port, {Duration? retryEvery}) =>
      RetryingListener<ServerSocket>(
        name: 'API locale',
        port: port,
        open: (onLost) {
          lost.add(onLost);
          return ServerSocket.bind(InternetAddress.loopbackIPv4, port);
        },
        shut: (server) => server.close(),
        log: logs.add,
        onError: errors.add,
        retryEvery: retryEvery,
      );

  setUp(() {
    logs = [];
    errors = [];
    lost = [];
  });

  Future<void> until(bool Function() check) async {
    for (var i = 0; i < 250 && !check(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(check(), isTrue);
  }

  test('a taken port is reported once, then used when it is free', () async {
    final squatter = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final listener = listenerOn(
      squatter.port,
      retryEvery: const Duration(milliseconds: 20),
    );
    addTearDown(listener.close);

    expect(await listener.start(), isTrue, reason: 'the engine goes on');
    expect(listener.server, isNull);
    expect(errors.single, contains('port ${squatter.port} indisponible'));

    await until(() => errors.length > 2);
    expect(logs, hasLength(1), reason: 'one line, not one per try');

    await squatter.close();
    await until(() => listener.server != null);
    expect(errors.last, isNull);
    expect(logs.last, contains('enfin disponible'));
  });

  test('without retry, a taken port ends the start', () async {
    final squatter = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(squatter.close);
    final listener = listenerOn(squatter.port);

    expect(await listener.start(), isFalse);
    expect(listener.lastError, contains('indisponible'));
  });

  test('a lost server is opened again, a closed one is not', () async {
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    final listener = listenerOn(
      port,
      retryEvery: const Duration(milliseconds: 20),
    );
    await listener.start();
    final first = listener.server;

    lost.last();
    await until(() => listener.server != null && listener.server != first);

    await listener.close();
    lost.last();
    await pumpEventQueue();
    expect(listener.server, isNull);
    await expectLater(
      Socket.connect(InternetAddress.loopbackIPv4, port),
      throwsA(isA<SocketException>()),
    );
  });
}
