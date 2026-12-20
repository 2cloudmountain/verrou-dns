import 'dart:typed_data';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/dns/dns_message.dart';

/// Cache key: the question plus the flags that change the answer.
typedef DnsCacheKey = ({
  String name,
  int type,
  int klass,
  bool dnssecOk,
  bool checkingDisabled,
});

/// The cache key of [query].
DnsCacheKey cacheKeyOf(DnsQuery query) => (
  name: query.question.name,
  type: query.question.type,
  klass: query.question.klass,
  dnssecOk: query.dnssecOk,
  checkingDisabled: query.checkingDisabled,
);

/// Response cache that respects TTLs (PLAN §5.1), on a monotonic clock.
///
/// - Positive answers live for their smallest TTL; negative answers
///   (NXDOMAIN, or no data) for the SOA negative TTL, and are not cached
///   without SOA. SERVFAIL, truncated and malformed responses are not cached.
/// - Served TTLs are decreased by the time spent in the cache.
/// - Least recently used entries are evicted beyond [maxEntries].
///
/// The engine must [clear] it whenever what NextDNS blocks may have changed
/// (block transition, reconciliation), so a cached answer never outlives a
/// newly active block by more than the time to clear.
final class DnsCache {
  DnsCache({required this._clock, this.maxEntries = 10000});

  final MonotonicClock _clock;
  final int maxEntries;

  // A map literal is a LinkedHashMap: insertion order = LRU order.
  final _entries = <DnsCacheKey, _Entry>{};

  int get length => _entries.length;

  /// A cached response for [query] with its ID and remaining TTLs, or `null`.
  Uint8List? lookup(DnsQuery query) {
    final key = cacheKeyOf(query);
    final entry = _entries.remove(key);
    if (entry == null) return null;
    final age = (_clock.elapsed - entry.storedAt).inSeconds;
    if (age >= entry.ttl) return null; // Expired: stays removed.
    _entries[key] = entry; // Most recently used goes last.
    final aged = age == 0
        ? entry.response
        : withTtls(entry.response, entry.info, (ttl) => ttl - age);
    return withId(aged, query.id);
  }

  /// Stores [response] (already parsed as [info]) for [query], if cacheable.
  void store(DnsQuery query, Uint8List response, DnsResponseInfo info) {
    final ttl = _cacheTtl(info);
    if (ttl == null || ttl <= 0) return;
    final key = cacheKeyOf(query);
    _entries
      ..remove(key)
      ..[key] = _Entry(
        response: response,
        info: info,
        ttl: ttl,
        storedAt: _clock.elapsed,
      );
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  void clear() => _entries.clear();

  static int? _cacheTtl(DnsResponseInfo info) {
    if (info.truncated) return null;
    return switch (info.rcode) {
      DnsRcode.noError when info.answerCount > 0 => info.minTtl,
      DnsRcode.noError || DnsRcode.nxDomain => info.negativeTtl,
      _ => null,
    };
  }
}

final class _Entry {
  _Entry({
    required this.response,
    required this.info,
    required this.ttl,
    required this.storedAt,
  });

  final Uint8List response;
  final DnsResponseInfo info;
  final int ttl;
  final Duration storedAt;
}
