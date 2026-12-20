import 'package:meta/meta.dart';
import 'package:verroudns_core/src/build_mode.dart';
import 'package:verroudns_core/src/json.dart';

/// Name of the dedicated NextDNS profile (PLAN §4.1, §7).
const String kNextDnsProfileName = kVerrouDev ? 'VerrouDNS-dev' : 'VerrouDNS';

/// One profile from `GET /profiles`.
@immutable
final class NextDnsProfileSummary {
  const NextDnsProfileSummary({
    required this.id,
    required this.name,
    required this.role,
  });

  factory NextDnsProfileSummary.fromJson(JsonMap json) => NextDnsProfileSummary(
    id: readField<String>(json, 'id'),
    name: readField<String?>(json, 'name'),
    role: readField<String?>(json, 'role') ?? 'owner',
  );

  final String id;

  /// `null` for an unnamed profile.
  final String? name;

  /// `owner`, `editor` or `viewer`.
  final String role;

  bool get canWrite => role == 'owner' || role == 'editor';

  @override
  bool operator ==(Object other) =>
      other is NextDnsProfileSummary &&
      other.id == id &&
      other.name == name &&
      other.role == role;

  @override
  int get hashCode => Object.hash(id, name, role);

  @override
  String toString() => 'NextDnsProfileSummary($id, $name, $role)';
}

/// An entry of the denylist or the allowlist.
@immutable
final class DomainListEntry {
  const DomainListEntry(this.id, {this.active = true});

  factory DomainListEntry.fromJson(JsonMap json) => DomainListEntry(
    readField<String>(json, 'id'),
    active: readField<bool?>(json, 'active') ?? true,
  );

  /// The domain (lowercase ASCII, as sent to the API).
  final String id;
  final bool active;

  JsonMap toJson() => {'id': id, 'active': active};

  @override
  bool operator ==(Object other) =>
      other is DomainListEntry && other.id == id && other.active == active;

  @override
  int get hashCode => Object.hash(id, active);

  @override
  String toString() => '$id${active ? '' : ' (inactive)'}';
}

/// A DNS rewrite of the profile (only its id and name matter to us).
@immutable
final class RewriteEntry {
  const RewriteEntry({required this.id, required this.name});

  factory RewriteEntry.fromJson(JsonMap json) => RewriteEntry(
    id: readField<String>(json, 'id'),
    name: readField<String?>(json, 'name') ?? '',
  );

  final String id;
  final String name;

  @override
  bool operator ==(Object other) =>
      other is RewriteEntry && other.id == id && other.name == name;

  @override
  int get hashCode => Object.hash(id, name);
}

/// The part of a profile that VerrouDNS reconciles, read in one
/// `GET /profiles/{id}`.
final class ProfileSnapshot {
  ProfileSnapshot({
    required this.id,
    required Iterable<DomainListEntry> denylist,
    required Iterable<DomainListEntry> allowlist,
    required Iterable<RewriteEntry> rewrites,
    required Map<String, JsonMap> sections,
  }) : denylist = List.unmodifiable(denylist),
       allowlist = List.unmodifiable(allowlist),
       rewrites = List.unmodifiable(rewrites),
       sections = Map.unmodifiable(sections);

  factory ProfileSnapshot.fromJson(JsonMap json) {
    List<T> list<T>(String key, T Function(JsonMap) parse) => [
      for (final (i, raw)
          in (readField<List<Object?>?>(json, key) ?? const []).indexed)
        parse(asJsonMap(raw, '$key[$i]')),
    ];
    return ProfileSnapshot(
      id: readField<String>(json, 'id'),
      denylist: list('denylist', DomainListEntry.fromJson),
      allowlist: list('allowlist', DomainListEntry.fromJson),
      rewrites: list('rewrites', RewriteEntry.fromJson),
      sections: {
        for (final MapEntry(:key, :value) in json.entries)
          if (value is Map<String, Object?>) key: value,
      },
    );
  }

  final String id;
  final List<DomainListEntry> denylist;
  final List<DomainListEntry> allowlist;
  final List<RewriteEntry> rewrites;

  /// Object-valued top-level fields (`parentalControl`, `security`...).
  final Map<String, JsonMap> sections;
}
