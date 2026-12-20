import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/lock/lock.dart';
import 'package:verroudns_core/src/lock/lock_phase.dart';
import 'package:verroudns_core/src/model/block.dart';
import 'package:verroudns_core/src/schedule/schedule.dart';

// Hardening rules (PLAN §3.3, docs/propositions/options-de-verrou.md §3).
// Enforced by the daemon; the UI may only mirror them. Every function
// returns all violations (empty = allowed).
//
// Precondition for all of them: expired locks have already been removed with
// `settleLock`. Whether a lock is in force comes from `isLockInForce`, on the
// trusted time (fail-closed when unknown).

/// Checks an update of a block's content (name, domains, schedule, enabled,
/// scheduled start).
///
/// The lock itself is not compared: it is only changed through the lock
/// functions below. Callers build [updated] from [old] with `copyWith`,
/// which keeps the lock and the pending lock.
///
/// While a lock is in force, only these changes are allowed: add domains,
/// widen the schedule (superset, day by day), rename. A suspended mode A
/// lock allows anything (disabling the block then removes its lock: see
/// [settleUpdatedLock]). Whatever the phase, a mode A lock (or pending
/// lock) must keep some suspended time (question 2 of the proposal).
///
/// [trustedNow] `null` means the trusted time is unknown: every lock is then
/// in force (fail-closed).
List<RuleViolation> validateBlockUpdate(
  Block old,
  Block updated, {
  DateTime? trustedNow,
}) {
  // A disabled block loses its lock (see [settleUpdatedLock]); a pending
  // lock stays and will enable the block when it starts.
  final keepsSuspendedTime = [
    if (updated.lock case final lock?
        when lock.isDuringSlots && updated.enabled)
      ..._validateDuringSlotsSchedule(
        updated.schedule,
        lock.freezeBefore,
        requireSlot: false,
      ),
    if (updated.pendingLock?.lock case final lock? when lock.isDuringSlots)
      ..._validateDuringSlotsSchedule(
        updated.schedule,
        lock.freezeBefore,
        requireSlot: false,
      ),
  ];
  if (!isLockInForce(old, trustedNow)) return keepsSuspendedTime;
  final removed = old.domains.difference(updated.domains);
  return [
    if (removed.isNotEmpty)
      RuleViolation(
        ErrorCodes.lockForbidsRemoval,
        'Bloc verrouillé : impossible de retirer '
        '${removed.length == 1 ? 'le domaine' : 'les domaines'} '
        '${removed.join(', ')}.',
      ),
    if (!updated.schedule.isSupersetOf(old.schedule))
      const RuleViolation(
        ErrorCodes.lockForbidsScheduleReduction,
        'Bloc verrouillé : le planning peut seulement être élargi, '
        'pas réduit.',
      ),
    if (old.enabled && !updated.enabled)
      const RuleViolation(
        ErrorCodes.lockForbidsDisable,
        'Bloc verrouillé : impossible de le désactiver.',
      ),
    ...keepsSuspendedTime,
  ];
}

/// The block to store after an allowed update: a locked block is always
/// enabled, so disabling a block whose mode A lock is suspended removes the
/// lock (decision 020).
Block settleUpdatedLock(Block updated) =>
    !updated.enabled && updated.lock != null ? updated.withLock(null) : updated;

/// Checks the deletion of [block]: refused while its lock is in force.
List<RuleViolation> validateBlockDeletion(
  Block block, {
  DateTime? trustedNow,
}) => [
  if (isLockInForce(block, trustedNow))
    const RuleViolation(
      ErrorCodes.lockForbidsDeletion,
      'Bloc verrouillé : impossible de le supprimer pendant que le verrou '
      'est en vigueur.',
    ),
];

/// Checks a scheduled start of [block] at [enableAt] (best-effort time
/// [now]). Only a disabled block can be enabled later.
List<RuleViolation> validateEnableAt(
  Block block,
  DateTime enableAt, {
  required DateTime now,
}) => [
  if (block.enabled)
    const RuleViolation(
      ErrorCodes.blockStartRequiresDisabled,
      'Ce bloc est déjà activé : un démarrage programmé ne sert que pour un '
      'bloc désactivé.',
    ),
  if (!enableAt.isAfter(now))
    const RuleViolation(
      ErrorCodes.blockStartInPast,
      'Le démarrage programmé doit être dans le futur.',
    ),
];

/// Checks a new [lock] on [block] at [now] (best-effort current time).
///
/// Only enabled blocks can be locked right away, so a locked block is
/// always enabled. [passwordLength] is the length of the third party's
/// password, when the policy has one (the password itself stays in the
/// engine).
List<RuleViolation> validateNewLock(
  Block block,
  Lock lock, {
  required DateTime now,
  required LockLimits limits,
  int? passwordLength,
}) => [
  ..._validateNoLockYet(block),
  if (!block.enabled)
    const RuleViolation(
      ErrorCodes.lockRequiresEnabledBlock,
      'Activez le bloc avant de le verrouiller.',
    ),
  ...validateLockTerms(
    mode: lock.mode,
    until: lock.until,
    freezeBefore: lock.freezeBefore,
    schedule: block.schedule,
    exitPolicy: lock.exitPolicy,
    passwordLength: passwordLength,
    start: now,
    now: now,
    limits: limits,
  ),
  if (lock.exitState is! ExitIdle || lock.passwordFailures != 0)
    const RuleViolation(
      ErrorCodes.lockForbidsExitStateChange,
      'Un nouveau verrou ne peut pas avoir de sortie en cours.',
    ),
];

/// Checks the start of a scheduled lock at [startsAt] (best-effort time
/// [now]): in the future, and within the lock limit in development builds.
List<RuleViolation> validateLockStart(
  DateTime startsAt, {
  required DateTime now,
  required LockLimits limits,
}) {
  final max = limits.maxLockDuration;
  return [
    if (!startsAt.isAfter(now))
      const RuleViolation(
        ErrorCodes.lockStartInPast,
        'Le début du verrou programmé doit être dans le futur.',
      ),
    if (max != null && startsAt.difference(now) > max)
      RuleViolation(
        ErrorCodes.lockStartTooFar,
        'Build de développement : un verrou programmé commence dans '
        '${formatLockDuration(max)} au plus.',
      ),
  ];
}

/// Checks a lock that starts by itself at `pending.startsAt` on [block]
/// (best-effort time [now]). The block may be disabled: the start enables it.
List<RuleViolation> validatePendingLock(
  Block block,
  PendingLock pending, {
  required DateTime now,
  required LockLimits limits,
  int? passwordLength,
}) {
  final lock = pending.lock;
  return [
    ..._validateNoLockYet(block),
    ...validateLockStart(pending.startsAt, now: now, limits: limits),
    ...validateLockTerms(
      mode: lock.mode,
      until: lock.until,
      freezeBefore: lock.freezeBefore,
      schedule: block.schedule,
      exitPolicy: lock.exitPolicy,
      passwordLength: passwordLength,
      start: pending.startsAt,
      now: now,
      limits: limits,
    ),
    if (lock.exitState is! ExitIdle || lock.passwordFailures != 0)
      const RuleViolation(
        ErrorCodes.lockForbidsExitStateChange,
        'Un nouveau verrou ne peut pas avoir de sortie en cours.',
      ),
  ];
}

/// Checks the terms of a new lock starting at [start]: its mode, its end
/// [until] (mode B; in mode A only the implicit end of development builds),
/// its freeze and its [exitPolicy]. Part of [validateNewLock] and
/// [validatePendingLock]; the app's lock dialog checks them too, before
/// asking the engine.
List<RuleViolation> validateLockTerms({
  required DateTime? until,
  required ExitPolicy exitPolicy,
  required DateTime now,
  required LockLimits limits,
  LockMode mode = LockMode.until,
  Duration freezeBefore = Duration.zero,
  Schedule? schedule,
  int? passwordLength,
  DateTime? start,
}) {
  final from = start ?? now;
  return [
    if (mode == LockMode.until && until == null)
      const RuleViolation(
        ErrorCodes.lockUntilInPast,
        'Choisissez la fin du verrou.',
      ),
    if (until != null)
      ..._validateUntil(until, start: from, limits: limits, now: now),
    if (mode == LockMode.duringSlots) ...[
      if (!limits.freezeChoices.contains(freezeBefore))
        const RuleViolation(
          ErrorCodes.invalidFreeze,
          'Gel avant le créneau invalide : aucun, 30 min, 1 h ou la veille.',
        ),
      if (schedule != null)
        ..._validateDuringSlotsSchedule(
          schedule,
          freezeBefore,
          requireSlot: true,
        ),
    ] else if (freezeBefore != Duration.zero)
      const RuleViolation(
        ErrorCodes.lockFreezeOnlyDuringSlots,
        'Le gel avant le créneau n’existe que pour un verrou « pendant les '
        'créneaux ».',
      ),
    if (exitPolicy.randomTextLength case final length?
        when length < limits.minRandomTextLength)
      RuleViolation(
        ErrorCodes.exitTextTooShort,
        'Le texte de sortie doit faire au moins '
        '${limits.minRandomTextLength} caractères.',
      ),
    if (exitPolicy.randomTextLength case final length?
        when length > limits.maxRandomTextLength)
      RuleViolation(
        ErrorCodes.exitTextTooLong,
        'Le texte de sortie fait au plus '
        '${limits.maxRandomTextLength} caractères.',
      ),
    if (exitPolicy.countdown case final countdown?
        when countdown < limits.minCountdown)
      RuleViolation(
        ErrorCodes.exitCountdownTooShort,
        'Le compte à rebours de sortie doit durer au moins '
        '${formatLockDuration(limits.minCountdown)}.',
      ),
    ...validatePasswordLength(passwordLength, limits),
  ];
}

/// Checks the length of a third party's password (`null`: no password).
List<RuleViolation> validatePasswordLength(int? length, LockLimits limits) => [
  if (length != null && length < limits.minPasswordLength)
    RuleViolation(
      ErrorCodes.exitPasswordTooShort,
      'Le mot de passe doit faire au moins ${limits.minPasswordLength} '
      'caractères.',
    ),
  if (length != null && length > limits.maxPasswordLength)
    RuleViolation(
      ErrorCodes.exitPasswordTooLong,
      'Le mot de passe fait au plus ${limits.maxPasswordLength} caractères.',
    ),
];

/// Checks an update of an existing lock: only pushing [Lock.until] back is
/// allowed here (mode B). The mode, the freeze (see [validateFreezeChange]),
/// the exit policy, the exit state and the frozen time zone cannot be
/// changed here.
List<RuleViolation> validateLockUpdate(
  Lock old,
  Lock updated, {
  required DateTime now,
  required LockLimits limits,
}) {
  final oldUntil = old.until;
  final newUntil = updated.until;
  return [
    if (old.isDuringSlots && newUntil != oldUntil)
      const RuleViolation(
        ErrorCodes.lockHasNoEnd,
        'Ce verrou « pendant les créneaux » n’a pas de date de fin : il se '
        'retire quand il est suspendu.',
      )
    else if (oldUntil != null && newUntil != null) ...[
      if (newUntil.isBefore(oldUntil))
        const RuleViolation(
          ErrorCodes.lockForbidsShortening,
          'La fin du verrou peut seulement être repoussée, pas avancée.',
        ),
      if (newUntil != oldUntil)
        ..._validateUntil(newUntil, start: now, limits: limits, now: now)
        // Shortening is already reported; only keep the length limit.
        .where((v) => v.code == ErrorCodes.lockTooLong),
    ],
    if (updated.mode != old.mode)
      const RuleViolation(
        ErrorCodes.lockForbidsModeChange,
        'Le mode du verrou est figé au moment du verrouillage.',
      ),
    if (updated.freezeBefore != old.freezeBefore)
      const RuleViolation(
        ErrorCodes.lockForbidsFreezeReduction,
        'Le gel se modifie à part.',
      ),
    if (updated.exitPolicy != old.exitPolicy)
      const RuleViolation(
        ErrorCodes.lockForbidsExitPolicyChange,
        'La sortie de secours est figée au moment du verrouillage.',
      ),
    if (updated.exitState != old.exitState ||
        updated.passwordFailures != old.passwordFailures ||
        updated.passwordRetryAt != old.passwordRetryAt)
      const RuleViolation(
        ErrorCodes.lockForbidsExitStateChange,
        'La sortie en cours ne se modifie que par la procédure de sortie.',
      ),
    if (updated.timeZone != old.timeZone)
      const RuleViolation(
        ErrorCodes.lockForbidsTimeZoneChange,
        'Le fuseau horaire du verrou est figé au moment du verrouillage.',
      ),
  ];
}

/// Checks a new freeze [freezeBefore] for the mode A lock of [block]:
/// lengthening is a hardening (always allowed), shortening is allowed only
/// while the lock is suspended.
List<RuleViolation> validateFreezeChange(
  Block block,
  Duration freezeBefore, {
  required DateTime? trustedNow,
  required LockLimits limits,
}) {
  final lock = block.lock;
  if (lock == null) return [_notLocked(block)];
  if (!lock.isDuringSlots) {
    return const [
      RuleViolation(
        ErrorCodes.lockFreezeOnlyDuringSlots,
        'Le gel avant le créneau n’existe que pour un verrou « pendant les '
        'créneaux ».',
      ),
    ];
  }
  return [
    if (!limits.freezeChoices.contains(freezeBefore))
      const RuleViolation(
        ErrorCodes.invalidFreeze,
        'Gel avant le créneau invalide : aucun, 30 min, 1 h ou la veille.',
      ),
    if (freezeBefore < lock.freezeBefore && isLockInForce(block, trustedNow))
      const RuleViolation(
        ErrorCodes.lockForbidsFreezeReduction,
        'Verrou en vigueur : le gel peut seulement être allongé. Il se '
        'raccourcit quand le verrou est suspendu.',
      ),
    ..._validateDuringSlotsSchedule(
      block.schedule,
      freezeBefore,
      requireSlot: false,
    ),
  ];
}

/// Checks the removal of [block]'s lock, or the cancellation of its pending
/// lock: allowed for a pending lock (question 3 of the proposal) and for a
/// suspended mode A lock; refused while a lock is in force.
List<RuleViolation> validateLockRemoval(
  Block block, {
  required DateTime? trustedNow,
}) {
  if (block.pendingLock != null && block.lock == null) return const [];
  final lock = block.lock;
  if (lock == null) return [_notLocked(block)];
  if (!isLockInForce(block, trustedNow)) return const [];
  return [
    RuleViolation(
      ErrorCodes.lockInForce,
      lock.isDuringSlots
          ? 'Verrou en vigueur (créneau en cours ou gel) : il se retire '
                'seulement quand il est suspendu, ou par la sortie de '
                'secours.'
          : 'Ce verrou dure jusqu’à sa date de fin : il ne se retire que par '
                'la sortie de secours.',
    ),
  ];
}

List<RuleViolation> _validateNoLockYet(Block block) => [
  if (block.isLocked)
    const RuleViolation(
      ErrorCodes.lockAlreadyExists,
      'Ce bloc est déjà verrouillé : on peut seulement durcir le verrou.',
    ),
  if (block.pendingLock != null)
    const RuleViolation(
      ErrorCodes.lockAlreadyScheduled,
      'Un verrou est déjà programmé sur ce bloc : annulez-le d’abord.',
    ),
];

List<RuleViolation> _validateDuringSlotsSchedule(
  Schedule schedule,
  Duration freezeBefore, {
  required bool requireSlot,
}) {
  final coverage = schedule.coverage;
  if (coverage.isEmpty) {
    return [
      if (requireSlot)
        const RuleViolation(
          ErrorCodes.lockDuringSlotsNoSlot,
          'Ce bloc n’a aucun créneau : un verrou « pendant les créneaux » ne '
          'servirait à rien.',
        ),
    ];
  }
  return [
    if (duringSlotsNeverSuspended(schedule, freezeBefore))
      RuleViolation(
        ErrorCodes.lockDuringSlotsNeverSuspended,
        coverage.isFull
            ? 'Bloc toujours actif : un verrou « pendant les créneaux » ne '
                  'serait jamais suspendu, donc sans fin. Choisissez '
                  '« jusqu’au … ».'
            : 'Avec ce gel, le verrou ne serait jamais suspendu, donc sans '
                  'fin. Raccourcissez le gel ou choisissez « jusqu’au … ».',
      ),
  ];
}

RuleViolation _notLocked(Block block) => RuleViolation(
  ErrorCodes.blockNotLocked,
  'Le bloc « ${block.id} » n’est pas verrouillé.',
);

List<RuleViolation> _validateUntil(
  DateTime until, {
  required DateTime start,
  required DateTime now,
  required LockLimits limits,
}) {
  final max = limits.maxLockDuration;
  return [
    if (!until.isAfter(start))
      RuleViolation(
        ErrorCodes.lockUntilInPast,
        start == now
            ? 'La fin du verrou doit être dans le futur.'
            : 'La fin du verrou doit être après son début.',
      ),
    if (max != null && until.difference(start) > max)
      RuleViolation(
        ErrorCodes.lockTooLong,
        'Build de développement : un verrou dure au plus '
        '${formatLockDuration(max)}.',
      ),
  ];
}

/// Short French duration (`30 s`, `10 min`, `1 h`, `24 h`).
String formatLockDuration(Duration d) {
  if (d.inMinutes == 0 || d.inSeconds % 60 != 0) return '${d.inSeconds} s';
  if (d.inMinutes % 60 == 0) return '${d.inHours} h';
  return '${d.inMinutes} min';
}
