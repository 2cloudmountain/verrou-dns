import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:verroudns_core/src/build_mode.dart';
import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/lock/lock.dart';
import 'package:verroudns_core/src/model/block.dart';
import 'package:verroudns_core/src/model/block_template.dart';
import 'package:verroudns_core/src/model/upcoming.dart';
import 'package:verroudns_core/src/model/vpn.dart';
import 'package:verroudns_core/src/schedule/schedule.dart';

// Requests and responses of the local API (PLAN §6, decision 006). Shared by
// the daemon, the CLI and the Flutter app.

/// Port of the local API on 127.0.0.1 (PLAN §6, §7).
const int kApiPort = kVerrouDev ? 47854 : 47853;

/// Path prefix of every endpoint.
const String kApiPrefix = '/v1';

/// Version of the local API contract, sent in `GET /v1/status`. Within one
/// version, fields and endpoints are only added (optional), never removed
/// (docs/propositions/mise-a-jour-v1.md §7). Bumped only for a breaking
/// change; an app that does not support it stays read-only.
const int kApiVersion = 1;

/// API versions this build of the clients (CLI, app) understands.
const Set<int> kSupportedApiVersions = {1};

/// How the engine filters right now (PLAN §3.6, decision 006).
enum EngineMode {
  /// No NextDNS API key yet: the local DNS filters active blocks itself.
  notConfigured,

  /// NextDNS answers; the local DNS filters the active blocks too.
  normal,

  /// The NextDNS API refuses access (401/403 for 10 min at least): the local
  /// DNS filters active locked blocks and still forwards to NextDNS.
  apiAccessLost,

  /// Fallback mode: fallback DoH, the local DNS filters all active blocks.
  fallback,

  /// The state file and its backups are unreadable (decision 009 §7): the
  /// local DNS forwards to the last known NextDNS profile, whose denylist
  /// stays frozen; no reconciliation, the API is read-only.
  degraded,

  /// Sent by a newer engine and unknown to this client. Never sent by the
  /// engine itself: an older app must still read the status.
  unknown;

  static EngineMode fromJson(String name) =>
      values.firstWhere((m) => m.name == name, orElse: () => unknown);
}

/// `GET /v1/status`, also sent with `state.changed` events.
///
/// Instants derived from the monotonic clock (failure start, fallback end)
/// are approximations on [now], for display.
@immutable
final class EngineStatus {
  const EngineStatus({
    required this.version,
    required this.buildMode,
    required this.mode,
    required this.now,
    required this.trustedTime,
    required this.profileId,
    required this.nextDnsReachable,
    required this.nextDnsFailingSince,
    required this.lastSyncAt,
    required this.lastSyncError,
    required this.fallbackAvailable,
    required this.fallbackActiveUntil,
    required this.fallbackUpstream,
    required this.systemAdapter,
    required this.systemError,
    required this.blockCount,
    required this.activeBlockCount,
    required this.lockedBlockCount,
    this.degradedSince,
    this.uninstalling = false,
    this.build = 0,
    this.apiVersion = kApiVersion,
    this.pendingUpdate,
    this.bypassList,
  });

  factory EngineStatus.fromJson(JsonMap json) => EngineStatus(
    version: readField<String>(json, 'version'),
    buildMode: readField<String>(json, 'buildMode'),
    mode: EngineMode.fromJson(readField<String>(json, 'mode')),
    now: readInstant(json, 'now'),
    trustedTime: readOptionalInstant(json, 'trustedTime'),
    profileId: readField<String?>(json, 'profileId'),
    nextDnsReachable: readField<bool>(json, 'nextDnsReachable'),
    nextDnsFailingSince: readOptionalInstant(json, 'nextDnsFailingSince'),
    lastSyncAt: readOptionalInstant(json, 'lastSyncAt'),
    lastSyncError: readField<String?>(json, 'lastSyncError'),
    fallbackAvailable: readField<bool>(json, 'fallbackAvailable'),
    fallbackActiveUntil: readOptionalInstant(json, 'fallbackActiveUntil'),
    fallbackUpstream: readField<String?>(json, 'fallbackUpstream'),
    systemAdapter: readField<String>(json, 'systemAdapter'),
    systemError: readField<String?>(json, 'systemError'),
    blockCount: readField<int>(json, 'blockCount'),
    activeBlockCount: readField<int>(json, 'activeBlockCount'),
    lockedBlockCount: readField<int>(json, 'lockedBlockCount'),
    degradedSince: readOptionalInstant(json, 'degradedSince'),
    uninstalling: readField<bool?>(json, 'uninstalling') ?? false,
    build: readField<int?>(json, 'build') ?? 0,
    // Engines older than the field all served version 1.
    apiVersion: readField<int?>(json, 'apiVersion') ?? 1,
    pendingUpdate: switch (json['pendingUpdate']) {
      null => null,
      final Object value => PendingUpdateView.fromJson(
        asJsonMap(value, 'pendingUpdate'),
      ),
    },
    bypassList: switch (json['bypassList']) {
      null => null,
      final Object value => BypassListStatus.fromJson(
        asJsonMap(value, 'bypassList'),
      ),
    },
  );

  final String version;

  /// `dev` or `final`.
  final String buildMode;
  final EngineMode mode;

  /// Best-effort current time of the engine (trusted if known).
  final DateTime now;

  /// Trusted time, `null` when none was received since the engine started.
  final DateTime? trustedTime;

  /// Dedicated NextDNS profile, `null` before setup.
  final String? profileId;

  /// Whether the last NextDNS DoH exchange succeeded.
  final bool nextDnsReachable;

  /// Start of the current NextDNS DoH failure, `null` when reachable.
  final DateTime? nextDnsFailingSince;

  final DateTime? lastSyncAt;

  /// Last reconciliation error (French), `null` after a success.
  final String? lastSyncError;

  /// Whether `POST /v1/fallback` may start the fallback challenge.
  final bool fallbackAvailable;

  /// End of the fallback mode, when active.
  final DateTime? fallbackActiveUntil;

  /// Fallback DoH in use, when active.
  final String? fallbackUpstream;

  /// System adapter in use (`DryRun` in M4).
  final String systemAdapter;

  /// Last error of the system adapter (French), `null` when all is applied.
  final String? systemError;

  final int blockCount;
  final int activeBlockCount;
  final int lockedBlockCount;

  /// Start of the degraded mode (trusted time), `null` when not degraded or
  /// before the first trusted time.
  final DateTime? degradedSince;

  /// The engine is uninstalling itself.
  final bool uninstalling;

  /// Build number of the engine (`kVerrouBuild`).
  final int build;

  /// Version of the API contract served ([kApiVersion]).
  final int apiVersion;

  /// Verified update waiting to be applied, `null` when none.
  final PendingUpdateView? pendingUpdate;

  /// The downloaded anti-bypass list, `null` from an engine without one.
  final BypassListStatus? bypassList;

  JsonMap toJson() => {
    'version': version,
    'buildMode': buildMode,
    'mode': mode.name,
    'now': writeInstant(now),
    'trustedTime': _instantOrNull(trustedTime),
    'profileId': profileId,
    'nextDnsReachable': nextDnsReachable,
    'nextDnsFailingSince': _instantOrNull(nextDnsFailingSince),
    'lastSyncAt': _instantOrNull(lastSyncAt),
    'lastSyncError': lastSyncError,
    'fallbackAvailable': fallbackAvailable,
    'fallbackActiveUntil': _instantOrNull(fallbackActiveUntil),
    'fallbackUpstream': fallbackUpstream,
    'systemAdapter': systemAdapter,
    'systemError': systemError,
    'blockCount': blockCount,
    'activeBlockCount': activeBlockCount,
    'lockedBlockCount': lockedBlockCount,
    'degradedSince': _instantOrNull(degradedSince),
    'uninstalling': uninstalling,
    'build': build,
    'apiVersion': apiVersion,
    'pendingUpdate': pendingUpdate?.toJson(),
    'bypassList': bypassList?.toJson(),
  };
}

/// The downloaded anti-bypass list, in `GET /v1/status` (decision 024).
@immutable
final class BypassListStatus {
  const BypassListStatus({
    required this.domainCount,
    required this.updatedAt,
    this.warning,
  });

  factory BypassListStatus.fromJson(JsonMap json) => BypassListStatus(
    domainCount: readField<int>(json, 'domainCount'),
    updatedAt: readOptionalInstant(json, 'updatedAt'),
    warning: readField<String?>(json, 'warning'),
  );

  /// Domains of the list in use, exceptions included; 0 without a list.
  final int domainCount;

  /// When the list in use was downloaded, `null` without a list.
  final DateTime? updatedAt;

  /// Why the list is missing or was not updated (French), `null` if all is
  /// well.
  final String? warning;

  JsonMap toJson() => {
    'domainCount': domainCount,
    'updatedAt': _instantOrNull(updatedAt),
    'warning': warning,
  };
}

/// One choice of « Mon VPN ».
@immutable
final class VpnChoice {
  const VpnChoice({required this.id, required this.name});

  factory VpnChoice.fromJson(JsonMap json) => VpnChoice(
    id: readField<String>(json, 'id'),
    name: readField<String>(json, 'name'),
  );

  /// The choice [id] with its display name.
  factory VpnChoice.of(String id) => VpnChoice(id: id, name: vpnName(id));

  /// An id of [kKnownVpns], or [kNoVpnId].
  final String id;

  /// Name to display (French for « Aucun »).
  final String name;

  JsonMap toJson() => {'id': id, 'name': name};
}

/// A change of VPN waiting for its delay.
@immutable
final class PendingVpnView {
  const PendingVpnView({
    required this.vpn,
    required this.requestedAt,
    required this.readyAt,
  });

  factory PendingVpnView.fromJson(JsonMap json) => PendingVpnView(
    vpn: VpnChoice.fromJson(asJsonMap(json['vpn'], 'vpn')),
    requestedAt: readOptionalInstant(json, 'requestedAt'),
    readyAt: readOptionalInstant(json, 'readyAt'),
  );

  final VpnChoice vpn;

  /// Trusted time the delay counts from, `null` before the first trusted
  /// time (the delay has not started).
  final DateTime? requestedAt;

  /// When it will take effect, at the latest: sooner if the last lock ends
  /// before. `null` while unknown (no trusted time).
  final DateTime? readyAt;

  JsonMap toJson() => {
    'vpn': vpn.toJson(),
    'requestedAt': _instantOrNull(requestedAt),
    'readyAt': _instantOrNull(readyAt),
  };
}

/// `GET /v1/vpn`, and the answer to its `PUT` and `DELETE`: the « Mon VPN »
/// setting.
@immutable
final class VpnView {
  VpnView({
    required this.current,
    required this.pending,
    required Iterable<VpnChoice> choices,
  }) : choices = List.unmodifiable(choices);

  factory VpnView.fromJson(JsonMap json) => VpnView(
    current: VpnChoice.fromJson(asJsonMap(json['current'], 'current')),
    pending: switch (json['pending']) {
      null => null,
      final Object value => PendingVpnView.fromJson(
        asJsonMap(value, 'pending'),
      ),
    },
    choices: [
      for (final (i, raw) in readList<Object?>(json, 'choices').indexed)
        VpnChoice.fromJson(asJsonMap(raw, 'choices[$i]')),
    ],
  );

  /// The VPN allowed now.
  final VpnChoice current;

  /// The change waiting for its delay, `null` when none.
  final PendingVpnView? pending;

  /// Everything that can be chosen, « Aucun » included.
  final List<VpnChoice> choices;

  JsonMap toJson() => {
    'current': current.toJson(),
    'pending': pending?.toJson(),
    'choices': [for (final choice in choices) choice.toJson()],
  };
}

/// `PUT /v1/vpn`: chooses the VPN to allow ([kNoVpnId]: none).
@immutable
final class SetVpnRequest {
  const SetVpnRequest(this.vpnId);

  factory SetVpnRequest.fromJson(JsonMap json) =>
      SetVpnRequest(readField<String>(json, 'vpn'));

  final String vpnId;

  JsonMap toJson() => {'vpn': vpnId};
}

/// A verified update waiting in the engine (decision 018).
@immutable
final class PendingUpdateView {
  const PendingUpdateView({
    required this.version,
    required this.build,
    required this.requestedAt,
    required this.readyAt,
  });

  factory PendingUpdateView.fromJson(JsonMap json) => PendingUpdateView(
    version: readField<String>(json, 'version'),
    build: readField<int>(json, 'build'),
    requestedAt: readOptionalInstant(json, 'requestedAt'),
    readyAt: readOptionalInstant(json, 'readyAt'),
  );

  /// `major.minor.patch` of the waiting release.
  final String version;
  final int build;

  /// Trusted time the delay counts from, `null` before the first trusted
  /// time (the delay has not started).
  final DateTime? requestedAt;

  /// When it will be applied, `null` while unknown (no trusted time).
  final DateTime? readyAt;

  JsonMap toJson() => {
    'version': version,
    'build': build,
    'requestedAt': _instantOrNull(requestedAt),
    'readyAt': _instantOrNull(readyAt),
  };
}

/// A block as returned by the API: the block plus what it means now. The
/// exit password hash is never included (only a marker).
@immutable
final class BlockView {
  BlockView({
    required this.block,
    required this.active,
    required this.nextTransitionAt,
    bool? lockInForce,
    this.lockPhaseChangeAt,
    Iterable<UpcomingTransition> upcoming = const [],
  }) : lockInForce = lockInForce ?? block.isLocked,
       upcoming = List.unmodifiable(upcoming);

  factory BlockView.fromJson(JsonMap json) {
    final block = Block.fromJson(json);
    return BlockView(
      block: block,
      active: readField<bool>(json, 'active'),
      nextTransitionAt: readOptionalInstant(json, 'nextTransitionAt'),
      // Engines older than the field only had locks in force.
      lockInForce: readField<bool?>(json, 'lockInForce') ?? block.isLocked,
      lockPhaseChangeAt: readOptionalInstant(json, 'lockPhaseChangeAt'),
      upcoming: [
        if (json['upcoming'] != null)
          for (final (i, raw) in readList<Object?>(json, 'upcoming').indexed)
            UpcomingTransition.fromJson(asJsonMap(raw, 'upcoming[$i]')),
      ],
    );
  }

  final Block block;

  /// Whether the block is enforced now (see `isBlockActive`).
  final bool active;

  /// Next schedule change, if foreseeable.
  final DateTime? nextTransitionAt;

  /// Whether the block's lock is in force now (see `isLockInForce`); `false`
  /// without a lock. A suspended mode A lock allows any change. Not given:
  /// any lock counts as in force (fail-closed).
  final bool lockInForce;

  /// Next change of [lockInForce] (mode A), if foreseeable.
  final DateTime? lockPhaseChangeAt;

  /// Next transitions, for the notifications (see `upcomingTransitions`).
  final List<UpcomingTransition> upcoming;

  JsonMap toJson() => {
    ...block.toJson(redactSecrets: true),
    'active': active,
    'nextTransitionAt': _instantOrNull(nextTransitionAt),
    'lockInForce': lockInForce,
    'lockPhaseChangeAt': _instantOrNull(lockPhaseChangeAt),
    'upcoming': [for (final u in upcoming) u.toJson()],
  };
}

/// `GET /v1/blocks`.
List<BlockView> blockListFromJson(JsonMap json) => [
  for (final (i, raw) in readList<Object?>(json, 'blocks').indexed)
    BlockView.fromJson(asJsonMap(raw, 'blocks[$i]')),
];

JsonMap blockListToJson(Iterable<BlockView> blocks) => {
  'blocks': [for (final b in blocks) b.toJson()],
};

/// `GET /v1/templates`.
List<BlockTemplate> templateListFromJson(JsonMap json) => [
  for (final (i, raw) in readList<Object?>(json, 'templates').indexed)
    BlockTemplate.fromJson(asJsonMap(raw, 'templates[$i]')),
];

JsonMap templateListToJson(Iterable<BlockTemplate> templates) => {
  'templates': [for (final t in templates) t.toJson()],
};

/// `POST /v1/blocks`. With [templateId], the template's domains are added to
/// [domains] and its name is used when [name] is `null`. Without [id], the
/// engine derives one from the name.
@immutable
final class CreateBlockRequest {
  CreateBlockRequest({
    this.id,
    this.name,
    this.templateId,
    Iterable<String> domains = const [],
    this.schedule = const AlwaysSchedule(),
    this.enabled = true,
    this.enableAt,
  }) : domains = List.unmodifiable(domains);

  factory CreateBlockRequest.fromJson(JsonMap json) {
    final schedule = json['schedule'];
    return CreateBlockRequest(
      id: readField<String?>(json, 'id'),
      name: readField<String?>(json, 'name'),
      templateId: readField<String?>(json, 'templateId'),
      domains: json['domains'] == null
          ? const []
          : readList<String>(json, 'domains'),
      schedule: schedule == null
          ? const AlwaysSchedule()
          : Schedule.fromJson(asJsonMap(schedule, 'schedule')),
      enabled: readField<bool?>(json, 'enabled') ?? true,
      enableAt: readOptionalInstant(json, 'enableAt'),
    );
  }

  final String? id;
  final String? name;
  final String? templateId;
  final List<String> domains;
  final Schedule schedule;
  final bool enabled;

  /// Scheduled start of a block created disabled.
  final DateTime? enableAt;

  JsonMap toJson() => {
    'id': id,
    'name': name,
    'templateId': templateId,
    'domains': domains,
    'schedule': schedule.toJson(),
    'enabled': enabled,
    'enableAt': ?_instantOrNull(enableAt),
  };
}

/// `PATCH /v1/blocks/{id}`. Every field is optional; [domains] replaces the
/// list, then [addDomains] and [removeDomains] apply. The lock rules decide.
@immutable
final class UpdateBlockRequest {
  UpdateBlockRequest({
    this.name,
    Iterable<String>? domains,
    Iterable<String> addDomains = const [],
    Iterable<String> removeDomains = const [],
    this.schedule,
    this.enabled,
    this.enableAt,
    this.clearEnableAt = false,
  }) : domains = domains == null ? null : List.unmodifiable(domains),
       addDomains = List.unmodifiable(addDomains),
       removeDomains = List.unmodifiable(removeDomains);

  factory UpdateBlockRequest.fromJson(JsonMap json) {
    final schedule = json['schedule'];
    List<String> optionalList(String key) =>
        json[key] == null ? const [] : readList<String>(json, key);
    return UpdateBlockRequest(
      name: readField<String?>(json, 'name'),
      domains: json['domains'] == null
          ? null
          : readList<String>(json, 'domains'),
      addDomains: optionalList('addDomains'),
      removeDomains: optionalList('removeDomains'),
      schedule: schedule == null
          ? null
          : Schedule.fromJson(asJsonMap(schedule, 'schedule')),
      enabled: readField<bool?>(json, 'enabled'),
      enableAt: readOptionalInstant(json, 'enableAt'),
      clearEnableAt: readField<bool?>(json, 'clearEnableAt') ?? false,
    );
  }

  final String? name;
  final List<String>? domains;
  final List<String> addDomains;
  final List<String> removeDomains;
  final Schedule? schedule;
  final bool? enabled;

  /// Schedules the start of a disabled block.
  final DateTime? enableAt;

  /// Cancels the scheduled start.
  final bool clearEnableAt;

  bool get isEmpty =>
      name == null &&
      domains == null &&
      addDomains.isEmpty &&
      removeDomains.isEmpty &&
      schedule == null &&
      enabled == null &&
      enableAt == null &&
      !clearEnableAt;

  JsonMap toJson() => {
    'name': ?name,
    'domains': ?domains,
    if (addDomains.isNotEmpty) 'addDomains': addDomains,
    if (removeDomains.isNotEmpty) 'removeDomains': removeDomains,
    'schedule': ?schedule?.toJson(),
    'enabled': ?enabled,
    'enableAt': ?_instantOrNull(enableAt),
    if (clearEnableAt) 'clearEnableAt': true,
  };
}

/// `POST /v1/blocks/{id}/lock`.
///
/// - Mode B ([LockMode.until]): exactly one of [until] and [duration]
///   (counted from the start).
/// - Mode A ([LockMode.duringSlots]): neither (no end), and a [freezeBefore].
/// - [startsAt]: the lock starts by itself then (pending lock), else now.
/// - [password]: typed by a third party; the engine keeps only a salted hash
///   and never sends it back. Never printed.
@immutable
final class LockRequest {
  LockRequest({
    required this.exitPolicy,
    this.until,
    this.duration,
    this.mode = LockMode.until,
    this.freezeBefore = Duration.zero,
    this.startsAt,
    this.password,
  }) {
    if (mode == LockMode.until && (until == null) == (duration == null)) {
      throw const FormatException(
        'Lock request: give exactly one of "until" and "durationSeconds"',
      );
    }
    if (mode == LockMode.duringSlots && (until != null || duration != null)) {
      throw const FormatException(
        'Lock request: a lock during the time ranges has no end',
      );
    }
    if (exitPolicy.password != null) {
      throw const FormatException(
        'Lock request: the password goes in "password", never as a hash',
      );
    }
  }

  factory LockRequest.fromJson(JsonMap json) {
    return LockRequest(
      until: readOptionalInstant(json, 'until'),
      duration: readOptionalSeconds(json, 'durationSeconds'),
      mode: LockMode.fromJson(readField<String?>(json, 'mode') ?? 'until'),
      freezeBefore:
          readOptionalSeconds(json, 'freezeBeforeSeconds') ?? Duration.zero,
      startsAt: readOptionalInstant(json, 'startsAt'),
      password: readField<String?>(json, 'password'),
      exitPolicy: ExitPolicy.fromJson(
        asJsonMap(json['exitPolicy'], 'exitPolicy'),
      ),
    );
  }

  final DateTime? until;
  final Duration? duration;
  final LockMode mode;
  final Duration freezeBefore;
  final DateTime? startsAt;
  final String? password;
  final ExitPolicy exitPolicy;

  JsonMap toJson() => {
    'until': _instantOrNull(until),
    'durationSeconds': duration?.inSeconds,
    'mode': mode.jsonName,
    'freezeBeforeSeconds': freezeBefore.inSeconds,
    'startsAt': _instantOrNull(startsAt),
    'password': ?password,
    'exitPolicy': exitPolicy.toJson(),
  };

  @override
  String toString() =>
      'LockRequest(${mode.jsonName}, until: $until, duration: $duration, '
      'freeze: $freezeBefore, startsAt: $startsAt, $exitPolicy, '
      'password: ${password == null ? 'none' : '<hidden>'})';
}

/// `PATCH /v1/blocks/{id}/lock`: exactly one of [until], [extendBy] (added
/// to the current end, mode B) and [freezeBefore] (mode A).
@immutable
final class ExtendLockRequest {
  ExtendLockRequest({this.until, this.extendBy, this.freezeBefore}) {
    final given = [until, extendBy, freezeBefore].nonNulls.length;
    if (given != 1) {
      throw const FormatException(
        'Lock update: give exactly one of "until", "extendBySeconds" and '
        '"freezeBeforeSeconds"',
      );
    }
  }

  factory ExtendLockRequest.fromJson(JsonMap json) {
    return ExtendLockRequest(
      until: readOptionalInstant(json, 'until'),
      extendBy: readOptionalSeconds(json, 'extendBySeconds'),
      freezeBefore: readOptionalSeconds(json, 'freezeBeforeSeconds'),
    );
  }

  final DateTime? until;
  final Duration? extendBy;
  final Duration? freezeBefore;

  JsonMap toJson() => {
    'until': _instantOrNull(until),
    'extendBySeconds': extendBy?.inSeconds,
    'freezeBeforeSeconds': ?freezeBefore?.inSeconds,
  };
}

/// Body of `POST /v1/blocks/{id}/exit`: the third party's password, when
/// the exit policy has one. Never printed.
@immutable
final class ExitRequest {
  const ExitRequest({this.password});

  factory ExitRequest.fromJson(JsonMap json) =>
      ExitRequest(password: readField<String?>(json, 'password'));

  final String? password;

  JsonMap toJson() => {'password': ?password};

  @override
  String toString() =>
      'ExitRequest(password: ${password == null ? 'none' : '<hidden>'})';
}

/// `POST /v1/setup`. The key is never printed.
@immutable
final class SetupRequest {
  const SetupRequest(this.apiKey);

  factory SetupRequest.fromJson(JsonMap json) =>
      SetupRequest(readField<String>(json, 'apiKey'));

  final String apiKey;

  JsonMap toJson() => {'apiKey': apiKey};

  @override
  String toString() => 'SetupRequest(<hidden>)';
}

/// `POST /v1/uninstall` (decision 009 §6). [force] exists in development
/// builds only.
@immutable
final class UninstallRequest {
  const UninstallRequest({this.force = false});

  factory UninstallRequest.fromJson(JsonMap json) =>
      UninstallRequest(force: readField<bool?>(json, 'force') ?? false);

  final bool force;

  JsonMap toJson() => {'force': force};
}

/// `POST /v1/update` (decision 018): absolute path of a folder holding
/// `release.json`, `release.json.sig` and the files the manifest lists.
/// The engine copies it, then checks everything. Needs `admin.token`.
@immutable
final class UpdateRequest {
  const UpdateRequest({required this.source});

  factory UpdateRequest.fromJson(JsonMap json) =>
      UpdateRequest(source: readField<String>(json, 'source'));

  final String source;

  JsonMap toJson() => {'source': source};
}

/// A text challenge to type: its session and its image. The text itself
/// never leaves the daemon (PLAN §3.4.1).
@immutable
final class ChallengeImage {
  ChallengeImage({
    required this.sessionId,
    required this.length,
    required this.generation,
    required Uint8List png,
  }) : png = Uint8List.fromList(png);

  factory ChallengeImage.fromJson(JsonMap json) => ChallengeImage(
    sessionId: readField<String>(json, 'sessionId'),
    length: readField<int>(json, 'length'),
    generation: readField<int>(json, 'generation'),
    png: base64Decode(readField<String>(json, 'imagePng')),
  );

  final String sessionId;
  final int length;

  /// Incremented each time a new text is generated.
  final int generation;
  final Uint8List png;

  JsonMap toJson() => {
    'sessionId': sessionId,
    'length': length,
    'generation': generation,
    'imagePng': base64Encode(png),
  };
}

/// Answer of `POST /v1/blocks/{id}/exit` and `POST /v1/fallback`.
@immutable
sealed class ExitStarted {
  const ExitStarted();

  factory ExitStarted.fromJson(JsonMap json) {
    final kind = readField<String>(json, 'kind');
    return switch (kind) {
      'challenge' => ExitChallengeStarted(
        ChallengeImage.fromJson(asJsonMap(json['challenge'], 'challenge')),
      ),
      'countdown' => ExitCountdownStarted(readInstant(json, 'endsAt')),
      'lifted' => const ExitLockLifted(),
      _ => throw FormatException('Unknown exit kind "$kind"'),
    };
  }

  JsonMap toJson();
}

/// A text challenge must be typed (over the WebSocket).
final class ExitChallengeStarted extends ExitStarted {
  const ExitChallengeStarted(this.challenge);

  final ChallengeImage challenge;

  @override
  JsonMap toJson() => {'kind': 'challenge', 'challenge': challenge.toJson()};
}

/// No text step: the exit countdown runs until [endsAt] (trusted time).
final class ExitCountdownStarted extends ExitStarted {
  ExitCountdownStarted(DateTime endsAt) : endsAt = endsAt.toUtc();

  final DateTime endsAt;

  @override
  JsonMap toJson() => {'kind': 'countdown', 'endsAt': writeInstant(endsAt)};
}

/// The password was the only step: the lock is lifted.
final class ExitLockLifted extends ExitStarted {
  const ExitLockLifted();

  @override
  JsonMap toJson() => {'kind': 'lifted'};
}

Object? _instantOrNull(DateTime? instant) =>
    instant == null ? null : writeInstant(instant);
