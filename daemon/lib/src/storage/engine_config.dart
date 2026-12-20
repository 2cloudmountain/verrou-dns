import 'dart:convert';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/dns/doh_endpoint.dart';

/// A server whose answer proves that Internet is reachable (PLAN §3.6): a TLS
/// handshake to one of [ips], with the certificate checked on [host].
final class ReferencePoint {
  ReferencePoint({required this.host, required Iterable<String> ips})
    : ips = List.unmodifiable(ips) {
    if (this.ips.isEmpty) throw ArgumentError.value(ips, 'ips', 'is empty');
  }

  final String host;
  final List<String> ips;

  @override
  String toString() => '$host (${ips.join(', ')})';
}

/// Delays of the engine loops (decision 006). Development builds use shorter
/// fallback delays (PLAN §7).
final class EngineTimings {
  const EngineTimings({
    required this.dohFailureBeforeFallback,
    required this.fallbackDuration,
    required this.dohProbeInterval,
    this.apiDeniedBeforeLoss = const Duration(minutes: 10),
    this.apiAnswerFreshness = const Duration(minutes: 2),
    this.healthInterval = const Duration(seconds: 15),
    this.reconcileInterval = const Duration(seconds: 90),
    this.maxRefreshInterval = const Duration(seconds: 60),
    this.bootstrapRefreshInterval = const Duration(hours: 1),
    this.trustedTimePersistInterval = const Duration(minutes: 1),
    this.challengeIdleTimeout = const Duration(hours: 1),
  });

  static const release = EngineTimings(
    dohFailureBeforeFallback: FallbackDelays.releaseAvailableAfter,
    fallbackDuration: FallbackDelays.releaseDuration,
    dohProbeInterval: Duration(seconds: 30),
  );

  static const dev = EngineTimings(
    dohFailureBeforeFallback: FallbackDelays.devAvailableAfter,
    fallbackDuration: FallbackDelays.devDuration,
    dohProbeInterval: Duration(seconds: 10),
  );

  static const EngineTimings current = kVerrouDev ? dev : release;

  /// Continuous NextDNS DoH failure needed before fallback is available.
  final Duration dohFailureBeforeFallback;

  /// How long the fallback mode lasts once activated (renewable).
  final Duration fallbackDuration;
  final Duration dohProbeInterval;

  /// Continuous 401/403 needed before the API-loss mode.
  final Duration apiDeniedBeforeLoss;

  /// An API answer younger than this proves Internet is reachable (option 3).
  final Duration apiAnswerFreshness;

  /// System enforcement, kill switch and health checks.
  final Duration healthInterval;
  final Duration reconcileInterval;

  /// Longest time between two evaluations of schedules and locks.
  final Duration maxRefreshInterval;
  final Duration bootstrapRefreshInterval;
  final Duration trustedTimePersistInterval;
  final Duration challengeIdleTimeout;
}

/// Owner-tunable settings (`config.json`, optional). Option 3 of the owner
/// (2026-12-01): the plan's reference points and fallback DoH stay, but can
/// be replaced.
final class EngineConfig {
  EngineConfig({
    required Iterable<ReferencePoint> referencePoints,
    required Iterable<DohEndpoint> fallbackEndpoints,
    this.timings = EngineTimings.current,
  }) : referencePoints = List.unmodifiable(referencePoints),
       fallbackEndpoints = List.unmodifiable(fallbackEndpoints) {
    if (this.fallbackEndpoints.isEmpty) {
      throw const FormatException('config: at least one fallback DoH');
    }
  }

  /// The plan's values (§3.6).
  factory EngineConfig.defaults({
    EngineTimings timings = EngineTimings.current,
  }) => EngineConfig(
    referencePoints: defaultReferencePoints,
    fallbackEndpoints: [DohEndpoint.cloudflare(), DohEndpoint.google()],
    timings: timings,
  );

  /// Reads [file] when it exists, else the defaults. Throws a
  /// [FormatException] when the file is invalid: the owner must fix it
  /// rather than have it silently ignored.
  factory EngineConfig.load(File file) {
    if (!file.existsSync()) return EngineConfig.defaults();
    // Decoded here: readAsStringSync reports bad UTF-8 as a file error.
    final text = utf8.decode(file.readAsBytesSync());
    final json = asJsonMap(jsonDecode(text), 'config');
    if (json['schemaVersion'] != 1) {
      throw const FormatException('config: schemaVersion must be 1');
    }
    final defaults = EngineConfig.defaults();
    final points = json['referencePoints'];
    final upstreams = json['fallbackUpstreams'];
    return EngineConfig(
      referencePoints: points == null
          ? defaults.referencePoints
          : [
              for (final (i, raw) in _list(points, 'referencePoints').indexed)
                _referencePoint(asJsonMap(raw, 'referencePoints[$i]')),
            ],
      fallbackEndpoints: upstreams == null
          ? defaults.fallbackEndpoints
          : [
              for (final (i, raw) in _list(
                upstreams,
                'fallbackUpstreams',
              ).indexed)
                _endpoint(asJsonMap(raw, 'fallbackUpstreams[$i]')),
            ],
    );
  }

  static final defaultReferencePoints = [
    ReferencePoint(host: 'one.one.one.one', ips: const ['1.1.1.1', '1.0.0.1']),
    ReferencePoint(
      host: 'dns.quad9.net',
      ips: const ['9.9.9.9', '149.112.112.112'],
    ),
    ReferencePoint(host: 'dns.google', ips: const ['8.8.8.8', '8.8.4.4']),
  ];

  /// Reference points that must answer (with no recent API answer).
  static const requiredReferencePoints = 2;

  final List<ReferencePoint> referencePoints;

  /// Tried in order when the fallback mode starts.
  final List<DohEndpoint> fallbackEndpoints;
  final EngineTimings timings;

  static List<Object?> _list(Object? value, String key) {
    if (value is List<Object?>) return value;
    throw FormatException('config: "$key" must be a list');
  }

  static List<String> _ips(JsonMap json) {
    final raw = json['ips'];
    if (raw is! List<Object?> || raw.isEmpty) {
      throw const FormatException('config: "ips" must be a non-empty list');
    }
    return [
      for (final ip in raw)
        if (ip is String && InternetAddress.tryParse(ip) != null)
          ip
        else
          throw FormatException('config: invalid IP address $ip'),
    ];
  }

  static ReferencePoint _referencePoint(JsonMap json) {
    final host = json['host'];
    if (host is! String || host.isEmpty) {
      throw const FormatException('config: reference point without "host"');
    }
    return ReferencePoint(host: host, ips: _ips(json));
  }

  static DohEndpoint _endpoint(JsonMap json) {
    final label = json['label'];
    final rawUrl = json['url'];
    final url = rawUrl is String ? Uri.tryParse(rawUrl) : null;
    if (label is! String || label.isEmpty) {
      throw const FormatException('config: fallback DoH without "label"');
    }
    if (url == null || url.scheme != 'https' || url.host.isEmpty) {
      throw FormatException('config: invalid DoH URL for $label');
    }
    return DohEndpoint(label: label, url: url, bootstrapIps: _ips(json));
  }
}
