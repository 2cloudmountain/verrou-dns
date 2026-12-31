import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:verroudns_app/src/api/credentials.dart';
import 'package:verroudns_app/src/api/events_connection.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

/// The WebSocket client against a local server that plays the engine.
void main() {
  late HttpServer server;
  late List<HttpHeaders> upgrades;
  late List<WebSocket> sockets;
  late StreamController<String> received;

  setUp(() async {
    upgrades = [];
    sockets = [];
    received = StreamController<String>.broadcast();
    server = (await HttpServer.bind(InternetAddress.loopbackIPv4, 0))
      ..listen((request) async {
        upgrades.add(request.headers);
        if (request.uri.path != kEventsPath ||
            request.headers.value('authorization') != 'Bearer t0k3n') {
          request.response.statusCode = HttpStatus.unauthorized;
          await request.response.close();
          return;
        }
        final socket = await WebSocketTransformer.upgrade(request);
        sockets.add(socket);
        socket
          ..add(jsonEncode(StateChanged(engineStatus()).toJson()))
          ..listen((m) => received.add(m as String));
      });
  });

  tearDown(() async {
    for (final s in sockets) {
      await s.close();
    }
    await server.close(force: true);
    await received.close();
  });

  // The client can see the link open before the server side has stored its
  // socket (seen on Windows): wait for the server rather than assume it.
  Future<void> serverSockets(int count) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (sockets.length < count) {
      if (DateTime.now().isAfter(deadline)) {
        fail('${sockets.length} server socket(s), $count expected');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  WebSocketEventsConnection connect() {
    final events = WebSocketEventsConnection(
      CredentialsSource(
        port: server.port,
        candidateFiles: const ['client.token'],
        readFile: (_) => 't0k3n',
      ),
      maxRetryDelay: const Duration(milliseconds: 200),
    );
    addTearDown(events.close);
    return events;
  }

  test('connects with the token and decodes the events', () async {
    final events = connect();
    final first = events.events.first;
    events.start();

    final event = await first.timeout(const Duration(seconds: 5));

    expect(event, isA<StateChanged>());
    expect(events.isConnected, isTrue);
    expect(upgrades.single.value('authorization'), 'Bearer t0k3n');
    expect(upgrades.single.value('origin'), isNull);
  });

  test('sends each challenge event as one JSON message', () async {
    final events = connect();
    final connected = events.connectionChanges.firstWhere((c) => c);
    events.start();
    await connected.timeout(const Duration(seconds: 5));
    final messages = received.stream.take(3).toList();

    expect(events.send(const ChallengeKey('s1', 'a')), isTrue);
    expect(events.send(const ChallengeBackspace('s1')), isTrue);
    expect(events.send(const ChallengePaste('s1')), isTrue);

    final decoded = [
      for (final m in await messages.timeout(const Duration(seconds: 5)))
        ChallengeCommand.fromJson(jsonDecode(m) as Map<String, Object?>),
    ];
    expect(decoded[0], isA<ChallengeKey>());
    expect((decoded[0] as ChallengeKey).character, 'a');
    expect(decoded[1], isA<ChallengeBackspace>());
    expect(decoded[2], isA<ChallengePaste>());
  });

  test('reports the lost link, refuses to send, then connects again', () async {
    final events = connect();
    final changes = <bool>[];
    events.connectionChanges.listen(changes.add);
    final connected = events.connectionChanges.firstWhere((c) => c);
    events.start();
    await connected.timeout(const Duration(seconds: 5));

    await serverSockets(1);
    final lost = events.connectionChanges.firstWhere((c) => !c);
    await sockets.single.close();
    await lost.timeout(const Duration(seconds: 5));
    expect(events.send(const ChallengeKey('s1', 'a')), isFalse);

    await events.connectionChanges
        .firstWhere((c) => c)
        .timeout(const Duration(seconds: 5));
    expect(changes, [true, false, true]);
    await serverSockets(2);
    expect(sockets, hasLength(2));
  });

  test('a link open after its time limit is closed', () async {
    final slow = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => slow.close(force: true));
    final late = Completer<WebSocket>();
    slow.listen((request) async {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final socket = await WebSocketTransformer.upgrade(request);
      if (!late.isCompleted) late.complete(socket);
    });
    final events = WebSocketEventsConnection(
      CredentialsSource(
        port: slow.port,
        candidateFiles: const ['client.token'],
        readFile: (_) => 't0k3n',
      ),
      maxRetryDelay: const Duration(seconds: 30),
      connectTimeout: const Duration(milliseconds: 200),
    );
    addTearDown(events.close);
    events.start();

    final socket = await late.future.timeout(const Duration(seconds: 5));
    await socket.drain<void>().timeout(const Duration(seconds: 5));
    expect(events.isConnected, isFalse);
  });
}
