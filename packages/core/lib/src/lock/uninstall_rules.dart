import 'package:verroudns_core/src/build_mode.dart';
import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/lock/lock_phase.dart';
import 'package:verroudns_core/src/model/block.dart';

// When the engine accepts to uninstall itself (PLAN §5.5, decision 009 §6
// and §7). Enforced by the daemon; the CLI and the app only relay.

/// How long after entering the degraded mode (unreadable state) the
/// uninstallation is accepted, measured on the trusted time.
///
/// Phase 2 of decision 009 §7 (decision 015, F4): 24 h, so that damaging or
/// deleting the state files no longer gives a quick way out. Development
/// builds keep a short delay to stay easy to test (PLAN §7).
const Duration kDegradedUninstallDelay = kVerrouDev
    ? Duration(minutes: 2)
    : Duration(hours: 24);

/// Checks a request to uninstall.
///
/// - [blocks]: the current blocks, expired locks already removed (an unknown
///   trusted time keeps every lock: fail-closed). Only locks in force count:
///   a suspended mode A lock could be removed anyway.
/// - [degradedSince]: start of the degraded mode (trusted time), `null` when
///   not degraded **or** when no trusted time was seen since it started;
///   [degraded] tells the two apart.
/// - [force]: `uninstall --force`, development builds only ([devBuild]).
List<RuleViolation> validateUninstall({
  required Iterable<Block> blocks,
  required bool force,
  required bool degraded,
  required DateTime? degradedSince,
  required DateTime? trustedNow,
  Duration degradedDelay = kDegradedUninstallDelay,
  bool devBuild = kVerrouDev,
}) {
  if (force) {
    return [
      if (!devBuild)
        const RuleViolation(
          ErrorCodes.uninstallForceUnavailable,
          '« uninstall --force » n’existe que dans la version de '
          'développement.',
        ),
    ];
  }
  if (degraded) {
    // The state is unreadable: locks are unknown. Only the delay counts.
    if (degradedDelay <= Duration.zero) return const [];
    if (degradedSince == null || trustedNow == null) {
      return const [
        RuleViolation(
          ErrorCodes.uninstallForbiddenDegraded,
          'État illisible : la désinstallation sera possible après le délai '
          'de sécurité, compté sur l’heure fiable (pas encore reçue).',
        ),
      ];
    }
    final allowedAt = degradedSince.add(degradedDelay);
    return [
      if (trustedNow.isBefore(allowedAt))
        RuleViolation(
          ErrorCodes.uninstallForbiddenDegraded,
          'État illisible : la désinstallation sera possible à partir du '
          '${allowedAt.toUtc().toIso8601String()} (UTC).',
        ),
    ];
  }
  final locked = [
    for (final block in blocks)
      if (isLockInForce(block, trustedNow)) block.id,
  ];
  return [
    if (locked.isNotEmpty)
      RuleViolation(
        ErrorCodes.uninstallForbiddenByLock,
        'Désinstallation impossible : '
        '${locked.length == 1 ? 'le bloc' : 'les blocs'} '
        '${locked.join(', ')} ${locked.length == 1 ? 'est' : 'sont'} '
        'verrouillé${locked.length == 1 ? '' : 's'}.',
      ),
  ];
}
