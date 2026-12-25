import 'dart:convert';

import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/model/block.dart';
import 'package:verroudns_core/src/model/vpn.dart';

/// Persisted state of the engine (the daemon's state file).
///
/// Versioned with `schemaVersion`. Fields added later must be optional so
/// older files stay readable; any breaking change bumps [schemaVersion].
final class EngineState {
  EngineState({
    required Iterable<Block> blocks,
    this.lastKnownTrustedTime,
    this.nextDnsProfileId,
    this.vpnId = kDefaultVpnId,
    this.vpnChange,
  }) : blocks = List.unmodifiable(blocks) {
    final ids = <String>{};
    for (final block in this.blocks) {
      if (!ids.add(block.id)) {
        throw RuleViolationException.single(
          ErrorCodes.duplicateBlockId,
          'Deux blocs ont le même identifiant « ${block.id} ».',
        );
      }
    }
  }

  factory EngineState.initial() => EngineState(blocks: const []);

  factory EngineState.fromJson(JsonMap json) {
    checkSchemaVersion(json, supported: schemaVersion);
    return EngineState(
      blocks: [
        for (final (i, raw) in readList<Object?>(json, 'blocks').indexed)
          Block.fromJson(asJsonMap(raw, 'blocks[$i]')),
      ],
      lastKnownTrustedTime: readOptionalInstant(json, 'lastKnownTrustedTime'),
      nextDnsProfileId: _readProfileId(json),
      vpnId: readField<String?>(json, 'vpn') ?? kDefaultVpnId,
      vpnChange: switch (json['vpnChange']) {
        null => null,
        final Object value => VpnChange.fromJson(asJsonMap(value, 'vpnChange')),
      },
    );
  }

  /// Parses a state file. Throws [FormatException] (or
  /// [RuleViolationException] for invalid values) if it cannot be trusted.
  factory EngineState.parse(String source) =>
      EngineState.fromJson(asJsonMap(jsonDecode(source), 'state'));

  /// Version written. 2 (options de verrou, M9): lock mode, freeze,
  /// password attempts, pending lock and scheduled block start. Version 1
  /// files are read as is (their locks are mode B), and written back as 2.
  static const schemaVersion = 2;

  /// Versions this build reads (declared in release manifests: an update
  /// must be able to read the state in place).
  static const readableSchemaVersions = [1, 2];

  /// NextDNS profile ids are short lowercase alphanumeric strings. Anything
  /// else in the state file is a corruption: refused here, so the engine
  /// falls back to a backup or the degraded mode.
  static bool isValidProfileId(String id) => _profileId.hasMatch(id);

  static final _profileId = RegExp(r'^[a-z0-9]{1,32}$');

  static String? _readProfileId(JsonMap json) {
    final id = readField<String?>(json, 'nextDnsProfileId');
    if (id != null && !isValidProfileId(id)) {
      throw FormatException('Field "nextDnsProfileId": invalid id "$id"');
    }
    return id;
  }

  final List<Block> blocks;

  /// Last trusted time seen (see `TrustedClock.lastKnownTrustedTime`).
  final DateTime? lastKnownTrustedTime;

  /// Id of the profile used by the versions with NextDNS. Not used any more:
  /// only kept until the update that removed NextDNS is confirmed, so that
  /// the previous version can take over (decision 024, D9).
  final String? nextDnsProfileId;

  /// The VPN allowed (« Mon VPN »): an id of [kKnownVpns] or [kNoVpnId]. An
  /// unknown id allows none (see [vpnById]).
  final String vpnId;

  /// Change of VPN waiting for its delay, `null` when none.
  final VpnChange? vpnChange;

  Block? blockById(String id) {
    for (final block in blocks) {
      if (block.id == id) return block;
    }
    return null;
  }

  EngineState copyWith({
    Iterable<Block>? blocks,
    DateTime? lastKnownTrustedTime,
    String? vpnId,
    VpnChange? vpnChange,
    bool clearVpnChange = false,
    bool clearNextDnsProfile = false,
  }) => EngineState(
    blocks: blocks ?? this.blocks,
    lastKnownTrustedTime: lastKnownTrustedTime ?? this.lastKnownTrustedTime,
    nextDnsProfileId: clearNextDnsProfile ? null : nextDnsProfileId,
    vpnId: vpnId ?? this.vpnId,
    vpnChange: clearVpnChange ? null : vpnChange ?? this.vpnChange,
  );

  JsonMap toJson() => {
    'schemaVersion': schemaVersion,
    'blocks': [for (final block in blocks) block.toJson()],
    'lastKnownTrustedTime': lastKnownTrustedTime == null
        ? null
        : writeInstant(lastKnownTrustedTime!),
    'nextDnsProfileId': nextDnsProfileId,
    'vpn': vpnId,
    'vpnChange': vpnChange?.toJson(),
  };

  /// Pretty-printed JSON, stable across runs (domains are sorted).
  String encode() => const JsonEncoder.withIndent('  ').convert(toJson());
}
