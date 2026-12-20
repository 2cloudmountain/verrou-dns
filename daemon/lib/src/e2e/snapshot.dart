import 'package:meta/meta.dart';

/// One network adapter as the system test sees it: its **static** DNS
/// (comma-separated, empty for automatic) for IPv4 and IPv6 (`null` when
/// the adapter has no IPv6 `NameServer` value, which also means
/// automatic). The DNS in effect is not kept: it depends on DHCP and
/// on the router (decision 012 §5).
@immutable
final class AdapterSnapshot {
  const AdapterSnapshot({
    required this.name,
    required this.ipv4,
    required this.ipv6,
    required this.isUp,
  });

  factory AdapterSnapshot.fromJson(Map<String, Object?> json) =>
      AdapterSnapshot(
        name: json['name']! as String,
        ipv4: json['ipv4']! as String,
        ipv6: json['ipv6'] as String?,
        isUp: json['isUp']! as bool,
      );

  final String name;
  final String ipv4;
  final String? ipv6;
  final bool isUp;

  Map<String, Object?> toJson() => {
    'name': name,
    'ipv4': ipv4,
    'ipv6': ipv6,
    'isUp': isUp,
  };

  static String show(String? servers) => servers == null
      ? 'auto (aucune valeur)'
      : (servers.isEmpty ? 'auto' : servers);
}

/// What VerrouDNS manages on the machine, at one moment (decision 012 §5).
/// Read-only to take; compared before and after each uninstall.
@immutable
final class SystemSnapshot {
  const SystemSnapshot({
    required this.adapters,
    required this.firewallRules,
    required this.policies,
    required this.services,
    required this.paths,
    required this.port53,
  });

  factory SystemSnapshot.fromJson(Map<String, Object?> json) {
    Map<String, T> map<T>(String key, T Function(Object? v) read) => {
      for (final MapEntry(:key, :value)
          in (json[key]! as Map<String, Object?>).entries)
        key: read(value),
    };
    return SystemSnapshot(
      adapters: map(
        'adapters',
        (v) => AdapterSnapshot.fromJson(v! as Map<String, Object?>),
      ),
      firewallRules: map('firewallRules', (v) => v! as String),
      policies: map('policies', (v) => v as String?),
      services: map('services', (v) => v as String?),
      paths: map('paths', (v) => v! as bool),
      port53: [for (final l in json['port53']! as List<Object?>) l! as String],
    );
  }

  /// By adapter GUID.
  final Map<String, AdapterSnapshot> adapters;

  /// By rule name: `absente`, `conforme` or `incorrecte`.
  final Map<String, String> firewallRules;

  /// By `<browser> <value name>`: the value as text, `null` when absent.
  final Map<String, String?> policies;

  /// By service name: its state, `null` when the service does not exist.
  final Map<String, String?> services;

  /// Files and folders of VerrouDNS-dev: whether each exists.
  final Map<String, bool> paths;

  /// Port 53 listeners: `UDP 127.0.0.1:53 : verroudns.exe (PID 25584)`.
  final List<String> port53;

  bool get anyService => services.values.any((s) => s != null);

  Map<String, Object?> toJson() => {
    'adapters': {
      for (final MapEntry(:key, :value) in adapters.entries)
        key: value.toJson(),
    },
    'firewallRules': firewallRules,
    'policies': policies,
    'services': services,
    'paths': paths,
    'port53': port53,
  };

  /// Readable text for the report.
  String describe() {
    final out = StringBuffer('Cartes (DNS statique) :\n');
    for (final a in adapters.values) {
      out.writeln(
        '  ${a.name} [${a.isUp ? 'active' : 'inactive'}] : '
        'IPv4 ${AdapterSnapshot.show(a.ipv4)}, '
        'IPv6 ${AdapterSnapshot.show(a.ipv6)}',
      );
    }
    out.writeln('Pare-feu :');
    firewallRules.forEach((k, v) => out.writeln('  $k : $v'));
    out.writeln('Stratégies :');
    policies.forEach((k, v) => out.writeln('  $k = ${v ?? '(absente)'}'));
    out.writeln('Services :');
    services.forEach((k, v) => out.writeln('  $k : ${v ?? 'absent'}'));
    out.writeln('Fichiers :');
    paths.forEach((k, v) => out.writeln('  $k : ${v ? 'présent' : 'absent'}'));
    out.writeln('Port 53 :');
    if (port53.isEmpty) out.writeln('  personne n’écoute');
    for (final l in port53) {
      out.writeln('  $l');
    }
    return out.toString();
  }
}

/// A difference between two snapshots. [known] ones are shown but do not
/// fail the run (decision 012 §5).
@immutable
final class SnapshotDifference {
  const SnapshotDifference(this.description, {this.known = false});

  final String description;
  final bool known;

  @override
  String toString() => '${known ? '[connu] ' : ''}$description';
}

/// Every difference from [before] to [after].
///
/// An adapter present in only one of them is a known difference (the
/// Bluetooth adapter vanished during the M5 checklist); every other change
/// is new.
List<SnapshotDifference> diffSnapshots(
  SystemSnapshot before,
  SystemSnapshot after,
) {
  final diffs = <SnapshotDifference>[];
  for (final guid in {...before.adapters.keys, ...after.adapters.keys}) {
    final b = before.adapters[guid];
    final a = after.adapters[guid];
    if (b == null) {
      diffs.add(SnapshotDifference('carte apparue : ${a!.name}', known: true));
    } else if (a == null) {
      diffs.add(SnapshotDifference('carte disparue : ${b.name}', known: true));
    } else {
      if (a.ipv4 != b.ipv4) {
        diffs.add(
          SnapshotDifference(
            'DNS IPv4 de « ${b.name} » : ${AdapterSnapshot.show(b.ipv4)} → '
            '${AdapterSnapshot.show(a.ipv4)}',
          ),
        );
      }
      // No IPv6 `NameServer` value and an empty one both mean automatic:
      // `uninstall` writes the empty value back (seen on CI runners).
      if ((a.ipv6 ?? '') != (b.ipv6 ?? '')) {
        diffs.add(
          SnapshotDifference(
            'DNS IPv6 de « ${b.name} » : ${AdapterSnapshot.show(b.ipv6)} → '
            '${AdapterSnapshot.show(a.ipv6)}',
          ),
        );
      }
    }
  }
  void compare<T>(String what, Map<String, T> b, Map<String, T> a) {
    for (final key in {...b.keys, ...a.keys}) {
      if (b[key] != a[key]) {
        diffs.add(SnapshotDifference('$what $key : ${b[key]} → ${a[key]}'));
      }
    }
  }

  compare('règle', before.firewallRules, after.firewallRules);
  compare('stratégie', before.policies, after.policies);
  compare('service', before.services, after.services);
  compare('fichier', before.paths, after.paths);
  final portBefore = before.port53.map(_withoutPid).toSet();
  final portAfter = after.port53.map(_withoutPid).toSet();
  for (final l in portBefore.difference(portAfter)) {
    diffs.add(SnapshotDifference('port 53, n’écoute plus : $l'));
  }
  for (final l in portAfter.difference(portBefore)) {
    diffs.add(SnapshotDifference('port 53, nouvelle écoute : $l'));
  }
  return diffs;
}

String _withoutPid(String listener) =>
    listener.replaceFirst(RegExp(r'\s*\(PID \d+\)$'), '');
