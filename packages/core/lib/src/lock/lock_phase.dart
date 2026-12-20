import 'package:verroudns_core/src/lock/lock.dart';
import 'package:verroudns_core/src/model/block.dart';
import 'package:verroudns_core/src/schedule/schedule.dart';
import 'package:verroudns_core/src/schedule/week_coverage.dart';
import 'package:verroudns_core/src/time/time_zone.dart';

// When a lock is in force (docs/propositions/options-de-verrou.md §3.2).
// Mode B: always, until its end. Mode A: while the block is active, and
// `freezeBefore` before each of its time ranges; suspended otherwise. Every
// time here is trusted time; fail-closed: in force when it is unknown.

/// The part of the week (wall-clock time, in the lock's frozen zone) during
/// which [lock] is in force on a block with [schedule].
///
/// Mode B covers the whole week. Mode A covers the time ranges plus the
/// freeze before each of them: « la veille » is 24 h of wall-clock time
/// before the range (decision 020: the frise and the engine use the same
/// weekly rule, at the cost of one hour on daylight saving days).
WeekCoverage lockedCoverage(Lock lock, Schedule schedule) {
  if (!lock.isDuringSlots) return WeekCoverage.full;
  return schedule.coverage.expandedBefore(lock.freezeBefore.inMinutes);
}

/// Whether [block]'s lock is in force at [trustedNow]. `false` without a
/// lock (a pending lock is not in force yet).
///
/// Fail-closed: in force without trusted time, or beyond the horizon of the
/// lock's frozen time zone.
bool isLockInForce(Block block, DateTime? trustedNow) {
  final lock = block.lock;
  if (lock == null) return false;
  if (!lock.isDuringSlots) return true;
  if (trustedNow == null || !lock.timeZone.covers(trustedNow)) return true;
  return lockedCoverage(
    lock,
    block.schedule,
  ).coversWallTime(wallTimeAt(trustedNow, lock.timeZone));
}

/// Next instant after [trustedNow] at which [isLockInForce] changes for
/// [block] because of its schedule (mode A only), or `null` if none is
/// foreseeable within [horizon]. The end of the lock is not included.
DateTime? nextLockPhaseChange(
  Block block,
  DateTime? trustedNow, {
  Duration horizon = const Duration(days: 8),
}) {
  final lock = block.lock;
  if (lock == null || !lock.isDuringSlots || trustedNow == null) return null;
  if (!lock.timeZone.covers(trustedNow)) return null;
  return nextCoverageTransition(
    lockedCoverage(lock, block.schedule),
    trustedNow.toUtc(),
    lock.timeZone,
    horizon,
  );
}

/// Whether a mode A lock with [freezeBefore] on [schedule] would never be
/// suspended: then it would have no end (question 2 of the proposal).
bool duringSlotsNeverSuspended(Schedule schedule, Duration freezeBefore) =>
    schedule.coverage.expandedBefore(freezeBefore.inMinutes).isFull;
