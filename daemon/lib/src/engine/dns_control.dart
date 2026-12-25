import 'dart:typed_data';

import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/dns/dns_resolver.dart';
import 'package:verroudns_daemon/src/dns/domain_filter.dart';
import 'package:verroudns_daemon/src/dns/upstream.dart';

/// What the engine needs from the local DNS server (injectable for tests).
abstract interface class DnsControl {
  /// Label of the DNS server in use.
  String get upstreamLabel;

  /// Domains of the active blocks, blocked by the local server (`null`:
  /// none).
  void setLocalFilter(Set<String>? domains);

  /// Domains of the downloaded anti-bypass list, exceptions taken out
  /// (`null`: no list). Already normalized.
  void setBypassFilter(Set<String>? domains);

  /// Whether a query for [domain] is answered as blocked now.
  bool blocks(String domain);

  void clearCache();

  /// One real DoH query: whether a DNS server answers.
  Future<bool> probe();

  /// The network changed: the next queries open new connections instead of
  /// waiting on ones that may be dead. Calls in flight are left alone.
  void resetConnections();

  Future<void> close();
}

/// [DnsControl] over a [DnsResolver] (the server owns the sockets).
final class ResolverDnsControl implements DnsControl {
  /// Observes and owns the upstream of [resolver].
  ResolverDnsControl({
    required this.resolver,
    this.onResult,
    this.probeHost = 'example.com',
  }) : _servers = resolver.upstream {
    resolver.switchUpstream(_Observed(_servers, onResult));
  }

  final DnsResolver resolver;

  /// Called with the outcome of every exchange (traffic and probes).
  final void Function({required bool ok})? onResult;
  final String probeHost;
  final DnsUpstream _servers;

  @override
  String get upstreamLabel => _servers.label;

  @override
  void setLocalFilter(Set<String>? domains) {
    resolver.localFilter = domains == null || domains.isEmpty
        ? null
        : DomainSetFilter(domains);
  }

  @override
  void setBypassFilter(Set<String>? domains) {
    resolver.bypassFilter = domains == null
        ? null
        : DomainSetFilter.normalized(domains);
  }

  @override
  bool blocks(String domain) => resolver.blocks(domain);

  @override
  void clearCache() => resolver.clearCache();

  @override
  void resetConnections() {
    if (_servers case final ReconnectingUpstream servers) {
      servers.resetConnections();
    }
  }

  @override
  Future<bool> probe() async {
    try {
      final response = await resolver.upstream.exchange(
        buildQuery(probeHost, DnsType.a),
      );
      DnsResponseInfo.parse(response);
      return true;
    } on Object {
      return false;
    }
  }

  @override
  Future<void> close() async => _servers.close();
}

/// Reports the outcome of every exchange.
final class _Observed implements DnsUpstream {
  _Observed(this._inner, this._onResult);

  final DnsUpstream _inner;
  final void Function({required bool ok})? _onResult;

  @override
  String get label => _inner.label;

  @override
  Future<Uint8List> exchange(Uint8List query) async {
    try {
      final response = await _inner.exchange(query);
      _onResult?.call(ok: true);
      return response;
    } on Object {
      _onResult?.call(ok: false);
      rethrow;
    }
  }

  @override
  void close() => _inner.close();
}
