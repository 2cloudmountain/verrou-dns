import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/engine_fakes.dart';

const token = 'test-token';
const adminToken = 'admin-token';

void main() {
  late EngineHarness h;
  late ApiServer api;
  late HttpClient http;

  setUp(() async {
    h = await EngineHarness.create();
    api = await ApiServer.bind(
      engine: h.engine,
      token: token,
      adminToken: adminToken,
      port: 0,
    );
    http = HttpClient();
  });

  tearDown(() async {
    http.close(force: true);
    await api.close();
    await h.dispose();
  });

  /// Sends a request; returns the status and the decoded body.
  Future<(int, JsonMap?)> call(
    String method,
    String path, {
    Object? body,
    String? bearer = token,
    Map<String, String> headers = const {},
  }) async {
    final request = await http.openUrl(
      method,
      Uri.parse('http://127.0.0.1:${api.port}$path'),
    );
    if (bearer != null) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
    }
    headers.forEach(request.headers.set);
    if (body != null) request.write(body is String ? body : jsonEncode(body));
    final response = await request.close();
    final text = await utf8.decodeStream(response);
    return (
      response.statusCode,
      text.isEmpty ? null : jsonDecode(text) as Map<String, Object?>,
    );
  }

  String errorCode(JsonMap? body) => ApiError.fromJson(body!).code;

  group('access checks', () {
    test('refuses a request without token or with a wrong one', () async {
      final (missing, body) = await call('GET', '/v1/status', bearer: null);
      final (wrong, _) = await call('GET', '/v1/status', bearer: 'nope');

      expect(missing, HttpStatus.unauthorized);
      expect(wrong, HttpStatus.unauthorized);
      expect(errorCode(body), ErrorCodes.unauthorized);
    });

    test('refuses a request from a web page (Origin header)', () async {
      final (status, body) = await call(
        'GET',
        '/v1/status',
        headers: {'Origin': 'https://evil.example'},
      );

      expect(status, HttpStatus.forbidden);
      expect(errorCode(body), ErrorCodes.forbiddenRequest);
    });

    test('refuses another Host (DNS rebinding)', () async {
      final (status, _) = await call(
        'GET',
        '/v1/status',
        headers: {'Host': 'evil.example:${api.port}'},
      );

      expect(status, HttpStatus.forbidden);
    });

    test('refuses a repeated Authorization header', () async {
      // Regression (robustness tests, 2026-12-13): `headers.value` threw on
      // a repeated header and the request ended in a 500.
      Future<String> raw(List<String> headers) async {
        final socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          api.port,
        );
        socket.write(
          'GET /v1/status HTTP/1.1\r\n${headers.join('\r\n')}\r\n'
          'Connection: close\r\n\r\n',
        );
        final answer = await utf8.decodeStream(socket);
        socket.destroy();
        return answer.split('\r\n').first;
      }

      final host = 'Host: 127.0.0.1:${api.port}';
      const auth = 'Authorization: Bearer $token';
      expect(await raw([host, auth]), 'HTTP/1.1 200 OK');
      // dart:io keeps the last Host header only.
      expect(
        await raw([host, 'Host: evil.example', auth]),
        'HTTP/1.1 403 Forbidden',
      );
      expect(await raw([host, auth, auth]), 'HTTP/1.1 401 Unauthorized');
      expect(
        await raw([host, auth, 'Authorization: Bearer nope']),
        'HTTP/1.1 401 Unauthorized',
      );
    });

    test('unknown path is 404, wrong method is 405', () async {
      final (unknown, body) = await call('GET', '/v1/nope');
      final (method, _) = await call('PUT', '/v1/status');

      expect(unknown, HttpStatus.notFound);
      expect(errorCode(body), ErrorCodes.notFound);
      expect(method, HttpStatus.methodNotAllowed);
    });

    test('unreadable JSON is 400', () async {
      final (status, body) = await call('POST', '/v1/blocks', body: '{ nope');

      expect(status, HttpStatus.badRequest);
      expect(errorCode(body), ErrorCodes.badRequest);
    });
  });

  group('endpoints', () {
    test('status and templates', () async {
      final (status, body) = await call('GET', '/v1/status');
      final (_, templates) = await call('GET', '/v1/templates');

      expect(status, HttpStatus.ok);
      expect(EngineStatus.fromJson(body!).mode, EngineMode.normal);
      expect(templateListFromJson(templates!).single.id, 'youtube');
    });

    test('block lifecycle and refusals with their HTTP status', () async {
      final (created, view) = await call(
        'POST',
        '/v1/blocks',
        body: CreateBlockRequest(
          id: 'yt',
          name: 'YouTube',
          domains: const ['youtube.com'],
        ).toJson(),
      );
      expect(created, HttpStatus.created);
      expect(BlockView.fromJson(view!).active, isTrue);

      final (locked, _) = await call(
        'POST',
        '/v1/blocks/yt/lock',
        body: LockRequest(
          duration: const Duration(minutes: 5),
          exitPolicy: ExitPolicy.none(),
        ).toJson(),
      );
      expect(locked, HttpStatus.ok);

      final (refused, error) = await call(
        'PATCH',
        '/v1/blocks/yt',
        body: UpdateBlockRequest(removeDomains: const ['youtube.com']).toJson(),
      );
      expect(refused, HttpStatus.conflict);
      expect(errorCode(error), ErrorCodes.lockForbidsRemoval);
      expect(ApiError.fromJson(error!).message, contains('youtube.com'));

      final (deleted, _) = await call('DELETE', '/v1/blocks/yt');
      expect(deleted, HttpStatus.conflict);

      final (missing, _) = await call('GET', '/v1/blocks/nope');
      expect(missing, HttpStatus.notFound);

      final (invalid, _) = await call(
        'POST',
        '/v1/blocks',
        body: {
          'name': 'X',
          'domains': ['not a domain'],
        },
      );
      expect(invalid, HttpStatus.badRequest);

      final (_, list) = await call('GET', '/v1/blocks');
      expect(blockListFromJson(list!).single.block.isLocked, isTrue);
    });

    test(
      'lock options: remove a suspended lock, exit with the password',
      () async {
        await call(
          'POST',
          '/v1/blocks',
          body: CreateBlockRequest(
            id: 'yt',
            name: 'YouTube',
            domains: const ['youtube.com'],
            schedule: WeeklySchedule({
              Weekday.monday: [TimeRange.parse('10:05', '10:08')],
            }),
          ).toJson(),
        );
        final (locked, view) = await call(
          'POST',
          '/v1/blocks/yt/lock',
          body: LockRequest(
            mode: LockMode.duringSlots,
            password: 'tiers123',
            exitPolicy: ExitPolicy.none(),
          ).toJson(),
        );
        expect(locked, HttpStatus.ok);
        expect(jsonEncode(view), isNot(contains('pbkdf2')));
        expect(BlockView.fromJson(view!).lockInForce, isFalse);

        final (wrong, error) = await call(
          'POST',
          '/v1/blocks/yt/exit',
          body: const ExitRequest(password: 'faux').toJson(),
        );
        expect(wrong, HttpStatus.conflict);
        expect(errorCode(error), ErrorCodes.exitPasswordWrong);

        final (lifted, started) = await call(
          'POST',
          '/v1/blocks/yt/exit',
          body: const ExitRequest(password: 'tiers123').toJson(),
        );
        expect(lifted, HttpStatus.ok);
        expect(ExitStarted.fromJson(started!), isA<ExitLockLifted>());

        await call(
          'POST',
          '/v1/blocks/yt/lock',
          body: LockRequest(
            mode: LockMode.duringSlots,
            exitPolicy: ExitPolicy.none(),
          ).toJson(),
        );
        final (removed, after) = await call('DELETE', '/v1/blocks/yt/lock');
        expect(removed, HttpStatus.ok);
        expect(BlockView.fromJson(after!).block.lock, isNull);
        final (none, noLock) = await call('DELETE', '/v1/blocks/yt/lock');
        expect(none, HttpStatus.conflict);
        expect(errorCode(noLock), ErrorCodes.blockNotLocked);
      },
    );

    test('setup and fallback of the older clients answer 410', () async {
      for (final path in ['/v1/setup', '/v1/fallback']) {
        final (status, body) = await call(
          'POST',
          path,
          body: const {'apiKey': 'old-key'},
        );

        expect(status, HttpStatus.gone);
        expect(errorCode(body), ErrorCodes.featureRemoved);
      }
    });

    const admin = {kAdminTokenHeader: adminToken};

    test('uninstall without an installation is 409 '
        'UNINSTALL_UNAVAILABLE', () async {
      final (status, body) = await call(
        'POST',
        '/v1/uninstall',
        body: {},
        headers: admin,
      );

      expect(status, HttpStatus.conflict);
      expect(errorCode(body), ErrorCodes.uninstallUnavailable);
    });

    Future<List<String>> installedEngine() async {
      await h.dispose();
      final calls = <String>[];
      h = await EngineHarness.create(
        uninstaller: (_) async => calls.add('uninstall'),
      );
      await api.close();
      api = await ApiServer.bind(
        engine: h.engine,
        token: token,
        adminToken: adminToken,
        port: 0,
      );
      return calls;
    }

    test('uninstall of an installed engine is 202, then the engine '
        'stops', () async {
      final calls = await installedEngine();

      final (status, body) = await call(
        'POST',
        '/v1/uninstall',
        body: {},
        headers: admin,
      );

      expect(status, HttpStatus.accepted);
      expect(EngineStatus.fromJson(body!).uninstalling, isTrue);
      await h.engine.done;
      expect(calls, ['uninstall']);
    });

    test('uninstall without the admin token, or a wrong one, is 403 and '
        'changes nothing (decision 015, F5)', () async {
      final calls = await installedEngine();

      for (final headers in [
        const <String, String>{},
        const {kAdminTokenHeader: 'nope'},
        const {kAdminTokenHeader: token},
      ]) {
        final (status, body) = await call(
          'POST',
          '/v1/uninstall',
          body: {},
          headers: headers,
        );
        expect(status, HttpStatus.forbidden, reason: '$headers');
        expect(errorCode(body), ErrorCodes.adminTokenRequired);
      }
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(h.engine.isUninstalling, isFalse);
      expect(calls, isEmpty);
    });

    test('vpn: read, choose, wait under a lock, cancel, refusals', () async {
      var (status, body) = await call('GET', '/v1/vpn');
      expect(status, 200);
      expect(VpnView.fromJson(body!).current.id, 'surfshark');
      expect(VpnView.fromJson(body).choices.first.id, kNoVpnId);

      (status, body) = await call('PUT', '/v1/vpn', body: {'vpn': 'mullvad'});
      expect(status, 200);
      expect(VpnView.fromJson(body!).current.name, 'Mullvad');

      (status, body) = await call('PUT', '/v1/vpn', body: {'vpn': 'my.proxy'});
      expect((status, errorCode(body)), (400, ErrorCodes.invalidVpn));
      (status, body) = await call('PUT', '/v1/vpn', body: const {});
      expect((status, errorCode(body)), (400, ErrorCodes.badRequest));
      (status, body) = await call('DELETE', '/v1/vpn');
      expect((status, errorCode(body)), (409, ErrorCodes.vpnNothingPending));
      (status, _) = await call('POST', '/v1/vpn');
      expect(status, 405);

      await call(
        'POST',
        '/v1/blocks',
        body: {
          'id': 'yt',
          'name': 'YouTube',
          'domains': ['youtube.com'],
        },
      );
      await h.engine.lockBlock(
        'yt',
        LockRequest(
          duration: const Duration(minutes: 5),
          exitPolicy: ExitPolicy.none(),
        ),
      );
      (status, body) = await call('PUT', '/v1/vpn', body: {'vpn': 'nordvpn'});
      expect(status, 200);
      var view = VpnView.fromJson(body!);
      expect(view.current.id, 'mullvad');
      expect(view.pending!.vpn.id, 'nordvpn');
      expect(view.pending!.readyAt, isNotNull);

      (status, body) = await call('DELETE', '/v1/vpn');
      view = VpnView.fromJson(body!);
      expect(status, 200);
      expect(view.pending, isNull);
      expect(view.current.id, 'mullvad');
    });
  });

  /// Retries [check] until it holds (the server sees closed connections a
  /// little later than the client). Until then it may also cut the new
  /// connection: an [IOException] means "not yet".
  Future<void> eventually(Future<bool> Function() check) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (true) {
      Object? error;
      try {
        if (await check()) return;
      } on IOException catch (e) {
        error = e;
      }
      if (DateTime.now().isAfter(deadline)) {
        fail('condition never met (last error: $error)');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  group('limits and errors (decision 015, F15)', () {
    test(
      'beyond ${ApiServer.maxHttpConnections} HTTP connections, answers '
      '503 TOO_MANY_CONNECTIONS, then serves again once they close',
      () async {
        final held = [
          for (var i = 0; i < ApiServer.maxHttpConnections; i++)
            await Socket.connect(InternetAddress.loopbackIPv4, api.port),
        ];

        final (status, body) = await call('GET', '/v1/status');
        expect(status, HttpStatus.serviceUnavailable);
        expect(errorCode(body), ErrorCodes.tooManyConnections);

        for (final socket in held) {
          socket.destroy();
        }
        await eventually(
          () async => (await call('GET', '/v1/status')).$1 == HttpStatus.ok,
        );
      },
    );

    test('silent connections beyond ${ApiServer.maxOpenConnections} are '
        'closed at once', () async {
      var refused = 0;
      final silent = [
        for (var i = 0; i < ApiServer.maxOpenConnections + 20; i++)
          await Socket.connect(InternetAddress.loopbackIPv4, api.port),
      ];
      for (final socket in silent) {
        socket.listen(
          (_) {},
          onError: (Object _) => refused++,
          onDone: () => refused++,
          cancelOnError: true,
        );
      }

      await eventually(() async => refused >= 20);
      expect(refused, 20);

      for (final socket in silent) {
        socket.destroy();
      }
      await eventually(
        () async => (await call('GET', '/v1/status')).$1 == HttpStatus.ok,
      );
    });

    test('closing frees the port', () async {
      final port = api.port;
      await api.close();
      await expectLater(
        Socket.connect(InternetAddress.loopbackIPv4, port),
        throwsA(isA<SocketException>()),
      );
    });

    test('an unexpected error in a handler is 500 INTERNAL_ERROR; the '
        'server and the other connections go on', () async {
      final logs = <String>[];
      await api.close();
      api = await ApiServer.bind(
        engine: h.engine,
        token: token,
        adminToken: adminToken,
        port: 0,
        log: logs.add,
      );
      final other = await WebSocket.connect(
        'ws://127.0.0.1:${api.port}$kEventsPath',
        headers: {HttpHeaders.authorizationHeader: 'Bearer $token'},
      );
      final otherEvents = StreamIterator(other);
      expect(await otherEvents.moveNext(), isTrue, reason: 'first state');

      h.monotonic.crash = StateError('boom');
      final (status, body) = await call(
        'POST',
        '/v1/blocks',
        body: CreateBlockRequest(name: 'x', domains: const ['x.com']).toJson(),
      );
      h.monotonic.crash = null;

      expect(status, HttpStatus.internalServerError);
      expect(errorCode(body), ErrorCodes.internalError);
      expect(logs.single, contains('boom'));
      expect((await call('GET', '/v1/status')).$1, HttpStatus.ok);
      // The WebSocket opened before the error still works.
      other.add('not json');
      expect(await otherEvents.moveNext(), isTrue);
      final event = EngineEvent.fromJson(
        jsonDecode(otherEvents.current as String) as JsonMap,
      );
      expect((event as ErrorEvent).error.code, ErrorCodes.badRequest);
      await other.close();
    });
  });

  group('WebSocket', () {
    Future<WebSocket> connect({String? bearer = token}) => WebSocket.connect(
      'ws://127.0.0.1:${api.port}$kEventsPath',
      headers: {
        if (bearer != null) HttpHeaders.authorizationHeader: 'Bearer $bearer',
      },
    );

    /// Next event of [events], decoded.
    Future<EngineEvent> next(StreamIterator<dynamic> events) async {
      expect(
        await events.moveNext().timeout(const Duration(seconds: 5)),
        isTrue,
      );
      return EngineEvent.fromJson(
        jsonDecode(events.current as String) as JsonMap,
      );
    }

    test('beyond ${ApiServer.maxWebSockets} WebSockets, answers 503 '
        'TOO_MANY_CONNECTIONS, then accepts again once one closes', () async {
      final sockets = [
        for (var i = 0; i < ApiServer.maxWebSockets; i++) await connect(),
      ];

      final (status, body) = await call(
        'GET',
        kEventsPath,
        headers: {
          'Connection': 'Upgrade',
          'Upgrade': 'websocket',
          'Sec-WebSocket-Version': '13',
          'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
        },
      );
      expect(status, HttpStatus.serviceUnavailable);
      expect(errorCode(body), ErrorCodes.tooManyConnections);
      // Plain HTTP requests are not affected.
      expect((await call('GET', '/v1/status')).$1, HttpStatus.ok);

      await sockets.removeLast().close();
      late WebSocket again;
      await eventually(() async {
        try {
          again = await connect();
          return true;
        } on WebSocketException {
          return false;
        }
      });
      for (final socket in [...sockets, again]) {
        await socket.close();
      }
    });

    test('a message over ${ApiServer.maxWebSocketMessageBytes} bytes closes '
        'the socket with code 1009; one at the limit is read', () async {
      final socket = await connect();
      final events = StreamIterator<dynamic>(socket);
      expect(await next(events), isA<StateChanged>());

      socket.add('x' * ApiServer.maxWebSocketMessageBytes);
      final error = await next(events);
      expect((error as ErrorEvent).error.code, ErrorCodes.badRequest);

      // 'é' is 2 bytes in UTF-8: over the limit in bytes, not in characters.
      socket.add('é' * (ApiServer.maxWebSocketMessageBytes ~/ 2 + 1));
      expect(
        await events.moveNext().timeout(const Duration(seconds: 5)),
        isFalse,
      );
      expect(socket.closeCode, WebSocketStatus.messageTooBig);
    });

    test('an unexpected error on a message answers INTERNAL_ERROR and the '
        'connection goes on', () async {
      await h.engine.createBlock(
        CreateBlockRequest(id: 'yt', name: 'YT', domains: const ['yt.be']),
      );
      await h.engine.lockBlock(
        'yt',
        LockRequest(
          duration: const Duration(minutes: 5),
          exitPolicy: ExitPolicy(randomTextLength: 20),
        ),
      );
      final (_, started) = await call('POST', '/v1/blocks/yt/exit');
      final challenge =
          (ExitStarted.fromJson(started!) as ExitChallengeStarted).challenge;
      final socket = await connect();
      final events = StreamIterator<dynamic>(socket);
      expect(await next(events), isA<StateChanged>());

      h.monotonic.crash = StateError('boom');
      socket.add(jsonEncode(ChallengeKey(challenge.sessionId, 'a').toJson()));
      final error = await next(events);
      h.monotonic.crash = null;
      expect((error as ErrorEvent).error.code, ErrorCodes.internalError);

      socket.add('not json');
      final after = await next(events);
      expect((after as ErrorEvent).error.code, ErrorCodes.badRequest);
      await socket.close();
    });

    test('needs the token', () async {
      await expectLater(connect(bearer: null), throwsA(isA<Exception>()));
    });

    test('sends the state first, then changes', () async {
      final socket = await connect();
      final events = StreamIterator(
        socket.map(
          (m) => EngineEvent.fromJson(jsonDecode(m as String) as JsonMap),
        ),
      );

      expect(await events.moveNext(), isTrue);
      expect(events.current, isA<StateChanged>());

      await h.engine.createBlock(
        CreateBlockRequest(name: 'Actu', domains: const ['a.fr']),
      );
      expect(await events.moveNext(), isTrue);
      expect((events.current as StateChanged).status.blockCount, 1);
      await socket.close();
    });

    test('drives an exit challenge to the end', () async {
      await h.engine.createBlock(
        CreateBlockRequest(id: 'yt', name: 'YT', domains: const ['yt.be']),
      );
      await h.engine.lockBlock(
        'yt',
        LockRequest(
          duration: const Duration(minutes: 5),
          exitPolicy: ExitPolicy(randomTextLength: 20),
        ),
      );
      final (_, started) = await call('POST', '/v1/blocks/yt/exit');
      final challenge =
          (ExitStarted.fromJson(started!) as ExitChallengeStarted).challenge;
      // The text never travels in clear: only the image.
      final target = h.engine.challenges
          .find(challenge.sessionId)!
          .session
          .target;
      expect(jsonEncode(started), isNot(contains(target)));

      final socket = await connect();
      final passed = socket
          .map((m) => EngineEvent.fromJson(jsonDecode(m as String) as JsonMap))
          .firstWhere((e) => e is ChallengePassedEvent);
      for (final char in target.split('')) {
        h.monotonic.advance(const Duration(milliseconds: 150));
        socket.add(
          jsonEncode(ChallengeKey(challenge.sessionId, char).toJson()),
        );
      }
      socket.add(jsonEncode(ChallengeSubmit(challenge.sessionId).toJson()));

      final event = await passed.timeout(const Duration(seconds: 10));
      expect(
        (event as ChallengePassedEvent).result,
        ChallengeResult.lockLifted,
      );
      expect(h.engine.state.blockById('yt')!.isLocked, isFalse);
      await socket.close();
    });

    test('an invalid message gets an error event', () async {
      final socket = await connect();
      final error = socket
          .map((m) => EngineEvent.fromJson(jsonDecode(m as String) as JsonMap))
          .firstWhere((e) => e is ErrorEvent);

      socket.add('not json');

      expect(((await error) as ErrorEvent).error.code, ErrorCodes.badRequest);
      await socket.close();
    });
  });
}
