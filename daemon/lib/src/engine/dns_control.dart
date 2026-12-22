import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/dns/dns_resolver.dart';
import 'package:verroudns_daemon/src/dns/doh_endpoint.dart';
import 'package:verroudns_daemon/src/dns/doh_upstream.dart';
import 'package:verroudns_daemon/src/dns/domain_filter.dart';
import 'package:verroudns_daemon/src/dns/failover_upstream.dart';
import 'package:verroudns_daemon/src/dns/upstream.dart';
import 'package:verroudns_daemon/src/net/bootstrap_connector.dart';
import 'package:verroudns_daemon/src/storage/engine_config.dart';

/// What the engine needs from the local DNS server (injectable for tests).
abstract interface class DnsControl {
  /// Label of the upstream in use.
  String get upstreamLabel;

  /// NextDNS profile to forward to (`null`: no profile, before setup).
  /// Applied at once unless the fallback mode is on (then when it ends).
  void setNextDnsProfile(String? profileId);

  /// Switches to [endpoints], in order of preference (see
  /// `FailoverUpstream`). Returns the label of the one in use.
  Future<String> useFallback(List<DohEndpoint> endpoints);

  /// Back to NextDNS after the fallback mode.
  void leaveFallback();

  /// Domains of the active blocks, blocked by the local server (`null`:
  /// none).
  void setLocalFilter(Set<String>? domains);

  /// Domains of the downloaded anti-bypass list, exceptions taken out
  /// (`null`: no list). Already normalized.
  void setBypassFilter(Set<String>? domains);

  void clearCache();

  /// One real DoH query to NextDNS, whatever the upstream in use.
  Future<bool> probeNextDns();

  /// How many reference points accept a TLS connection.
  Future<int> probeReferencePoints(List<ReferencePoint> points);

  /// Resolves [hosts] through the NextDNS tunnel (decision 004).
  Future<Map<String, List<String>>> resolveViaNextDns(List<String> hosts);

  /// Addresses of `dns.nextdns.io` to try before the built-in ones. Applied
  /// immediately to the NextDNS upstream when they change.
  void useNextDnsAddresses(List<String> addresses);

  /// The network changed: the next queries open new connections instead of
  /// waiting on ones that may be dead. Calls in flight are left alone.
  void resetConnections();

  Future<void> close();
}

/// [DnsControl] over a [DnsResolver] (the server owns the sockets).
final class ResolverDnsControl implements DnsControl {
  /// [resolver] must already forward to NextDNS for [initialProfileId].
  ResolverDnsControl({
    required this.resolver,
    required String? initialProfileId,
    required this.deviceName,
    required this.upstreamFactory,
    List<String> initialKnownIps = const [],
    this.failClosed = false,
    this.fallbackUpstreamFactory,
    this.onNextDnsResult,
    this.probeHost = DohEndpoint.nextDnsHost,
    this.log,
    MonotonicClock? clock,
    this.errorLogInterval = const Duration(seconds: 30),
    this.repeatErrorLogInterval = const Duration(minutes: 5),
  }) : _profileId = initialProfileId,
       _knownIps = _validIps(initialKnownIps),
       _clock = clock ?? StopwatchMonotonicClock() {
    _nextDns = _Observed(resolver.upstream, this);
    resolver.switchUpstream(_nextDns);
  }

  /// The NextDNS DoH endpoint for a profile (`null`: no profile).
  static DohEndpoint nextDnsEndpoint(
    String? profileId,
    String deviceName, [
    List<String> knownIps = const [],
  ]) => profileId == null
      ? DohEndpoint(
          label: 'NextDNS',
          url: Uri.parse('https://${DohEndpoint.nextDnsHost}/dns-query'),
          bootstrapIps: {...knownIps, ...DohEndpoint.nextDnsAnycastIps},
        )
      : DohEndpoint.nextDns(
          profileId: profileId,
          deviceName: deviceName,
          knownIps: knownIps,
        );

  final DnsResolver resolver;
  final String deviceName;
  final DnsUpstream Function(DohEndpoint endpoint) upstreamFactory;

  /// Builds each server of the fallback mode (default: [upstreamFactory]).
  final DnsUpstream Function(DohEndpoint endpoint)? fallbackUpstreamFactory;

  /// Called with the outcome of every exchange with NextDNS (traffic and
  /// probes).
  final void Function({required bool ok})? onNextDnsResult;
  final String probeHost;

  /// The state and its copy are lost (degraded mode): [resolver] was given
  /// an upstream that never answers, and it is never replaced.
  final bool failClosed;
  final void Function(String message)? log;
  final MonotonicClock _clock;

  /// Minimum time between two DoH failure logs when the error text changes.
  final Duration errorLogInterval;

  /// Periodic reminder when the exact same DoH error keeps happening.
  final Duration repeatErrorLogInterval;

  late _Observed _nextDns;
  String? _profileId;
  DnsUpstream? _fallback;
  List<String> _knownIps;
  bool _dohFailing = false;
  String? _lastErrorLogged;
  Duration? _lastErrorAt;

  @override
  String get upstreamLabel => resolver.upstream.label;

  @override
  void setNextDnsProfile(String? profileId) {
    if (failClosed || profileId == _profileId) return;
    _replaceNextDns(profileId);
  }

  void _replaceNextDns(String? profileId) {
    final previous = _nextDns;
    _nextDns = _Observed(
      upstreamFactory(nextDnsEndpoint(profileId, deviceName, _knownIps)),
      this,
    );
    _profileId = profileId;
    if (_fallback == null) resolver.switchUpstream(_nextDns);
    previous.close();
  }

  @override
  Future<String> useFallback(List<DohEndpoint> endpoints) async {
    final servers = FailoverUpstream(
      endpoints.map(fallbackUpstreamFactory ?? upstreamFactory),
      clock: _clock,
      log: log,
    );
    // Finds the server that answers before the first real query.
    await _answers(servers);
    final previous = _fallback;
    _fallback = servers;
    resolver.switchUpstream(servers);
    previous?.close();
    return servers.label;
  }

  @override
  void leaveFallback() {
    final fallback = _fallback;
    if (fallback == null) return;
    _fallback = null;
    resolver.switchUpstream(_nextDns);
    fallback.close();
  }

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
  void clearCache() => resolver.clearCache();

  @override
  void resetConnections() {
    for (final upstream in [_nextDns._inner, ?_fallback]) {
      if (upstream is ReconnectingUpstream) upstream.resetConnections();
    }
  }

  @override
  Future<bool> probeNextDns() => _answers(_nextDns);

  Future<bool> _answers(DnsUpstream upstream) async {
    try {
      final response = await upstream.exchange(
        buildQuery(probeHost, DnsType.a),
      );
      DnsResponseInfo.parse(response);
      return true;
    } on Object {
      return false;
    }
  }

  @override
  Future<int> probeReferencePoints(List<ReferencePoint> points) async {
    final results = await Future.wait([
      for (final point in points) _reachable(point),
    ]);
    return results.where((ok) => ok).length;
  }

  static Future<bool> _reachable(ReferencePoint point) async {
    try {
      final task = await BootstrapConnector(addresses: point.ips)
          .call(Uri(scheme: 'https', host: point.host, port: 443), null, null);
      (await task.socket).destroy();
      return true;
    } on Object {
      return false;
    }
  }

  @override
  Future<Map<String, List<String>>> resolveViaNextDns(
    List<String> hosts,
  ) async => {
    for (final host in hosts)
      host: [
        for (final address in await resolveHostViaUpstream(_nextDns, host))
          address.address,
      ],
  };

  @override
  void useNextDnsAddresses(List<String> addresses) {
    final valid = _validIps(addresses);
    if (_sameList(valid, _knownIps)) return;
    _knownIps = valid;
    // The state is lost: nothing resolves, whatever the addresses.
    if (failClosed) return;
    _replaceNextDns(_profileId);
  }

  void _recordResult({required bool ok, Object? error}) {
    onNextDnsResult?.call(ok: ok);
    // The engine already says why nothing resolves.
    if (failClosed) return;
    if (ok) {
      if (_dohFailing) {
        _dohFailing = false;
        _lastErrorLogged = null;
        _lastErrorAt = null;
        log?.call('DoH NextDNS : de nouveau joignable.');
      }
      return;
    }
    final message = error is UpstreamException ? error.message : '$error';
    final now = _clock.elapsed;
    final shouldLog =
        !_dohFailing ||
        (message != _lastErrorLogged &&
            (_lastErrorAt == null ||
                now - _lastErrorAt! >= errorLogInterval)) ||
        (_lastErrorAt != null && now - _lastErrorAt! >= repeatErrorLogInterval);
    _dohFailing = true;
    if (shouldLog) {
      _lastErrorLogged = message;
      _lastErrorAt = now;
      log?.call('DoH NextDNS en échec : $message');
    }
  }

  static List<String> _validIps(List<String> addresses) => [
    for (final ip in addresses)
      if (InternetAddress.tryParse(ip) != null) ip,
  ];

  static bool _sameList(List<String> a, List<String> b) =>
      a.length == b.length &&
      [for (var i = 0; i < a.length; i++) a[i] == b[i]].every((ok) => ok);

  @override
  Future<void> close() async {
    _fallback?.close();
    _nextDns.close();
  }
}

/// Reports every NextDNS exchange to [ResolverDnsControl._recordResult].
final class _Observed implements DnsUpstream {
  _Observed(this._inner, this._owner);

  final DnsUpstream _inner;
  final ResolverDnsControl _owner;

  @override
  String get label => _inner.label;

  @override
  Future<Uint8List> exchange(Uint8List query) async {
    try {
      final response = await _inner.exchange(query);
      _owner._recordResult(ok: true);
      return response;
    } on Object catch (e) {
      _owner._recordResult(ok: false, error: e);
      rethrow;
    }
  }

  @override
  void close() => _inner.close();
}
