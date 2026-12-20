import 'package:meta/meta.dart';
import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/model/block.dart';
import 'package:verroudns_core/src/model/block_activity.dart';
import 'package:verroudns_core/src/nextdns/nextdns_models.dart';

// Pure reconciliation of the dedicated NextDNS profile (PLAN §4.2,
// docs/decisions/003). The app is the only source of truth of the profile.

/// A profile setting VerrouDNS imposes, e.g. `parentalControl.blockBypass`.
@immutable
final class EnforcedSetting {
  const EnforcedSetting(this.section, this.field, this.value);

  /// Top-level section of the profile, patched at `/profiles/{id}/{section}`.
  final String section;
  final String field;

  /// JSON value to impose (bool, number or string).
  final Object value;

  @override
  bool operator ==(Object other) =>
      other is EnforcedSetting &&
      other.section == section &&
      other.field == field &&
      other.value == value;

  @override
  int get hashCode => Object.hash(section, field, value);

  @override
  String toString() => '$section.$field = $value';
}

/// Settings imposed on the dedicated profile. Extensible.
const List<EnforcedSetting> kEnforcedSettings = [
  // "Block known methods for bypassing DNS filters."
  EnforcedSetting('parentalControl', 'blockBypass', true),
];

/// Domains VerrouDNS allows in the dedicated profile, whatever its settings
/// (decision 013). Fixed in the code: never editable through the local API,
/// or it would unblock anything. `blockBypass` blocks VPN providers, which
/// breaks their apps (Surfshark: no API, no WireGuard), while on Windows and
/// macOS a VPN does not bypass VerrouDNS (its DNS is rewritten and outgoing
/// DNS is blocked). NextDNS applies an entry to the subdomains too.
const List<String> kEnforcedAllowlist = ['surfshark.com'];

/// Above this many entry actions, the denylist is replaced in one `PUT`.
const int kDenylistReplaceThreshold = 8;

/// Desired denylist: every domain of every block, active if at least one
/// block containing it is active now.
Map<String, bool> desiredDenylist(Iterable<Block> blocks, EvaluationTime time) {
  final desired = <String, bool>{};
  for (final block in blocks) {
    final active = isBlockActive(block, time);
    for (final domain in block.domains) {
      desired[domain] = (desired[domain] ?? false) || active;
    }
  }
  return desired;
}

/// Desired denylist as entries, sorted by domain (for `PUT` and creation).
List<DomainListEntry> desiredEntries(Map<String, bool> desired) => [
  for (final domain in desired.keys.toList()..sort())
    DomainListEntry(domain, active: desired[domain]!),
];

/// Desired allowlist: [enforced], minus any domain that a block names, or
/// whose parent or subdomain a block names (the allowlist takes precedence
/// over the denylist: a block always wins).
List<DomainListEntry> desiredAllowlist(
  Map<String, bool> denylist, [
  List<String> enforced = kEnforcedAllowlist,
]) {
  bool related(String a, String b) =>
      a == b || a.endsWith('.$b') || b.endsWith('.$a');
  return [
    for (final domain in enforced.toSet().toList()..sort())
      if (!denylist.keys.any((blocked) => related(blocked, domain)))
        DomainListEntry(domain),
  ];
}

/// The desired values of [settings], grouped by section (for creation).
Map<String, JsonMap> enforcedSections(List<EnforcedSetting> settings) {
  final sections = <String, JsonMap>{};
  for (final s in settings) {
    (sections[s.section] ??= {})[s.field] = s.value;
  }
  return sections;
}

/// One change to apply to the profile.
@immutable
sealed class ProfileAction {
  const ProfileAction();
}

final class AddDenylistEntry extends ProfileAction {
  const AddDenylistEntry(this.entry);
  final DomainListEntry entry;

  @override
  bool operator ==(Object other) =>
      other is AddDenylistEntry && other.entry == entry;
  @override
  int get hashCode => entry.hashCode;
  @override
  String toString() => 'AddDenylistEntry($entry)';
}

final class SetDenylistEntryActive extends ProfileAction {
  const SetDenylistEntryActive(this.domain, {required this.active});
  final String domain;
  final bool active;

  @override
  bool operator ==(Object other) =>
      other is SetDenylistEntryActive &&
      other.domain == domain &&
      other.active == active;
  @override
  int get hashCode => Object.hash(domain, active);
  @override
  String toString() => 'SetDenylistEntryActive($domain, $active)';
}

final class RemoveDenylistEntry extends ProfileAction {
  const RemoveDenylistEntry(this.domain);
  final String domain;

  @override
  bool operator ==(Object other) =>
      other is RemoveDenylistEntry && other.domain == domain;
  @override
  int get hashCode => domain.hashCode;
  @override
  String toString() => 'RemoveDenylistEntry($domain)';
}

/// Replaces the whole denylist in one write.
final class ReplaceDenylist extends ProfileAction {
  ReplaceDenylist(Iterable<DomainListEntry> entries)
    : entries = List.unmodifiable(entries);
  final List<DomainListEntry> entries;

  @override
  bool operator ==(Object other) {
    if (other is! ReplaceDenylist || other.entries.length != entries.length) {
      return false;
    }
    for (var i = 0; i < entries.length; i++) {
      if (other.entries[i] != entries[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(entries);
  @override
  String toString() => 'ReplaceDenylist(${entries.length} entries)';
}

/// Replaces the allowlist, which takes precedence over the denylist, with
/// the enforced entries only (see [desiredAllowlist]).
final class ReplaceAllowlist extends ProfileAction {
  ReplaceAllowlist(Iterable<DomainListEntry> entries)
    : entries = List.unmodifiable(entries);
  final List<DomainListEntry> entries;

  @override
  bool operator ==(Object other) {
    if (other is! ReplaceAllowlist || other.entries.length != entries.length) {
      return false;
    }
    for (var i = 0; i < entries.length; i++) {
      if (other.entries[i] != entries[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(entries);
  @override
  String toString() => 'ReplaceAllowlist(${entries.join(', ')})';
}

/// Deletes a rewrite (rewrites are not allowed on the dedicated profile).
final class RemoveRewrite extends ProfileAction {
  const RemoveRewrite(this.rewriteId);
  final String rewriteId;

  @override
  bool operator ==(Object other) =>
      other is RemoveRewrite && other.rewriteId == rewriteId;
  @override
  int get hashCode => rewriteId.hashCode;
  @override
  String toString() => 'RemoveRewrite($rewriteId)';
}

/// Patches fields of one section.
final class PatchSection extends ProfileAction {
  PatchSection(this.section, JsonMap fields)
    : fields = Map.unmodifiable(fields);
  final String section;
  final JsonMap fields;

  @override
  bool operator ==(Object other) {
    if (other is! PatchSection ||
        other.section != section ||
        other.fields.length != fields.length) {
      return false;
    }
    return fields.entries.every((e) => other.fields[e.key] == e.value);
  }

  @override
  int get hashCode =>
      Object.hash(section, Object.hashAllUnordered(fields.keys));
  @override
  String toString() => 'PatchSection($section, $fields)';
}

/// Computes the actions bringing [actual] to the desired state. Pure.
///
/// Order: denylist first (what blocks), then allowlist, rewrites, settings.
/// An empty result means the profile is already in sync.
List<ProfileAction> planReconciliation({
  required Map<String, bool> desired,
  required ProfileSnapshot actual,
  List<EnforcedSetting> settings = kEnforcedSettings,
  List<String> allowlist = kEnforcedAllowlist,
  int replaceThreshold = kDenylistReplaceThreshold,
}) => [
  ..._planDenylist(desired, actual.denylist, replaceThreshold),
  ..._planAllowlist(desiredAllowlist(desired, allowlist), actual.allowlist),
  for (final rewrite in actual.rewrites) RemoveRewrite(rewrite.id),
  ..._planSettings(settings, actual.sections),
];

List<ProfileAction> _planDenylist(
  Map<String, bool> desired,
  List<DomainListEntry> actual,
  int replaceThreshold,
) {
  // Ids are compared as sent by the API; a duplicate id (should not happen)
  // is resolved by a full replace.
  final actualById = <String, DomainListEntry>{};
  var duplicates = false;
  for (final entry in actual) {
    duplicates |= actualById.containsKey(entry.id);
    actualById[entry.id] = entry;
  }

  final actions = <ProfileAction>[];
  for (final domain in desired.keys.toList()..sort()) {
    final active = desired[domain]!;
    final current = actualById[domain];
    if (current == null) {
      actions.add(AddDenylistEntry(DomainListEntry(domain, active: active)));
    } else if (current.active != active) {
      actions.add(SetDenylistEntryActive(domain, active: active));
    }
  }
  for (final id in actualById.keys.toList()..sort()) {
    if (!desired.containsKey(id)) actions.add(RemoveDenylistEntry(id));
  }

  if (duplicates || actions.length > replaceThreshold) {
    return [ReplaceDenylist(desiredEntries(desired))];
  }
  return actions;
}

List<ProfileAction> _planAllowlist(
  List<DomainListEntry> desired,
  List<DomainListEntry> actual,
) {
  final same =
      actual.length == desired.length &&
      desired.every((e) => actual.contains(e));
  return same ? const [] : [ReplaceAllowlist(desired)];
}

List<ProfileAction> _planSettings(
  List<EnforcedSetting> settings,
  Map<String, JsonMap> sections,
) {
  final patches = <String, JsonMap>{};
  for (final s in settings) {
    if (sections[s.section]?[s.field] != s.value) {
      (patches[s.section] ??= {})[s.field] = s.value;
    }
  }
  return [
    for (final section in patches.keys.toList()..sort())
      PatchSection(section, patches[section]!),
  ];
}
