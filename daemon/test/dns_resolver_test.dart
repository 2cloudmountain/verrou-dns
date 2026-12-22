import 'dart:async';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/dns_fixtures.dart';

void main() {
  late FakeMonotonicClock clock;
  late FakeUpstream upstream;
  late DnsResolver resolver;
  late List<DnsQueryEvent> events;

  DnsResolver build({
    DnsUpstream? using,
    FilterSource? antiBypass,
    FilterSource? localFilter,
  }) => DnsResolver(
    upstream: using ?? upstream,
    cache: DnsCache(clock: clock),
    antiBypass: antiBypass,
    localFilter: localFilter,
    onQuery: events.add,
  );

  setUp(() {
    clock = FakeMonotonicClock();
    upstream = FakeUpstream.fixed();
    events = [];
    resolver = build();
  });

  Future<DnsResponseInfo> ask(
    String name, {
    int id = 1,
    DnsTransport transport = DnsTransport.udp,
  }) async {
    final response = await resolver.resolve(
      buildQuery(name, DnsType.a, id: id),
      transport,
    );
    expect(response![0] << 8 | response[1], id, reason: 'ID restored');
    return DnsResponseInfo.parse(response);
  }

  test('forwards with ID 0 and restores the client ID', () async {
    final info = await ask('example.com', id: 0x4242);
    expect(info.rcode, DnsRcode.noError);
    expect(info.answerCount, 1);
    final sent = upstream.received.single;
    expect(sent[0] << 8 | sent[1], 0);
    expect(events.single.outcome, DnsOutcome.forwarded);
    expect(events.single.upstream, 'Fake');
  });

  test('anti-bypass list answers NXDOMAIN without asking upstream', () async {
    resolver = build(antiBypass: DomainSetFilter(['use-application-dns.net']));
    final info = await ask('use-application-dns.net');
    expect(info.rcode, DnsRcode.nxDomain);
    expect(upstream.received, isEmpty);
    expect(events.single.outcome, DnsOutcome.blockedAntiBypass);
  });

  test(
    'local filter answers NXDOMAIN for a domain and its subdomains',
    () async {
      resolver = build(localFilter: DomainSetFilter(['youtube.com']));
      expect((await ask('www.youtube.com')).rcode, DnsRcode.nxDomain);
      expect((await ask('example.com')).rcode, DnsRcode.noError);
      expect(upstream.received, hasLength(1));
      expect(events.first.outcome, DnsOutcome.blockedLocally);
    },
  );

  test('local filter applies at once, even to cached names', () async {
    await ask('youtube.com');
    resolver.localFilter = DomainSetFilter(['youtube.com']);
    expect((await ask('youtube.com')).rcode, DnsRcode.nxDomain);
    resolver.localFilter = null;
    expect((await ask('youtube.com')).rcode, DnsRcode.noError);
  });

  test('the downloaded list comes after the blocks and before the cache; '
      'subdomains are covered', () async {
    await ask('vpn.example');
    resolver
      ..localFilter = DomainSetFilter(['both.example'])
      ..bypassFilter = DomainSetFilter.normalized({
        'both.example',
        'vpn.example',
      });

    final info = await ask('vpn.example');
    expect(info.rcode, DnsRcode.nxDomain);
    expect(events.last.outcome, DnsOutcome.blockedByBypassList);
    await ask('api.vpn.example');
    expect(events.last.outcome, DnsOutcome.blockedByBypassList);
    await ask('both.example');
    expect(events.last.outcome, DnsOutcome.blockedLocally);
    expect(upstream.received, hasLength(1));
  });

  test('each asker gets its own letter case back, cached or not', () async {
    // The case is chosen by some clients to recognize their answers.
    Uint8List query(String name) {
      final bytes = buildQuery(name.toLowerCase(), DnsType.a);
      final written = name.codeUnits;
      var offset = dnsHeaderLength + 1;
      for (final unit in written) {
        if (unit != 0x2E) bytes[offset] = unit;
        offset++;
      }
      return bytes;
    }

    Uint8List question(Uint8List message) => Uint8List.sublistView(
      message,
      dnsHeaderLength,
      DnsQuery.parse(query('example.com')).questionEnd,
    );

    for (final name in ['example.com', 'ExAmPlE.com', 'eXaMpLe.CoM']) {
      final asked = query(name);
      final response = await resolver.resolve(asked, DnsTransport.udp);
      expect(question(response!), question(asked), reason: name);
    }
    expect(upstream.received, hasLength(1));
  });

  test('a dot inside a label makes another name', () async {
    await ask('www.example.com');
    // One label « www.example » instead of two.
    final odd = buildQuery('www.example.com', DnsType.a);
    odd[dnsHeaderLength] = 11;
    odd[dnsHeaderLength + 4] = 0x2E;

    expect(DnsQuery.parse(odd).question.name, r'www\.example.com');
    await resolver.resolve(odd, DnsTransport.udp);
    expect(upstream.received, hasLength(2), reason: 'not the cached answer');
  });

  test('serves the second identical query from the cache', () async {
    await ask('example.com');
    await ask('example.com', id: 2);
    expect(upstream.received, hasLength(1));
    expect(events.map((e) => e.outcome), [
      DnsOutcome.forwarded,
      DnsOutcome.cached,
    ]);
  });

  test('caps the TTLs returned and cached at maxTtl', () async {
    upstream = FakeUpstream.fixed(ttl: 86400);
    resolver = build();
    final response = await resolver.resolve(
      buildQuery('example.com', DnsType.a),
      DnsTransport.udp,
    );
    expect(firstAnswerTtl(response!), 300);
    clock.advance(const Duration(seconds: 300));
    await ask('example.com');
    expect(upstream.received, hasLength(2), reason: 'expired after 300 s');
  });

  test('upstream failure gives SERVFAIL (fail-closed), not cached', () async {
    upstream = FakeUpstream((_) async => throw UpstreamException('down'));
    resolver = build();
    expect((await ask('example.com')).rcode, DnsRcode.servFail);
    expect((await ask('example.com')).rcode, DnsRcode.servFail);
    expect(upstream.received, hasLength(2));
    expect(events.first.outcome, DnsOutcome.upstreamFailed);
    expect(events.first.error, isA<UpstreamException>());
  });

  test('rejects an upstream answer for another question', () async {
    upstream = FakeUpstream(
      (_) async => answerA(buildQuery('evil.test', DnsType.a), ['192.0.2.66']),
    );
    resolver = build();
    expect((await ask('example.com')).rcode, DnsRcode.servFail);
  });

  test('rejects a malformed upstream answer', () async {
    upstream = FakeUpstream((_) async => Uint8List.fromList([1, 2, 3]));
    resolver = build();
    expect((await ask('example.com')).rcode, DnsRcode.servFail);
  });

  test('switching upstream uses the new one and clears the cache', () async {
    await ask('example.com');
    final fallback = FakeUpstream.fixed(label: 'Secours');
    resolver.switchUpstream(fallback);
    await ask('example.com');
    expect(upstream.received, hasLength(1));
    expect(fallback.received, hasLength(1));
    expect(resolver.upstream.label, 'Secours');
    expect(events.last.upstream, 'Secours');
    expect(upstream.closed, isFalse, reason: 'the caller closes it');
  });

  group('upstream replaced while a query is on its way', () {
    late Completer<Uint8List> pending;

    setUp(() {
      pending = Completer<Uint8List>();
      upstream = FakeUpstream((_) => pending.future, label: 'Ancien');
      resolver = build();
    });

    test('a failure is asked again on the new upstream', () async {
      final answer = ask('example.com');
      await Future<void>.delayed(Duration.zero);
      final next = FakeUpstream.fixed(label: 'Nouveau');
      resolver.switchUpstream(next);
      pending.completeError(UpstreamException('Client is closed'));
      expect((await answer).rcode, DnsRcode.noError);
      expect(next.received, hasLength(1));
      expect(events.single.outcome, DnsOutcome.forwarded);
    });

    test('the retry goes through the filters again (fail-closed)', () async {
      final answer = ask('youtube.com');
      await Future<void>.delayed(Duration.zero);
      final fallback = FakeUpstream.fixed(label: 'Secours');
      resolver
        ..switchUpstream(fallback)
        ..localFilter = DomainSetFilter(['youtube.com']);
      pending.completeError(UpstreamException('Client is closed'));
      expect((await answer).rcode, DnsRcode.nxDomain);
      expect(fallback.received, isEmpty);
    });

    test('a second failure gives SERVFAIL, no endless retry', () async {
      final answer = ask('example.com');
      await Future<void>.delayed(Duration.zero);
      final next = FakeUpstream(
        (_) async => throw UpstreamException('down'),
        label: 'Nouveau',
      );
      resolver.switchUpstream(next);
      pending.completeError(UpstreamException('Client is closed'));
      expect((await answer).rcode, DnsRcode.servFail);
      expect(next.received, hasLength(1));
    });
  });

  test('identical queries in flight share one upstream request', () async {
    final gated = GatedUpstream();
    resolver = build(using: gated);
    final first = ask('example.com');
    final second = ask('example.com', id: 2);
    await Future<void>.delayed(Duration.zero);
    gated.release();
    await Future.wait([first, second]);
    expect(gated.calls, 1);
  });

  test('an answer in flight during a cache reset is not stored', () async {
    final gated = GatedUpstream();
    resolver = build(using: gated);
    final before = ask('example.com');
    await Future<void>.delayed(Duration.zero);
    resolver.clearCache();
    gated.release();
    await before;
    await ask('example.com', id: 2);
    expect(gated.calls, 2, reason: 'the stale answer was not cached');
  });

  test('a query after a cache reset does not join an older request', () async {
    final gated = GatedUpstream();
    resolver = build(using: gated);
    final before = ask('example.com');
    await Future<void>.delayed(Duration.zero);
    resolver.clearCache();
    final after = ask('example.com', id: 2);
    await Future<void>.delayed(Duration.zero);
    expect(gated.calls, 2);
    gated.release();
    await Future.wait([before, after]);
    await ask('example.com', id: 3);
    expect(gated.calls, 2, reason: 'the newer answer was cached');
  });

  test('a UDP answer larger than the client limit is truncated', () async {
    final ips = [for (var i = 0; i < 40; i++) '192.0.2.$i']; // ~680 bytes.
    upstream = FakeUpstream((q) async => answerA(q, ips));
    resolver = build();
    final udp = await ask('big.example');
    expect(udp.truncated, isTrue);
    expect(udp.answerCount, 0);
    final tcp = await ask('big.example', transport: DnsTransport.tcp);
    expect(tcp.truncated, isFalse);
    expect(tcp.answerCount, 40);
  });

  test('EDNS clients get larger UDP answers, up to maxUdpPayload', () async {
    final ips = [for (var i = 0; i < 40; i++) '192.0.2.$i'];
    upstream = FakeUpstream((q) async => answerA(q, ips));
    resolver = build();
    final response = await resolver.resolve(
      withOpt(buildQuery('big.example', DnsType.a)),
      DnsTransport.udp,
    );
    expect(DnsResponseInfo.parse(response!).answerCount, 40);
  });

  test('a malformed query gets FORMERR with its ID', () async {
    final bytes = buildQuery('example.com', DnsType.a, id: 77)..[5] = 2;
    final response = await resolver.resolve(bytes, DnsTransport.udp);
    expect(response![0] << 8 | response[1], 77);
    expect(response[3] & 0xF, DnsRcode.formErr);
    expect(events.single.outcome, DnsOutcome.rejected);
  });

  test('garbage and responses get no answer at all', () async {
    expect(await resolver.resolve(Uint8List(3), DnsTransport.udp), isNull);
    final response = answerA(buildQuery('example.com', DnsType.a), []);
    expect(await resolver.resolve(response, DnsTransport.udp), isNull);
  });
}
