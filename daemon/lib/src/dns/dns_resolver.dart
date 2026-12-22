import 'dart:async';
import 'dart:typed_data';

import 'package:verroudns_daemon/src/dns/dns_cache.dart';
import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/dns/domain_filter.dart';
import 'package:verroudns_daemon/src/dns/upstream.dart';

/// How a query reached the server: UDP responses are size-limited.
enum DnsTransport { udp, tcp }

/// How a query was answered.
enum DnsOutcome {
  /// Blocked by the anti-bypass list (always on, PLAN §4.4).
  blockedAntiBypass,

  /// Blocked by the local filter: a domain of an active block.
  blockedLocally,

  /// Blocked by the downloaded anti-bypass list (decision 024).
  blockedByBypassList,

  /// Served from the cache.
  cached,

  /// Forwarded to the upstream.
  forwarded,

  /// The upstream failed: SERVFAIL (fail-closed, PLAN §3.6).
  upstreamFailed,

  /// Malformed or unsupported query.
  rejected,
}

/// One handled query. V2 extension point for statistics (PLAN §10), and
/// debug output for the manual tool. Not persisted in V1.
final class DnsQueryEvent {
  const DnsQueryEvent({
    required this.question,
    required this.outcome,
    required this.upstream,
    this.error,
  });

  /// `null` when the query could not be parsed.
  final DnsQuestion? question;
  final DnsOutcome outcome;
  final String upstream;
  final Object? error;
}

/// Answers DNS queries (PLAN §5.1). Transport-agnostic and free of `dart:io`:
/// the sockets live in `DnsServer`.
///
/// Order: anti-bypass list → local filter (blocks) → downloaded list →
/// cache → upstream. A blocked name gets NXDOMAIN (decision 004). The upstream
/// is interchangeable at runtime.
final class DnsResolver {
  DnsResolver({
    required this._upstream,
    required this.cache,
    FilterSource? antiBypass,
    this.localFilter,
    this.bypassFilter,
    this.maxTtl = const Duration(minutes: 5),
    this.maxUdpPayload = 1232,
    this.onQuery,
  }) : _antiBypass = antiBypass ?? DomainSetFilter.empty();

  final DnsCache cache;

  /// Upper bound of the TTLs returned to clients and kept in the cache, so a
  /// newly blocked domain is not kept for hours by the OS cache.
  final Duration maxTtl;

  /// Largest UDP response sent, whatever the client announces (1232 is the
  /// DNS Flag Day 2020 recommendation; larger answers go through TCP).
  final int maxUdpPayload;

  final void Function(DnsQueryEvent event)? onQuery;

  DnsUpstream _upstream;
  final FilterSource _antiBypass;

  /// Same question in flight: one upstream request shared by all askers.
  final _inFlight = <DnsCacheKey, Future<(Uint8List, DnsResponseInfo)>>{};

  /// Bumped by every cache reset: an answer asked before a reset is still
  /// returned to its askers, but never stored afterwards.
  int _generation = 0;

  DnsUpstream get upstream => _upstream;

  /// Switches to another upstream (e.g. fallback mode and back) and clears
  /// the cache. The caller closes the previous upstream if it is done with it.
  void switchUpstream(DnsUpstream upstream) {
    _upstream = upstream;
    clearCache();
  }

  /// Forgets every answer, including those still on their way: a query sent
  /// before the reset (e.g. just before a domain is blocked) must not put its
  /// stale answer back in the cache, and later askers do not join it.
  void clearCache() {
    _generation++;
    _inFlight.clear();
    cache.clear();
  }

  /// The domains of the active blocks (`null`: none). Checked before the
  /// cache, so a change applies to the next query.
  FilterSource? localFilter;

  /// The downloaded anti-bypass list, exceptions taken out (`null`: none).
  /// Checked after [localFilter]: a block always wins over an exception.
  FilterSource? bypassFilter;

  /// Answers [message]. Returns `null` when nothing should be sent back
  /// (a response, or garbage without a usable header).
  Future<Uint8List?> resolve(Uint8List message, DnsTransport transport) =>
      _resolve(message, transport, retried: false);

  Future<Uint8List?> _resolve(
    Uint8List message,
    DnsTransport transport, {
    required bool retried,
  }) async {
    final DnsQuery query;
    try {
      query = DnsQuery.parse(message);
    } on DnsFormatException catch (e) {
      _emit(null, DnsOutcome.rejected, e);
      return _formErr(message);
    }
    final name = query.question.name;

    if (_antiBypass.blocks(name)) {
      _emit(query.question, DnsOutcome.blockedAntiBypass);
      return query.emptyResponse(DnsRcode.nxDomain);
    }
    if (localFilter?.blocks(name) ?? false) {
      _emit(query.question, DnsOutcome.blockedLocally);
      return query.emptyResponse(DnsRcode.nxDomain);
    }
    if (bypassFilter?.blocks(name) ?? false) {
      _emit(query.question, DnsOutcome.blockedByBypassList);
      return query.emptyResponse(DnsRcode.nxDomain);
    }

    final cached = cache.lookup(query);
    if (cached != null) {
      _emit(query.question, DnsOutcome.cached);
      return _fit(cached, query, transport);
    }

    final upstream = _upstream;
    try {
      final (response, info) = await _forward(query, upstream);
      _emit(query.question, DnsOutcome.forwarded);
      return _fit(withId(response, query.id), query, transport, info);
    } on Object catch (e) {
      // The upstream was replaced while this query was on its way (new
      // NextDNS addresses, fallback mode): its socket may have been closed
      // under it. Asked again once from the start, filters included, since
      // the local filter may have changed with the upstream (CI,
      // 2026-12-16).
      if (!retried && !identical(_upstream, upstream)) {
        return await _resolve(message, transport, retried: true);
      }
      _emit(query.question, DnsOutcome.upstreamFailed, e);
      return query.emptyResponse(DnsRcode.servFail);
    }
  }

  Future<(Uint8List, DnsResponseInfo)> _forward(
    DnsQuery query,
    DnsUpstream upstream,
  ) {
    final key = cacheKeyOf(query);
    final running = _inFlight[key];
    if (running != null) return running;
    final exchange = _exchange(query, upstream, _generation);
    _inFlight[key] = exchange;
    // Only this request's entry: a reset may have started another one.
    void forget() {
      if (identical(_inFlight[key], exchange)) unawaited(_inFlight.remove(key));
    }

    unawaited(exchange.then((_) => forget(), onError: (Object _) => forget()));
    return exchange;
  }

  Future<(Uint8List, DnsResponseInfo)> _exchange(
    DnsQuery query,
    DnsUpstream upstream,
    int generation,
  ) async {
    final raw = await upstream.exchange(withId(query.bytes, 0));
    final DnsResponseInfo info;
    try {
      info = DnsResponseInfo.parse(raw);
    } on DnsFormatException catch (e) {
      throw UpstreamException('${upstream.label}: malformed response', e);
    }
    if (info.question != query.question) {
      throw UpstreamException(
        '${upstream.label}: response for another question '
        '(${info.question})',
      );
    }
    final maxSeconds = maxTtl.inSeconds;
    final response = withTtls(
      raw,
      info,
      (ttl) => ttl > maxSeconds ? maxSeconds : ttl,
    );
    final capped = DnsResponseInfo.parse(response);
    // Not cached if the cache was reset meanwhile (new block, new upstream).
    if (generation == _generation) cache.store(query, response, capped);
    return (response, capped);
  }

  Uint8List _fit(
    Uint8List response,
    DnsQuery query,
    DnsTransport transport, [
    DnsResponseInfo? info,
  ]) {
    if (transport == DnsTransport.tcp) return response;
    final limit = query.udpPayloadSize < maxUdpPayload
        ? query.udpPayloadSize
        : maxUdpPayload;
    if (response.length <= limit) return response;
    return truncatedResponse(response, info ?? DnsResponseInfo.parse(response));
  }

  /// FORMERR echoing the ID, or `null` if not even a query header.
  static Uint8List? _formErr(Uint8List message) {
    if (message.length < dnsHeaderLength || message[2] & 0x80 != 0) {
      return null;
    }
    final out = Uint8List(dnsHeaderLength)
      ..[0] = message[0]
      ..[1] = message[1]
      ..[2] =
          0x80 |
          (message[2] & 0x79) // QR, opcode, RD.
      ..[3] = 0x80 | DnsRcode.formErr;
    return out;
  }

  void _emit(DnsQuestion? question, DnsOutcome outcome, [Object? error]) {
    onQuery?.call(
      DnsQueryEvent(
        question: question,
        outcome: outcome,
        upstream: _upstream.label,
        error: error,
      ),
    );
  }
}
