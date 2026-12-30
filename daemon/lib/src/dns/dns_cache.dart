import 'dart:math';
import 'dart:typed_data';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/dns/dns_message.dart';

/// Cache key: the question plus the flags that change the answer.
typedef DnsCacheKey = ({
  String name,
  int type,
  int klass,
  bool edns,
  bool dnssecOk,
  bool recursionDesired,
  bool checkingDisabled,
});

/// The cache key of [query].
DnsCacheKey cacheKeyOf(DnsQuery query) => (
  name: query.question.name,
  type: query.question.type,
  klass: query.question.klass,
  edns: query.hasEdns,
  dnssecOk: query.dnssecOk,
  recursionDesired: query.recursionDesired,
  checkingDisabled: query.checkingDisabled,
);

/// Response cache that respects TTLs (PLAN §5.1), on a monotonic clock.
///
/// - Positive answers live for their smallest TTL; negative answers
///   (NXDOMAIN, or no data) for the SOA negative TTL, and are not cached
///   without SOA. SERVFAIL, truncated and malformed responses are not cached.
/// - Served TTLs are decreased by the time spent in the cache.
/// - Least recently used entries are evicted beyond [maxEntries], or beyond
///   [maxBytes] of answers: one can reach 64 KB.
///
/// The filters are checked before the cache, so a cached answer never
/// outlives a newly active block.
final class DnsCache {
  DnsCache({
    required this._clock,
    this.maxEntries = 10000,
    this.maxBytes = 16 * 1024 * 1024,
  });

  final MonotonicClock _clock;
  final int maxEntries;
  final int maxBytes;

  // A map literal is a LinkedHashMap: insertion order = LRU order.
  final _entries = <DnsCacheKey, _Entry>{};

  int get length => _entries.length;

  /// Total size of the answers kept.
  int get bytes => _bytes;
  int _bytes = 0;

  _Entry? _remove(DnsCacheKey key) {
    final entry = _entries.remove(key);
    if (entry != null) _bytes -= entry.response.length;
    return entry;
  }

  void _add(DnsCacheKey key, _Entry entry) {
    _entries[key] = entry;
    _bytes += entry.response.length;
  }

  /// A cached response for [query] with its ID, question and remaining TTLs,
  /// or `null`.
  Uint8List? lookup(DnsQuery query) {
    final key = cacheKeyOf(query);
    final entry = _remove(key);
    if (entry == null) return null;
    final age = (_clock.elapsed - entry.storedAt).inSeconds;
    if (age >= entry.ttl) return null; // Expired: stays removed.
    _add(key, entry); // Most recently used goes last.
    final aged = age == 0
        ? entry.response
        : withTtls(entry.response, entry.info, (ttl) => ttl - age);
    return answerFor(query, aged);
  }

  /// Stores [response] (already parsed as [info]) for [query], if cacheable.
  void store(DnsQuery query, Uint8List response, DnsResponseInfo info) {
    final ttl = _cacheTtl(info);
    if (ttl == null || ttl <= 0) return;
    final key = cacheKeyOf(query);
    _remove(key);
    _add(
      key,
      _Entry(
        response: response,
        info: info,
        ttl: ttl,
        storedAt: _clock.elapsed,
      ),
    );
    while (_entries.length > maxEntries || _bytes > maxBytes) {
      _remove(_entries.keys.first);
    }
  }

  void clear() {
    _entries.clear();
    _bytes = 0;
  }

  static int? _cacheTtl(DnsResponseInfo info) {
    if (info.truncated) return null;
    final negative = info.negativeTtl;
    // `minTtl` covers the CNAMEs that may lead to a negative answer, and
    // `negative` the end of the chain: the first to expire counts.
    final both = negative == null ? info.minTtl : min(negative, info.minTtl!);
    return switch (info.rcode) {
      DnsRcode.noError when info.answerCount > 0 => both,
      DnsRcode.noError || DnsRcode.nxDomain => negative == null ? null : both,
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
