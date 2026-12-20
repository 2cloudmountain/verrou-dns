import 'package:test/test.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/dns_fixtures.dart';

void main() {
  late FakeMonotonicClock clock;
  late DnsCache cache;

  setUp(() {
    clock = FakeMonotonicClock();
    cache = DnsCache(clock: clock);
  });

  void storeA(String name, {int ttl = 300, int type = DnsType.a}) {
    final query = DnsQuery.parse(buildQuery(name, type));
    final response = answerA(query.bytes, ['192.0.2.1'], ttl: ttl);
    cache.store(query, response, DnsResponseInfo.parse(response));
  }

  test('serves a stored answer with the ID of the new query', () {
    storeA('example.com');
    final hit = cache.lookup(
      DnsQuery.parse(buildQuery('EXAMPLE.com', DnsType.a, id: 99)),
    );
    expect(hit, isNotNull);
    expect(hit![0] << 8 | hit[1], 99);
  });

  test('decreases served TTLs by the time spent in the cache', () {
    storeA('example.com', ttl: 100);
    clock.advance(const Duration(seconds: 30, milliseconds: 900));
    final hit = cache.lookup(DnsQuery.parse(buildQuery('example.com', 1)));
    expect(firstAnswerTtl(hit!), 70);
  });

  test('expires an entry once its TTL has elapsed', () {
    storeA('example.com', ttl: 100);
    clock.advance(const Duration(seconds: 100));
    expect(cache.lookup(DnsQuery.parse(buildQuery('example.com', 1))), isNull);
    expect(cache.length, 0);
  });

  test('does not cache a zero TTL', () {
    storeA('example.com', ttl: 0);
    expect(cache.length, 0);
  });

  test('keys on the record type and the DNSSEC flags', () {
    storeA('example.com');
    expect(
      cache.lookup(DnsQuery.parse(buildQuery('example.com', DnsType.aaaa))),
      isNull,
    );
    expect(
      cache.lookup(
        DnsQuery.parse(
          withOpt(buildQuery('example.com', DnsType.a), dnssecOk: true),
        ),
      ),
      isNull,
    );
  });

  test('caches NXDOMAIN for the SOA negative TTL only', () {
    final query = DnsQuery.parse(buildQuery('nope.example', DnsType.a));
    final response = nxDomainWithSoa(query.bytes, soaTtl: 900, minimum: 60);
    cache.store(query, response, DnsResponseInfo.parse(response));
    clock.advance(const Duration(seconds: 59));
    expect(cache.lookup(query), isNotNull);
    clock.advance(const Duration(seconds: 1));
    expect(cache.lookup(query), isNull);
  });

  test('does not cache NXDOMAIN without SOA, nor SERVFAIL', () {
    final query = DnsQuery.parse(buildQuery('nope.example', DnsType.a));
    for (final rcode in [DnsRcode.nxDomain, DnsRcode.servFail]) {
      final response = query.emptyResponse(rcode);
      cache.store(query, response, DnsResponseInfo.parse(response));
    }
    expect(cache.length, 0);
  });

  test('does not cache a truncated response', () {
    final query = DnsQuery.parse(buildQuery('example.com', DnsType.a));
    final full = answerA(query.bytes, ['192.0.2.1']);
    final truncated = truncatedResponse(full, DnsResponseInfo.parse(full));
    cache.store(query, truncated, DnsResponseInfo.parse(truncated));
    expect(cache.length, 0);
  });

  test('evicts the least recently used entry beyond maxEntries', () {
    cache = DnsCache(clock: clock, maxEntries: 2);
    storeA('a.example');
    storeA('b.example');
    cache.lookup(DnsQuery.parse(buildQuery('a.example', 1))); // a is fresh.
    storeA('c.example');
    expect(cache.lookup(DnsQuery.parse(buildQuery('b.example', 1))), isNull);
    expect(cache.lookup(DnsQuery.parse(buildQuery('a.example', 1))), isNotNull);
    expect(cache.lookup(DnsQuery.parse(buildQuery('c.example', 1))), isNotNull);
  });

  test('clear empties the cache', () {
    storeA('example.com');
    cache.clear();
    expect(cache.lookup(DnsQuery.parse(buildQuery('example.com', 1))), isNull);
  });
}
