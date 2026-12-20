import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/lock/lock.dart';
import 'package:verroudns_core/src/model/block.dart';

// Lock lifecycle: expiry and early exit (PLAN §3.3, §3.4). Every time used
// here is trusted time: without it, nothing expires (fail-closed).

/// Returns [lock] unchanged, or `null` when it must be removed: its end has
/// passed, or its exit countdown has finished.
///
/// Without trusted time ([trustedNow] is `null`) the lock is always kept,
/// whatever the system clock says.
Lock? settleLock(Lock lock, DateTime? trustedNow) {
  if (trustedNow == null) return lock;
  if (lock.until case final until? when !trustedNow.isBefore(until)) {
    return null;
  }
  if (lock.exitState case CountdownRunning(:final endsAt)
      when !trustedNow.isBefore(endsAt)) {
    return null;
  }
  return lock;
}

/// Applies [settleLock] to the lock of [block], if any.
Block settleBlock(Block block, DateTime? trustedNow) {
  final lock = block.lock;
  if (lock == null) return block;
  final settled = settleLock(lock, trustedNow);
  return identical(settled, lock) ? block : block.withLock(settled);
}

/// Applies the scheduled starts of [block] due at [now] (best-effort time:
/// a start only makes the block stricter, docs/propositions/options-de-
/// verrou.md §3.3):
///
/// - `enableAt` reached: the block is enabled;
/// - pending lock reached: it becomes the lock, and the block is enabled
///   (a locked block is always enabled; decision 020). If the block somehow
///   holds a lock already, that one is kept.
///
/// Returns [block] itself when nothing is due.
Block applyScheduledStarts(Block block, DateTime now) {
  var result = block;
  final enableAt = block.enableAt;
  if (enableAt != null && !now.isBefore(enableAt)) {
    result = result.copyWith(enabled: true, clearEnableAt: true);
  }
  final pending = block.pendingLock;
  if (pending != null && !now.isBefore(pending.startsAt)) {
    result = result
        .copyWith(enabled: true, clearEnableAt: true)
        .withLock(result.lock ?? pending.lock)
        .withPendingLock(null);
  }
  return result;
}

/// First step of an early exit.
sealed class ExitStep {
  const ExitStep();
}

/// A text challenge of [length] characters must be passed first.
final class TextChallengeStep extends ExitStep {
  const TextChallengeStep(this.length);
  final int length;
}

/// No text step: the countdown starts right away ([startCountdown]).
final class CountdownStep extends ExitStep {
  const CountdownStep();
}

/// Neither text nor countdown (a password-only policy, the password being
/// checked first by the engine): the lock is lifted.
final class LiftStep extends ExitStep {
  const LiftStep();
}

/// Starts an early exit: tells which step comes after the password (checked
/// before by the engine, see `exit_password.dart`).
///
/// Throws a [RuleViolationException] if the policy allows no exit or a
/// countdown is already running.
ExitStep beginExit(Lock lock) {
  final policy = lock.exitPolicy;
  if (!policy.allowsExit) {
    throw RuleViolationException.single(
      ErrorCodes.exitNotAvailable,
      'Ce verrou n’a pas de sortie de secours : il faut attendre sa fin.',
    );
  }
  if (lock.exitState is CountdownRunning) {
    throw RuleViolationException.single(
      ErrorCodes.exitCountdownAlreadyRunning,
      'Le compte à rebours de sortie est déjà lancé.',
    );
  }
  final length = policy.randomTextLength;
  if (length != null) return TextChallengeStep(length);
  return policy.countdown != null ? const CountdownStep() : const LiftStep();
}

/// Called once the text challenge is passed. Returns the lock with its
/// countdown running, or `null` when the lock is lifted (no countdown).
Lock? completeTextChallenge(Lock lock, DateTime? trustedNow) {
  if (lock.exitPolicy.randomTextLength == null) {
    throw RuleViolationException.single(
      ErrorCodes.exitNotAvailable,
      'Ce verrou ne prévoit pas de défi texte.',
    );
  }
  if (lock.exitPolicy.countdown == null) return null;
  return _runCountdown(lock, trustedNow);
}

/// Starts the countdown of a policy without text step.
Lock startCountdown(Lock lock, DateTime? trustedNow) {
  if (lock.exitPolicy.randomTextLength != null ||
      lock.exitPolicy.countdown == null) {
    throw RuleViolationException.single(
      ErrorCodes.exitNotAvailable,
      'Le compte à rebours ne peut pas démarrer directement pour ce verrou.',
    );
  }
  if (lock.exitState is CountdownRunning) {
    throw RuleViolationException.single(
      ErrorCodes.exitCountdownAlreadyRunning,
      'Le compte à rebours de sortie est déjà lancé.',
    );
  }
  return _runCountdown(lock, trustedNow);
}

/// Cancels a running countdown. The text challenge (if any) must then be
/// passed again.
Lock cancelCountdown(Lock lock) {
  if (lock.exitState is! CountdownRunning) {
    throw RuleViolationException.single(
      ErrorCodes.exitNoCountdownRunning,
      'Aucun compte à rebours de sortie n’est en cours.',
    );
  }
  return lock.copyWith(exitState: const ExitIdle());
}

Lock _runCountdown(Lock lock, DateTime? trustedNow) {
  if (trustedNow == null) {
    throw RuleViolationException.single(
      ErrorCodes.exitRequiresTrustedTime,
      'Heure fiable indisponible (NextDNS injoignable ?) : le compte à '
      'rebours ne peut pas démarrer pour l’instant.',
    );
  }
  return lock.copyWith(
    exitState: CountdownRunning(trustedNow.add(lock.exitPolicy.countdown!)),
  );
}
