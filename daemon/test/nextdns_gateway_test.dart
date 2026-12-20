import 'dart:async';
import 'dart:math';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

void main() {
  group('NextDnsApiGateway debugLog', () {
    test('logs status codes and errors for verifyKey and sync without ever '
        'leaking the API key or bodies', () async {
      const fakeKey = 'test-key-not-real-123';
      const bodySentinel = 'sensitive-body-marker-xyz';
      final debugLines = <String>[];
      var nextAction = _Action.ok;

      final transport = _FakeHttpTransport((call) async {
        expect(call.headers['X-Api-Key'], fakeKey);
        return switch (nextAction) {
          _Action.ok when call.method == 'GET' => HttpReply(
            statusCode: 200,
            body: '{"data":[{"id":"p1","name":"$bodySentinel"}]}',
          ),
          _Action.ok => HttpReply(
            statusCode: 200,
            body: '{"data":{"id":"prof42","note":"$bodySentinel"}}',
          ),
          _Action.unauthorized => HttpReply(
            statusCode: 401,
            body:
                '{"errors":[{"code":"authRequired",'
                '"detail":"$bodySentinel"}]}',
          ),
          _Action.networkError => throw TransportException(
            'connection refused',
          ),
        };
      });

      final gateway = NextDnsApiGateway(
        profileName: 'VerrouDNS-test',
        random: Random(0),
        debugLog: debugLines.add,
        transport: transport,
      )..useApiKey(fakeKey);

      // 1. verifyKey succeeds (200).
      await gateway.verifyKey(fakeKey);

      // 2. sync succeeds creating a profile (200).
      final outcome = await gateway.sync(
        profileId: null,
        desired: const {'example.com': true},
      );
      expect(outcome.profileId, 'prof42');

      // 3. sync fails with 401 (non-transient: no retry delay).
      nextAction = _Action.unauthorized;
      await expectLater(
        gateway.sync(profileId: 'prof42', desired: const {}),
        throwsA(isA<NextDnsAccessDenied>()),
      );

      // 4. verifyKey fails with a transport exception (no retry).
      nextAction = _Action.networkError;
      await expectLater(
        gateway.verifyKey(fakeKey),
        throwsA(isA<NextDnsNetworkError>()),
      );

      expect(debugLines, hasLength(4));
      expect(
        debugLines[0],
        allOf(contains('GET'), contains('/profiles'), contains('200')),
      );
      expect(
        debugLines[1],
        allOf(contains('POST'), contains('/profiles'), contains('200')),
      );
      expect(
        debugLines[2],
        allOf(contains('GET'), contains('/profiles/prof42'), contains('401')),
      );
      expect(
        debugLines[3],
        allOf(
          contains('GET'),
          contains('/profiles'),
          contains('TransportException'),
          contains('connection refused'),
        ),
      );
      for (final line in debugLines) {
        expect(line, isNot(contains(fakeKey)));
        expect(line, isNot(contains(bodySentinel)));
      }
    });
  });

  test(
    'a sync that outlives an API address change sends its next request '
    'through the new transport (CI, 2026-12-16: "Client is closed")',
    () async {
      final createStarted = Completer<void>();
      final releaseCreate = Completer<void>();
      final transports = <_ClosableFakeTransport>[];
      final gateway =
          NextDnsApiGateway(
              profileName: 'VerrouDNS-test',
              random: Random(0),
              transportFactory: (addresses) {
                final transport = _ClosableFakeTransport(addresses, (
                  call,
                ) async {
                  if (call.method == 'POST') {
                    createStarted.complete();
                    await releaseCreate.future;
                    // The name is taken: the sync lists the profiles next.
                    return HttpReply(
                      statusCode: 200,
                      body: '{"errors":[{"code":"duplicate"}]}',
                    );
                  }
                  return HttpReply(statusCode: 200, body: '{"data":[]}');
                });
                transports.add(transport);
                return transport;
              },
            )
            ..useApiAddresses(['192.0.2.1'])
            ..useApiKey('test-key-not-real');

      final outcome = gateway.sync(
        profileId: null,
        desired: const {'example.com': true},
      );
      await createStarted.future;
      gateway.useApiAddresses(['192.0.2.2']);
      releaseCreate.complete();

      // No writable profile of that name in the (empty) list: declined, and
      // above all not "Bad state: Client is closed".
      await expectLater(outcome, throwsA(isA<NextDnsDeclined>()));
      expect(transports, hasLength(2));
      expect(transports[0].closedGently, isTrue);
      expect(transports[0].calls, ['POST /profiles']);
      expect(transports[1].addresses, ['192.0.2.2']);
      expect(transports[1].calls, ['GET /profiles']);
    },
  );
}

/// Refuses new requests once closed, like `HttpClient`.
final class _ClosableFakeTransport implements ClosableHttpTransport {
  _ClosableFakeTransport(this.addresses, this._handler);

  final List<String> addresses;
  final Future<HttpReply> Function(HttpCall call) _handler;
  final calls = <String>[];
  bool _closed = false;
  bool closedGently = false;

  @override
  Future<HttpReply> send(HttpCall call) {
    if (_closed) throw StateError('Client is closed');
    calls.add('${call.method} ${call.url.path}');
    return _handler(call);
  }

  @override
  void close({bool force = true}) {
    _closed = true;
    closedGently = !force;
  }
}

enum _Action { ok, unauthorized, networkError }

final class _FakeHttpTransport implements HttpTransport {
  _FakeHttpTransport(this._handler);

  final Future<HttpReply> Function(HttpCall call) _handler;

  @override
  Future<HttpReply> send(HttpCall call) => _handler(call);
}
