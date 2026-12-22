import 'package:verroudns_core/src/model/block.dart';
import 'package:verroudns_core/src/time/time_zone.dart';
import 'package:verroudns_core/src/time/trusted_clock.dart';

/// The times needed to evaluate blocks at one moment.
final class EvaluationTime {
  const EvaluationTime({
    required this.trustedNow,
    required this.bestEffortNow,
    this.zone = const SystemTimeZone(),
  });

  /// Snapshot of [clock] now.
  factory EvaluationTime.of(
    TrustedClock clock, {
    TimeZoneResolver zone = const SystemTimeZone(),
  }) => EvaluationTime(
    trustedNow: clock.trustedNow,
    bestEffortNow: clock.bestEffortNow,
    zone: zone,
  );

  /// Trusted time, `null` if none since start.
  final DateTime? trustedNow;

  /// Trusted time if known, else system time (see [TrustedClock]).
  final DateTime bestEffortNow;

  /// Current system time zone. Used for unlocked blocks only: locked blocks
  /// use the zone frozen in their lock.
  final TimeZoneResolver zone;
}

/// Whether [block] must be enforced now.
///
/// - Unlocked: enabled and scheduled at the best-effort time, in the current
///   system time zone.
/// - Locked: scheduled at the trusted time, in the time zone frozen in the
///   lock (changing the system time zone has no effect). Fail-closed: active
///   no matter what without trusted time, or beyond the frozen zone's
///   horizon. `enabled` is not consulted, since locked blocks are always
///   enabled.
bool isBlockActive(Block block, EvaluationTime time) {
  final lock = block.lock;
  if (lock != null) {
    final trusted = time.trustedNow;
    return trusted == null ||
        !lock.timeZone.covers(trusted) ||
        block.schedule.isActiveAt(trusted, lock.timeZone);
  }
  return block.enabled &&
      block.schedule.isActiveAt(time.bestEffortNow, time.zone);
}

/// Next instant at which [isBlockActive] may change because of the
/// schedule, or `null` if none is foreseeable (lock expiry is handled
/// separately via `Lock.until`).
DateTime? nextBlockTransition(Block block, EvaluationTime time) {
  final lock = block.lock;
  if (lock != null) {
    final trusted = time.trustedNow;
    if (trusted == null || !lock.timeZone.covers(trusted)) return null;
    return block.schedule.nextTransitionAfter(trusted, lock.timeZone);
  }
  if (!block.enabled) return null;
  return block.schedule.nextTransitionAfter(time.bestEffortNow, time.zone);
}

/// Every domain blocked now: those of the active blocks, locked or not
/// (decision 024).
Set<String> activeDomains(Iterable<Block> blocks, EvaluationTime time) => {
  for (final block in blocks)
    if (isBlockActive(block, time)) ...block.domains,
};
