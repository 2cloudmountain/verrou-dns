import 'package:verroudns_core/src/nextdns/nextdns_client.dart';
import 'package:verroudns_core/src/nextdns/nextdns_errors.dart';
import 'package:verroudns_core/src/nextdns/nextdns_models.dart';
import 'package:verroudns_core/src/nextdns/reconcile.dart';

/// Result of one reconciliation cycle.
final class SyncOutcome {
  SyncOutcome({
    required this.profileId,
    required this.created,
    required Iterable<ProfileAction> applied,
    required Iterable<ProfileAction> stale,
  }) : applied = List.unmodifiable(applied),
       stale = List.unmodifiable(stale);

  /// Id of the dedicated profile after the cycle. Differs from the input
  /// when the profile was created, recreated or adopted: the daemon must
  /// persist it and update the DoH URL.
  final String profileId;

  /// Whether a profile was created (first setup or recreation after a 404).
  final bool created;

  /// Actions applied successfully.
  final List<ProfileAction> applied;

  /// Actions that hit a concurrent change (entry already present or gone).
  /// The next cycle fixes them.
  final List<ProfileAction> stale;

  bool get inSync => applied.isEmpty && stale.isEmpty && !created;
}

/// Keeps the dedicated NextDNS profile equal to the desired state
/// (PLAN §4.1, §4.2). Errors other than stale entries are thrown as
/// [NextDnsException]; the daemon decides what they mean (access lost...).
final class ProfileSync {
  ProfileSync(
    this._client, {
    required this.profileName,
    this.settings = kEnforcedSettings,
    this.allowlist = kEnforcedAllowlist,
    this.replaceThreshold = kDenylistReplaceThreshold,
  });

  final NextDnsClient _client;

  /// Name of the dedicated profile: `kNextDnsProfileName` in the daemon.
  final String profileName;
  final List<EnforcedSetting> settings;
  final List<String> allowlist;
  final int replaceThreshold;

  /// One cycle: ensures the profile exists, then applies the difference
  /// between [desired] (see `desiredDenylist`) and the real profile.
  ///
  /// [profileId] is the stored id, or `null` before the first setup.
  Future<SyncOutcome> sync({
    required String? profileId,
    required Map<String, bool> desired,
  }) async {
    if (profileId == null) return await _create(desired);
    final ProfileSnapshot snapshot;
    try {
      snapshot = await _client.getProfile(profileId);
    } on NextDnsNotFound {
      // Deleted from the dashboard: recreate it (PLAN §4.1).
      return await _create(desired);
    }
    return await _apply(profileId, snapshot, desired, created: false);
  }

  Future<SyncOutcome> _create(Map<String, bool> desired) async {
    try {
      final id = await _client.createProfile(
        name: profileName,
        denylist: desiredEntries(desired),
        allowlist: desiredAllowlist(desired, allowlist),
        sections: enforcedSections(settings),
      );
      return SyncOutcome(
        profileId: id,
        created: true,
        applied: const [],
        stale: const [],
      );
    } on NextDnsDeclined catch (e) {
      if (!e.codes.contains('duplicate')) rethrow;
    }
    // The name is taken: adopt that profile and reconcile it.
    final profiles = await _client.listProfiles();
    final existing = profiles.where((p) => p.name == profileName && p.canWrite);
    if (existing.isEmpty) {
      throw NextDnsDeclined(
        'Profile name "$profileName" is taken but not writable',
        codes: const ['duplicate'],
      );
    }
    final id = existing.first.id;
    final snapshot = await _client.getProfile(id);
    return await _apply(id, snapshot, desired, created: true);
  }

  Future<SyncOutcome> _apply(
    String profileId,
    ProfileSnapshot snapshot,
    Map<String, bool> desired, {
    required bool created,
  }) async {
    final actions = planReconciliation(
      desired: desired,
      actual: snapshot,
      settings: settings,
      allowlist: allowlist,
      replaceThreshold: replaceThreshold,
    );
    final applied = <ProfileAction>[];
    final stale = <ProfileAction>[];
    for (final action in actions) {
      try {
        await _execute(profileId, action);
        applied.add(action);
      } on NextDnsNotFound {
        // The entry disappeared meanwhile (or the profile did: the next
        // cycle's GET will tell and recreate it).
        if (!_isEntryAction(action)) rethrow;
        stale.add(action);
      } on NextDnsDeclined catch (e) {
        if (action is! AddDenylistEntry || !e.codes.contains('duplicate')) {
          rethrow;
        }
        stale.add(action);
      }
    }
    return SyncOutcome(
      profileId: profileId,
      created: created,
      applied: applied,
      stale: stale,
    );
  }

  static bool _isEntryAction(ProfileAction action) =>
      action is SetDenylistEntryActive ||
      action is RemoveDenylistEntry ||
      action is RemoveRewrite;

  Future<void> _execute(String profileId, ProfileAction action) =>
      switch (action) {
        AddDenylistEntry(:final entry) => _client.addEntry(
          profileId,
          DomainList.denylist,
          entry,
        ),
        SetDenylistEntryActive(:final domain, :final active) =>
          _client.setEntryActive(
            profileId,
            DomainList.denylist,
            domain,
            active: active,
          ),
        RemoveDenylistEntry(:final domain) => _client.removeEntry(
          profileId,
          DomainList.denylist,
          domain,
        ),
        ReplaceDenylist(:final entries) => _client.replaceList(
          profileId,
          DomainList.denylist,
          entries,
        ),
        ReplaceAllowlist(:final entries) => _client.replaceList(
          profileId,
          DomainList.allowlist,
          entries,
        ),
        RemoveRewrite(:final rewriteId) => _client.removeRewrite(
          profileId,
          rewriteId,
        ),
        PatchSection(:final section, :final fields) => _client.patchSection(
          profileId,
          section,
          fields,
        ),
      };
}
