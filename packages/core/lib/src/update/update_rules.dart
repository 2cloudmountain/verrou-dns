import 'package:verroudns_core/src/build_mode.dart';
import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/update/release_manifest.dart';

// When the engine accepts a new version of itself (locked update, option B,
// docs/propositions/mise-a-jour-v1.md §4.2 and §4.5, decision 018).
// Enforced by the daemon; the CLI and the app only relay.

/// Public keys (Ed25519, 32 bytes) whose signature a **final** engine
/// trusts: the owner's key, created on 2026-12-16 with
/// `dart run daemon/tool/release.dart key-create`. Its private part stays
/// in `~/.verroudns-release-key.json` on the maintainer's machines, encrypted
/// with the owner's password, never in the repository. To change keys, a
/// release signed by the old key brings the new one.
const List<List<int>> kFinalReleasePublicKeys = [
  [
    190, 22, 33, 161, 113, 193, 103, 168, 243, 25, 154, 179, 50, 221, 135, //
    19, 73, 99, 221, 24, 93, 252, 199, 99, 218, 50, 131, 224, 208, 83, 244,
    179,
  ],
];

/// Public key of the development releases. Its private key is in the
/// repository (`tool/keys/dev-release-key.txt`) on purpose: a development
/// engine already has the kill switch and `uninstall --force`, so this key
/// opens nothing more. A final engine never trusts it.
const List<List<int>> kDevReleasePublicKeys = [
  [
    213, 24, 58, 176, 101, 92, 119, 29, 60, 52, 212, 230, 148, 183, 77, 82, //
    112, 75, 158, 169, 188, 13, 89, 108, 23, 65, 87, 198, 168, 179, 89, 204,
  ],
];

/// The keys trusted by this build.
const List<List<int>> kReleasePublicKeys = kVerrouDev
    ? kDevReleasePublicKeys
    : kFinalReleasePublicKeys;

/// How long a verified update waits before it is applied while a block is
/// locked, measured on the trusted time (owner's answer, 2026-12-16: 24 h
/// fixed). Development builds keep a short delay (PLAN §7).
const Duration kLockedUpdateDelay = kVerrouDev
    ? Duration(seconds: 30)
    : Duration(hours: 24);

/// How long the new version has to prove it works (its API answers and it
/// confirms) before the guardian puts the previous one back.
const Duration kUpdateValidationWindow = Duration(minutes: 2);

/// Checks a verified manifest against the running engine. The signature
/// and the files' hashes are checked by the daemon (I/O) before.
///
/// - [current]: version of the running engine;
/// - [highestInstalled]: highest version ever installed, `null` when
///   unknown (then [current] alone counts);
/// - [platform]: platform of the running engine (`windows-x64`…);
/// - [stateSchemaVersion]: schema of the state file in use.
List<RuleViolation> validateUpdate({
  required ReleaseManifest manifest,
  required ReleaseVersion current,
  required ReleaseVersion? highestInstalled,
  required String platform,
  required int stateSchemaVersion,
  required bool degraded,
  required bool uninstalling,
  required bool updateInProgress,
  bool devBuild = kVerrouDev,
}) {
  if (uninstalling) {
    return const [
      RuleViolation(
        ErrorCodes.updateUnavailable,
        'Mise à jour impossible : la désinstallation est en cours.',
      ),
    ];
  }
  if (degraded) {
    return const [
      RuleViolation(
        ErrorCodes.updateUnavailable,
        'Mise à jour impossible : l’état est illisible (mode dégradé).',
      ),
    ];
  }
  if (updateInProgress) {
    return const [
      RuleViolation(
        ErrorCodes.updateInProgress,
        'Une mise à jour est déjà en train de s’installer.',
      ),
    ];
  }
  final wantedMode = devBuild ? 'dev' : 'final';
  final floor = highestInstalled != null && highestInstalled > current
      ? highestInstalled
      : current;
  return [
    if (manifest.buildMode != wantedMode)
      RuleViolation(
        ErrorCodes.updateWrongBuildMode,
        'Cette version est un build « ${manifest.buildMode} » : le moteur '
        'installé n’accepte que des builds « $wantedMode ».',
      ),
    if (manifest.platform != platform)
      RuleViolation(
        ErrorCodes.updateWrongPlatform,
        'Cette version est pour « ${manifest.platform} », pas pour '
        '« $platform ».',
      ),
    if (!(manifest.version > floor))
      RuleViolation(
        ErrorCodes.updateNotNewer,
        'La version ${manifest.version} n’est pas plus récente que la '
        '$floor (déjà installée) : rien à faire, et revenir en arrière est '
        'interdit.',
      ),
    if (!manifest.stateSchemaReads.contains(stateSchemaVersion))
      RuleViolation(
        ErrorCodes.updateSchemaUnsupported,
        'La version ${manifest.version} ne sait pas lire l’état actuel '
        '(schéma $stateSchemaVersion).',
      ),
  ];
}

/// When a verified update may be applied.
///
/// - no locked block: now;
/// - a locked block and a trusted time: [requestedAt] + [delay], where
///   [requestedAt] is the trusted time of the request (or the first
///   trusted time seen after it);
/// - a locked block and no trusted time yet: `null`, the delay has not
///   started (fail-closed).
DateTime? updateReadyAt({
  required bool anyLocked,
  required DateTime? requestedAt,
  required DateTime now,
  Duration delay = kLockedUpdateDelay,
}) {
  if (!anyLocked) return now;
  if (requestedAt == null) return null;
  return requestedAt.add(delay);
}
