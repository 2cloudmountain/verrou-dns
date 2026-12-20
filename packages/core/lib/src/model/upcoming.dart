import 'package:meta/meta.dart';
import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/lock/lock.dart';
import 'package:verroudns_core/src/lock/lock_phase.dart';
import 'package:verroudns_core/src/model/block.dart';
import 'package:verroudns_core/src/model/block_activity.dart';

// Next transitions of a block, for the app's notifications
// (docs/propositions/options-de-verrou.md §3.5). Computed here, on the
// engine's times; the app only displays them.

/// What happens at an [UpcomingTransition].
enum TransitionKind {
  /// The lock ends (its date is reached).
  lockEnds('lockEnds'),

  /// A suspended mode A lock comes back into force: start of the freeze, or
  /// of the time range when there is no freeze.
  lockEngages('lockEngages'),

  /// A mode A lock becomes suspended: the block can be changed again.
  lockSuspends('lockSuspends'),

  /// A pending lock starts.
  lockStarts('lockStarts'),

  /// A disabled block enables itself.
  blockStarts('blockStarts'),

  /// The exit countdown ends: the lock is lifted.
  countdownEnds('countdownEnds'),

  /// Sent by a newer engine, unknown to this client.
  unknown('unknown');

  TransitionKind(this.jsonName);

  final String jsonName;

  static TransitionKind fromJson(String name) =>
      values.firstWhere((k) => k.jsonName == name, orElse: () => unknown);
}

/// One foreseeable change of a block.
@immutable
final class UpcomingTransition {
  UpcomingTransition(this.kind, DateTime at) : at = at.toUtc();

  factory UpcomingTransition.fromJson(JsonMap json) => UpcomingTransition(
    TransitionKind.fromJson(readField<String>(json, 'kind')),
    readInstant(json, 'at'),
  );

  final TransitionKind kind;
  final DateTime at;

  JsonMap toJson() => {'kind': kind.jsonName, 'at': writeInstant(at)};

  @override
  bool operator ==(Object other) =>
      other is UpcomingTransition && other.kind == kind && other.at == at;

  @override
  int get hashCode => Object.hash(kind, at);

  @override
  String toString() => '${kind.jsonName}@$at';
}

/// The next transitions of [block] at [time], sorted by instant.
///
/// Lock-related instants need the trusted time: without it, none is given
/// (nothing about a lock is foreseeable). Scheduled starts use the
/// best-effort time, like the engine that applies them.
List<UpcomingTransition> upcomingTransitions(Block block, EvaluationTime time) {
  final trusted = time.trustedNow;
  final now = time.bestEffortNow;
  final result = <UpcomingTransition>[];
  void add(TransitionKind kind, DateTime? at, DateTime reference) {
    if (at != null && at.isAfter(reference)) {
      result.add(UpcomingTransition(kind, at));
    }
  }

  final lock = block.lock;
  if (lock != null && trusted != null) {
    add(TransitionKind.lockEnds, lock.until, trusted);
    if (lock.exitState case CountdownRunning(:final endsAt)) {
      add(TransitionKind.countdownEnds, endsAt, trusted);
    }
    final change = nextLockPhaseChange(block, trusted);
    if (change != null &&
        (lock.until == null || change.isBefore(lock.until!))) {
      add(
        isLockInForce(block, trusted)
            ? TransitionKind.lockSuspends
            : TransitionKind.lockEngages,
        change,
        trusted,
      );
    }
  }
  add(TransitionKind.lockStarts, block.pendingLock?.startsAt, now);
  add(TransitionKind.blockStarts, block.enableAt, now);
  result.sort((a, b) => a.at.compareTo(b.at));
  return result;
}
