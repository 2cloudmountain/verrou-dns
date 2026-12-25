import 'dart:convert';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/dns/doh_endpoint.dart';

/// Delays of the engine loops (decision 006).
final class EngineTimings {
  const EngineTimings({
    required this.dnsProbeInterval,
    this.healthInterval = const Duration(seconds: 15),
    this.maxRefreshInterval = const Duration(seconds: 60),
    this.trustedTimePersistInterval = const Duration(minutes: 1),
    this.challengeIdleTimeout = const Duration(hours: 1),
    this.updateCheckInterval = const Duration(seconds: 3),
  });

  static const release = EngineTimings(dnsProbeInterval: Duration(seconds: 30));

  static const dev = EngineTimings(dnsProbeInterval: Duration(seconds: 10));

  static const EngineTimings current = kVerrouDev ? dev : release;

  /// Time between two test queries to the DNS servers.
  final Duration dnsProbeInterval;

  /// System enforcement, kill switch and health checks.
  final Duration healthInterval;

  /// Longest time between two evaluations of schedules and locks.
  final Duration maxRefreshInterval;
  final Duration trustedTimePersistInterval;
  final Duration challengeIdleTimeout;

  /// Time between two tries to confirm an update (decision 024, D9).
  final Duration updateCheckInterval;
}

/// Owner-tunable settings (`config.json`, optional).
final class EngineConfig {
  EngineConfig({
    required Iterable<DohEndpoint> dnsServers,
    this.timings = EngineTimings.current,
  }) : dnsServers = List.unmodifiable(dnsServers) {
    if (this.dnsServers.isEmpty) {
      throw const FormatException('config: at least one DNS server');
    }
  }

  /// Cloudflare, then Google (decision 024, D2).
  factory EngineConfig.defaults({
    EngineTimings timings = EngineTimings.current,
  }) => EngineConfig(
    dnsServers: [DohEndpoint.cloudflare(), DohEndpoint.google()],
    timings: timings,
  );

  /// Reads [file] when it exists, else the defaults. Throws a
  /// [FormatException] when the file is invalid: the owner must fix it
  /// rather than have it silently ignored.
  ///
  /// `fallbackUpstreams` keeps the name it had with NextDNS; a file of that
  /// time may also have `referencePoints`, ignored now.
  factory EngineConfig.load(File file) {
    if (!file.existsSync()) return EngineConfig.defaults();
    // Decoded here: readAsStringSync reports bad UTF-8 as a file error.
    final text = utf8.decode(file.readAsBytesSync());
    final json = asJsonMap(jsonDecode(text), 'config');
    if (json['schemaVersion'] != 1) {
      throw const FormatException('config: schemaVersion must be 1');
    }
    final servers = json['fallbackUpstreams'];
    if (servers == null) return EngineConfig.defaults();
    return EngineConfig(
      dnsServers: [
        for (final (i, raw) in _list(servers, 'fallbackUpstreams').indexed)
          _endpoint(asJsonMap(raw, 'fallbackUpstreams[$i]')),
      ],
    );
  }

  /// DoH servers, in order of preference.
  final List<DohEndpoint> dnsServers;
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
          throw FormatException(
            'config: invalid IP address '
            '${ip is String ? ip : describeJson(ip)}',
          ),
    ];
  }

  static DohEndpoint _endpoint(JsonMap json) {
    final label = json['label'];
    final rawUrl = json['url'];
    final url = rawUrl is String ? Uri.tryParse(rawUrl) : null;
    if (label is! String || label.isEmpty) {
      throw const FormatException('config: DNS server without "label"');
    }
    if (url == null || url.scheme != 'https' || url.host.isEmpty) {
      throw FormatException('config: invalid DoH URL for $label');
    }
    return DohEndpoint(label: label, url: url, bootstrapIps: _ips(json));
  }
}
