import 'dart:convert';
import 'dart:math';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fake_nextdns_server.dart';

void main() {
  group('parseHttpDate', () {
    test('parses IMF-fixdate as UTC', () {
      expect(
        parseHttpDate('Mon, 07 Dec 2026 10:15:30 GMT'),
        DateTime.utc(2026, 12, 7, 10, 15, 30),
      );
    });

    test('round-trips with the fake server formatter', () {
      final t = DateTime.utc(2026, 2, 28, 23, 59, 59);
      expect(parseHttpDate(formatHttpDate(t)), t);
    });

    for (final invalid in [
      '',
      'Monday, 07-Dec-26 10:15:30 GMT',
      'Mon Dec  7 10:15:30 2026',
      'Mon, 07 Dec 2026 10:15:30 UTC',
      'Mon, 31 Feb 2026 10:15:30 GMT',
      'Mon, 07 Dec 2026 25:15:30 GMT',
    ]) {
      test('rejects "$invalid"', () {
        expect(parseHttpDate(invalid), isNull);
      });
    }
  });

  group('RetryPolicy', () {
    const policy = RetryPolicy();

    test('doubles the delay, with jitter between 50 % and 100 %', () {
      final random = Random(1);
      for (var retry = 1; retry <= 6; retry++) {
        final full = 1000 * pow(2, retry - 1);
        final delay = policy.delayBeforeRetry(retry, random).inMilliseconds;
        expect(delay, inInclusiveRange(full / 2, full), reason: '$retry');
      }
    });

    test('is capped at the maximum delay', () {
      final delay = policy.delayBeforeRetry(30, Random(1));
      expect(delay, lessThanOrEqualTo(const Duration(seconds: 60)));
      expect(delay, greaterThanOrEqualTo(const Duration(seconds: 30)));
    });
  });

  group('NextDnsClient', () {
    late FakeNextDnsServer server;
    late List<Duration> sleeps;
    late List<DateTime> serverTimes;

    NextDnsClient client({String apiKey = 'test-key', RetryPolicy? retry}) =>
        NextDnsClient(
          transport: server,
          apiKey: apiKey,
          retryPolicy: retry ?? const RetryPolicy(),
          sleep: (d) async => sleeps.add(d),
          random: Random(0),
          onServerTime: serverTimes.add,
        );

    setUp(() {
      server = FakeNextDnsServer();
      sleeps = [];
      serverTimes = [];
    });

    test(
      'sends the API key, the VerrouDNS User-Agent and JSON headers',
      () async {
        await client().createProfile(name: 'VerrouDNS');
        final call = server.calls.single;
        expect(call.headers['X-Api-Key'], 'test-key');
        expect(call.headers['User-Agent'], 'VerrouDNS/$kVerrouVersion');
        expect(call.headers['Accept'], 'application/json');
        expect(call.headers['Content-Type'], 'application/json');
        expect(call.url.toString(), 'https://api.nextdns.io/profiles');
      },
    );

    test('reads do not send a Content-Type', () async {
      await client().listProfiles();
      expect(server.calls.single.headers.containsKey('Content-Type'), isFalse);
    });

    test('lists profiles', () async {
      server
        ..addProfile('Maison')
        ..addProfile('Invité', role: 'viewer');
      final profiles = await client().listProfiles();
      expect(profiles.map((p) => p.name), ['Maison', 'Invité']);
      expect(profiles.map((p) => p.canWrite), [true, false]);
    });

    test(
      'creates a profile with its initial content and returns its id',
      () async {
        final id = await client().createProfile(
          name: 'VerrouDNS',
          denylist: const [DomainListEntry('youtube.com')],
          allowlist: const [DomainListEntry('surfshark.com')],
          sections: {
            'parentalControl': {'blockBypass': true},
          },
        );
        final profile = server.profiles[id]!;
        expect(profile.name, 'VerrouDNS');
        expect(profile.denylist, const [DomainListEntry('youtube.com')]);
        expect(profile.allowlist, const [DomainListEntry('surfshark.com')]);
        expect(profile.sections['parentalControl']!['blockBypass'], isTrue);
        expect(jsonDecode(server.calls.single.body!), {
          'name': 'VerrouDNS',
          'denylist': [
            {'id': 'youtube.com', 'active': true},
          ],
          'allowlist': [
            {'id': 'surfshark.com', 'active': true},
          ],
          'parentalControl': {'blockBypass': true},
        });
      },
    );

    test('a declined change in a 200 response is an error', () async {
      server.addProfile('VerrouDNS');
      await expectLater(
        client().createProfile(name: 'VerrouDNS'),
        throwsA(
          isA<NextDnsDeclined>()
              .having((e) => e.codes, 'codes', ['duplicate'])
              .having((e) => e.statusCode, 'status', 200),
        ),
      );
    });

    test('reads a whole profile in one request', () async {
      final p = server.addProfile('VerrouDNS');
      p.denylist.add(const DomainListEntry('x.com', active: false));
      p.allowlist.add(const DomainListEntry('youtube.com'));
      p.rewrites.add(const RewriteEntry(id: 'rw1', name: 'a.example'));
      final snapshot = await client().getProfile(p.id);
      expect(snapshot.id, p.id);
      expect(snapshot.denylist, const [
        DomainListEntry('x.com', active: false),
      ]);
      expect(snapshot.allowlist, const [DomainListEntry('youtube.com')]);
      expect(snapshot.rewrites, const [
        RewriteEntry(id: 'rw1', name: 'a.example'),
      ]);
      expect(snapshot.sections['parentalControl']!['blockBypass'], isFalse);
      expect(server.calls, hasLength(1));
    });

    test('puts the domain in the path of entry requests', () async {
      final p = server.addProfile('VerrouDNS');
      p.denylist.add(const DomainListEntry('youtube.com'));
      await client().setEntryActive(
        p.id,
        DomainList.denylist,
        'youtube.com',
        active: false,
      );
      expect(
        server.calls.single.url.path,
        '/profiles/${p.id}/denylist/youtube.com',
      );
      expect(p.denylist.single.active, isFalse);
    });

    test('a missing profile is NextDnsNotFound', () async {
      await expectLater(
        client().getProfile('nope'),
        throwsA(isA<NextDnsNotFound>()),
      );
    });

    test('a wrong API key is NextDnsAccessDenied, without retry', () async {
      await expectLater(
        client(apiKey: 'revoked').listProfiles(),
        throwsA(
          isA<NextDnsAccessDenied>().having((e) => e.codes, 'codes', [
            'authRequired',
          ]),
        ),
      );
      expect(server.calls, hasLength(1));
      expect(sleeps, isEmpty);
    });

    test('retries a rate-limited request with backoff', () async {
      var remaining = 2;
      server.interceptor = (_) => remaining-- > 0
          ? HttpReply(
              statusCode: 429,
              body: '{"errors":[{"code":"rateLimit"}]}',
            )
          : null;
      final profiles = await client().listProfiles();
      expect(profiles, isEmpty);
      expect(server.calls, hasLength(3));
      expect(sleeps, hasLength(2));
      expect(sleeps[1], greaterThan(sleeps[0]));
    });

    test('gives up after the maximum number of attempts', () async {
      server.interceptor = (_) => HttpReply(statusCode: 503);
      await expectLater(
        client().listProfiles(),
        throwsA(isA<NextDnsServerError>()),
      );
      expect(server.calls, hasLength(5));
      expect(sleeps, hasLength(4));
    });

    test('retries network failures, then reports them', () async {
      server.interceptor = (_) => throw TransportException('connexion refusée');
      await expectLater(
        client(retry: const RetryPolicy(maxAttempts: 3)).listProfiles(),
        throwsA(isA<NextDnsNetworkError>()),
      );
      expect(server.calls, hasLength(3));
    });

    test('does not retry validation errors', () async {
      server.interceptor = (_) => HttpReply(
        statusCode: 400,
        body: '{"errors":[{"code":"listLimitExceeded","limit":5000}]}',
      );
      await expectLater(
        client().listProfiles(),
        throwsA(
          isA<NextDnsInvalidRequest>().having((e) => e.codes, 'codes', [
            'listLimitExceeded',
          ]),
        ),
      );
      expect(server.calls, hasLength(1));
    });

    test('the Cloudflare 1010 page is an access error', () async {
      server.interceptor = (_) =>
          HttpReply(statusCode: 403, body: 'error code: 1010');
      await expectLater(
        client().listProfiles(),
        throwsA(isA<NextDnsAccessDenied>()),
      );
    });

    test('an invalid JSON success body is a protocol error', () async {
      server.interceptor = (_) => HttpReply(statusCode: 200, body: '<html>');
      await expectLater(
        client().listProfiles(),
        throwsA(isA<NextDnsProtocolError>()),
      );
    });

    test('reports the server Date of every response', () async {
      server.serverTime = DateTime.utc(2026, 12, 7, 10, 0, 42);
      await client().listProfiles();
      expect(serverTimes, [DateTime.utc(2026, 12, 7, 10, 0, 42)]);
    });

    test('refuses an empty API key and never prints it', () {
      expect(
        () => NextDnsClient(transport: server, apiKey: '  '),
        throwsArgumentError,
      );
      expect(
        client(apiKey: 'secret-123').toString(),
        isNot(contains('secret')),
      );
    });
  });
}
