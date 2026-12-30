import 'dart:async';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/dns_fixtures.dart';

/// Cloudflare, then Google (decision 024, D2 and D3).
void main() {
  late FakeMonotonicClock clock;
  late _Server cloudflare;
  late _Server google;
  late List<String> logs;
  late FailoverUpstream upstream;
  final query = buildQuery('example.org', DnsType.a);

  setUp(() {
    clock = FakeMonotonicClock();
    cloudflare = _Server('Cloudflare');
    google = _Server('Google');
    logs = [];
    upstream = FailoverUpstream(
      [cloudflare, google],
      clock: clock,
      log: logs.add,
    );
  });

  Future<void> ask() => upstream.exchange(query);

  test('uses the preferred server alone while it answers', () async {
    await ask();
    clock.advance(const Duration(minutes: 5));
    await ask();

    expect(upstream.label, 'Cloudflare');
    expect((cloudflare.calls, google.calls), (2, 0));
    expect(logs, isEmpty);
  });

  test('one failure is enough: the same query goes to the next server, which '
      'then serves the following ones', () async {
    cloudflare.up = false;

    await ask();
    await ask();

    expect(upstream.label, 'Google');
    expect((cloudflare.calls, google.calls), (1, 2));
    expect(logs, [
      'Serveur DNS : Cloudflare ne répond pas, bascule sur Google.',
    ]);
  });

  test('asks the preferred server again every 30 s, and comes back to it once '
      'it answers', () async {
    cloudflare.up = false;
    await ask();

    clock.advance(const Duration(seconds: 29));
    await ask();
    expect(cloudflare.calls, 1);

    clock.advance(const Duration(seconds: 1));
    await ask();
    await pumpEventQueue();
    expect(cloudflare.calls, 2, reason: 'still down');
    expect(upstream.label, 'Google');

    cloudflare.up = true;
    clock.advance(const Duration(seconds: 30));
    await ask();
    await pumpEventQueue();
    expect(upstream.label, 'Cloudflare');
    expect(logs.last, 'Serveur DNS : retour sur Cloudflare.');
  });

  test('a query does not wait for the probe of the preferred server', () async {
    cloudflare.up = false;
    await ask();
    cloudflare
      ..up = true
      ..gate = Completer<void>();
    clock.advance(const Duration(seconds: 30));

    await ask();
    expect(upstream.label, 'Google');

    cloudflare.gate!.complete();
    await pumpEventQueue();
    expect(upstream.label, 'Cloudflare');
  });

  test('a new network asks the preferred server at once', () async {
    cloudflare.up = false;
    await ask();
    cloudflare.up = true;

    upstream.resetConnections();
    await ask();
    await pumpEventQueue();

    expect(upstream.label, 'Cloudflare');
  });

  test('both down: every query fails, and the next one tries both again', () {
    return Future(() async {
      cloudflare.up = false;
      google.up = false;

      await expectLater(ask(), throwsA(isA<UpstreamException>()));
      await expectLater(ask(), throwsA(isA<UpstreamException>()));
      expect((cloudflare.calls, google.calls), (2, 2));
      expect(logs, hasLength(1), reason: 'said once');

      google.up = true;
      await ask();
      expect(upstream.label, 'Google');
      expect(logs[1], 'Serveurs DNS de nouveau joignables (Google).');
    });
  });

  test('both down: the resolver answers SERVFAIL', () async {
    cloudflare.up = false;
    google.up = false;
    final resolver = DnsResolver(
      upstream: upstream,
      cache: DnsCache(clock: clock),
    );

    final response = await resolver.resolve(query, DnsTransport.udp);

    expect(DnsResponseInfo.parse(response!).rcode, DnsRcode.servFail);
  });

  test('when the replacement fails, the preferred server takes over', () async {
    cloudflare.up = false;
    await ask();
    cloudflare.up = true;
    google.up = false;

    await ask();

    expect(upstream.label, 'Cloudflare');
  });

  test('a slow answer of a server left meanwhile does not bring it '
      'back', () async {
    cloudflare.up = false;
    await ask();
    google.gate = Completer<void>();
    cloudflare.up = true;
    clock.advance(const Duration(seconds: 30));
    final slow = ask();
    await pumpEventQueue();
    expect(upstream.label, 'Cloudflare');

    google.gate!.complete();
    await slow;

    expect(upstream.label, 'Cloudflare');
  });

  test('closes every server', () {
    upstream.close();
    expect((cloudflare.closed, google.closed), (true, true));
    expect(ask(), throwsA(isA<UpstreamException>()));
  });

  test('a failure on the old network does not leave the preferred server '
      'that answers on the new one', () async {
    final stuck = Completer<void>();
    cloudflare
      ..up = false
      ..gate = stuck;
    final old = ask();
    await pumpEventQueue();

    upstream.resetConnections();
    cloudflare
      ..up = true
      ..gate = null;
    await ask();
    cloudflare.up = false;
    stuck.complete();
    await old;

    expect(upstream.label, 'Cloudflare');
    expect(logs, isEmpty);
  });

  test('does not say that no server answers while one does', () async {
    final stuck = Completer<void>();
    google.up = false;
    cloudflare
      ..gate = stuck
      ..up = false;
    final failing = expectLater(ask(), throwsA(isA<UpstreamException>()));
    await pumpEventQueue();
    cloudflare
      ..gate = null
      ..up = true;
    await ask();
    cloudflare.up = false;
    stuck.complete();
    await failing;

    expect(logs, isEmpty);
  });

  test('an unexpected error of a probe does not escape', () async {
    var calls = 0;
    final broken = FakeUpstream((_) async {
      if (calls++ == 0) throw UpstreamException('down');
      throw StateError('unexpected');
    }, label: 'Broken');
    upstream = FailoverUpstream([broken, google], clock: clock);
    await ask();
    clock.advance(const Duration(seconds: 30));
    await ask();
    await pumpEventQueue();
    expect(calls, 2);
    expect(upstream.label, 'Google');
  });
}

final class _Server implements DnsUpstream {
  _Server(this.label);

  @override
  final String label;
  bool up = true;
  bool closed = false;
  int calls = 0;

  /// Holds the answers until completed.
  Completer<void>? gate;

  @override
  Future<Uint8List> exchange(Uint8List query) async {
    calls++;
    await gate?.future;
    if (!up) throw UpstreamException('$label: down');
    return answerA(query, ['192.0.2.1']);
  }

  @override
  void close() => closed = true;
}
