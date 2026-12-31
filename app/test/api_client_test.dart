import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:verroudns_app/src/api/api_client.dart';
import 'package:verroudns_app/src/api/credentials.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

/// The HTTP client against a local server that plays the engine.
void main() {
  late HttpServer server;
  late List<HttpRequest> requests;
  late List<String> bodies;
  late int replyStatus;
  late Object? replyBody;
  late String token;

  setUp(() async {
    requests = [];
    bodies = [];
    replyStatus = 200;
    replyBody = engineStatus().toJson();
    token = 'secret-token';
    server = (await HttpServer.bind(InternetAddress.loopbackIPv4, 0))
      ..listen((request) async {
        requests.add(request);
        bodies.add(await utf8.decodeStream(request));
        request.response.statusCode = replyStatus;
        if (replyBody != null) {
          request.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(replyBody));
        }
        await request.response.close();
      });
  });

  tearDown(() => server.close(force: true));

  HttpVerrouApi client({int? port}) {
    final api = HttpVerrouApi(
      CredentialsSource(
        port: port ?? server.port,
        candidateFiles: const ['client.token'],
        readFile: (_) => '$token\n',
      ),
      timeout: const Duration(seconds: 5),
    );
    addTearDown(api.close);
    return api;
  }

  test('sends the bearer token to 127.0.0.1, with no Origin header', () async {
    final status = await client().status();

    expect(status.mode, EngineMode.normal);
    final request = requests.single;
    expect(request.method, 'GET');
    expect(request.uri.path, '/v1/status');
    expect(request.headers.value('authorization'), 'Bearer secret-token');
    expect(request.headers.value('host'), '127.0.0.1:${server.port}');
    expect(request.headers.value('origin'), isNull);
    expect(request.headers.value('user-agent'), startsWith('VerrouDNS-App/'));
  });

  test('reads the token again at each request (new installation)', () async {
    final api = client();
    await api.status();
    token = 'regenerated';
    await api.status();

    expect(requests.last.headers.value('authorization'), 'Bearer regenerated');
  });

  test('sends the DTO of core as JSON', () async {
    replyStatus = 201;
    replyBody = view(testBlock(id: 'reddit', name: 'Reddit')).toJson();

    final created = await client().createBlock(
      CreateBlockRequest(name: 'Reddit', domains: const ['reddit.com']),
    );

    expect(created.block.id, 'reddit');
    expect(requests.single.method, 'POST');
    expect(requests.single.uri.path, '/v1/blocks');
    final sent = CreateBlockRequest.fromJson(
      jsonDecode(bodies.single) as Map<String, Object?>,
    );
    expect(sent.name, 'Reddit');
    expect(sent.domains, ['reddit.com']);
  });

  test('encodes the block id in the path', () async {
    replyStatus = 204;
    replyBody = null;

    await client().deleteBlock('a b');

    expect(requests.single.method, 'DELETE');
    expect(requests.single.uri.path, '/v1/blocks/a%20b');
  });

  test('lock, exit and VPN use their endpoints', () async {
    final api = client();
    replyBody = view(
      testBlock(lock: lockUntil(engineNow.add(const Duration(hours: 1)))),
    ).toJson();
    await api.lock(
      'youtube',
      LockRequest(
        duration: const Duration(hours: 1),
        exitPolicy: ExitPolicy.none(),
      ),
    );
    await api.extendLock(
      'youtube',
      ExtendLockRequest(extendBy: const Duration(minutes: 5)),
    );
    replyBody = ExitChallengeStarted(challengeImage()).toJson();
    final exit = await api.startExit('youtube');
    replyBody = VpnView(
      current: VpnChoice.of('surfshark'),
      pending: null,
      choices: [VpnChoice.of(kNoVpnId)],
    ).toJson();
    final vpn = await api.vpn();
    await api.setVpn(const SetVpnRequest('mullvad'));
    await api.cancelVpnChange();
    replyBody = null;
    replyStatus = 204;
    await api.cancelExit('youtube');

    expect(exit, isA<ExitChallengeStarted>());
    expect(vpn.current.id, 'surfshark');
    expect(
      [for (final r in requests) '${r.method} ${r.uri.path}'],
      [
        'POST /v1/blocks/youtube/lock',
        'PATCH /v1/blocks/youtube/lock',
        'POST /v1/blocks/youtube/exit',
        'GET /v1/vpn',
        'PUT /v1/vpn',
        'DELETE /v1/vpn',
        'DELETE /v1/blocks/youtube/exit',
      ],
    );
  });

  test('export and import use their endpoints', () async {
    final api = client();
    final bundle = BlockExportBundle.fromBlocks([testBlock()]);
    replyBody = bundle.toJson();
    final exported = await api.exportBlocks();
    replyBody = BlockImportResult(const [
      BlockImportItem(
        name: 'YouTube',
        action: BlockImportAction.renamed,
        blockId: 'youtube-2',
        blockName: 'YouTube (2)',
      ),
    ], dryRun: true).toJson();
    final result = await api.importBlocks(
      BlockImportRequest(bundle, dryRun: true),
    );

    expect(exported, bundle);
    expect(result.dryRun, isTrue);
    expect(result.items.single.blockName, 'YouTube (2)');
    expect(
      [for (final r in requests) '${r.method} ${r.uri.path}'],
      ['GET /v1/export/blocks', 'POST /v1/import/blocks'],
    );
    final sent = BlockImportRequest.fromJson(
      jsonDecode(bodies.last) as Map<String, Object?>,
    );
    expect(sent.bundle, bundle);
    expect(sent.dryRun, isTrue);
  });

  test('an export of another shape is an ApiException', () async {
    replyBody = {'format': 'other'};

    await expectLater(client().exportBlocks(), throwsA(isA<ApiException>()));
  });

  test('a refusal becomes an ApiException with the code and the French '
      'message of the engine', () async {
    replyStatus = 409;
    replyBody = ApiError(
      ErrorCodes.lockForbidsRemoval,
      'Bloc verrouillé : impossible de retirer le domaine youtube.com.',
    ).toJson();

    await expectLater(
      client().updateBlock('youtube', UpdateBlockRequest(domains: const [])),
      throwsA(
        isA<ApiException>()
            .having((e) => e.statusCode, 'statusCode', 409)
            .having((e) => e.error.code, 'code', ErrorCodes.lockForbidsRemoval)
            .having((e) => e.error.message, 'message', contains('retirer')),
      ),
    );
  });

  test('an engine that does not answer is reported with status 0', () async {
    final unused = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = unused.port;
    await unused.close();

    await expectLater(
      client(port: port).status(),
      throwsA(
        isA<ApiException>()
            .having((e) => e.statusCode, 'statusCode', 0)
            .having((e) => e.error.code, 'code', ErrorCodes.daemonUnreachable),
      ),
    );
  });

  test('a missing token says where it was looked for', () async {
    final api = HttpVerrouApi(
      CredentialsSource(
        port: server.port,
        candidateFiles: const ['/a/client.token', '/b/client.token'],
        readFile: (_) => null,
      ),
    );
    addTearDown(api.close);

    await expectLater(
      api.status(),
      throwsA(
        isA<ApiException>().having(
          (e) => e.error.message,
          'message',
          allOf(contains('/a/client.token'), contains('/b/client.token')),
        ),
      ),
    );
    expect(requests, isEmpty);
  });

  test('a reply of another shape is an ApiException, not a crash', () async {
    for (final (status, body) in [
      (200, <String, Object?>{}),
      (200, <String, Object?>{'mode': 3}),
      (400, <String, Object?>{'error': 3}),
    ]) {
      replyStatus = status;
      replyBody = body;
      await expectLater(
        client().status(),
        throwsA(
          isA<ApiException>().having(
            (e) => e.error.message,
            'message',
            'Réponse illisible du moteur.',
          ),
        ),
      );
    }
  });

  test('a request without an answer keeps no connection open', () async {
    final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(silent.close);
    var accepted = 0;
    var open = 0;
    silent.listen((socket) {
      accepted++;
      open++;
      socket.done.ignore();
      socket.listen((_) {}, onDone: () => open--, onError: (_) => open--);
    });
    final api = HttpVerrouApi(
      CredentialsSource(
        port: silent.port,
        candidateFiles: const ['client.token'],
        readFile: (_) => token,
      ),
      timeout: const Duration(milliseconds: 100),
    );
    addTearDown(api.close);
    for (var i = 0; i < 3; i++) {
      await expectLater(api.status(), throwsA(isA<ApiException>()));
    }
    for (var i = 0; i < 200 && open > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect((accepted, open), (3, 0));
  });
}
