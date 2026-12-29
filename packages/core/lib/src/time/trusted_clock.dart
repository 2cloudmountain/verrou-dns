/// System wall clock (can be changed by the user: never trusted for locks).
abstract interface class SystemClock {
  /// Current system time, in UTC.
  DateTime now();
}

/// Monotonic clock: only measures elapsed time, unaffected by clock changes.
abstract interface class MonotonicClock {
  Duration get elapsed;
}

/// The real system clock. The only place allowed to call `DateTime.now()`.
final class RealSystemClock implements SystemClock {
  const RealSystemClock();

  @override
  DateTime now() => DateTime.now().toUtc();
}

/// Monotonic clock backed by a [Stopwatch] started at construction.
final class StopwatchMonotonicClock implements MonotonicClock {
  StopwatchMonotonicClock() : _stopwatch = Stopwatch()..start();

  final Stopwatch _stopwatch;

  @override
  Duration get elapsed => _stopwatch.elapsed;
}

/// Trusted time (PLAN §3.5): the `Date` header of an HTTPS upstream response
/// plus the monotonic time elapsed since. System clock changes are ignored.
///
/// Note: some monotonic clocks stop while the machine sleeps (macOS). The
/// daemon must record server time on every upstream response so the anchor
/// is refreshed right after waking up.
final class TrustedClock {
  TrustedClock({
    required this._system,
    required this._monotonic,
    DateTime? lastKnownTrustedTime,
  }) : _persisted = lastKnownTrustedTime?.toUtc();

  final SystemClock _system;
  final MonotonicClock _monotonic;
  final DateTime? _persisted;

  DateTime? _anchorTime;
  Duration _anchorElapsed = Duration.zero;

  /// System time of the last server time, only to notice a sleep.
  DateTime? _anchorSystem;

  /// A sleep was noticed since the last server time.
  bool _late = false;

  static const _sleepMargin = Duration(minutes: 1);

  /// Records the time given by a trusted HTTPS server (its `Date` header).
  void recordServerTime(DateTime serverTime) {
    _anchorTime = serverTime.toUtc();
    _anchorElapsed = _monotonic.elapsed;
    _anchorSystem = _system.now();
    _late = false;
  }

  /// Whether the machine probably slept since the last server time: the
  /// system clock went ahead of the monotonic one, which stops during a
  /// sleep on macOS. [trustedNow] is then late until the next server time.
  ///
  /// A lock that is suspended at [trustedNow] may be in force by now: the
  /// rules must then do without trusted time. A user who moves the system
  /// clock forward only makes them stricter. Once noticed, it stays so until
  /// the next server time: moving the clock back does not undo the sleep.
  bool get mayBeLate {
    final anchor = _anchorSystem;
    if (anchor == null || _late) return _late;
    final real = _system.now().difference(anchor);
    return _late = real - (_monotonic.elapsed - _anchorElapsed) > _sleepMargin;
  }

  /// Whether a server time was recorded since this clock was created.
  bool get hasTrustedTime => _anchorTime != null;

  /// Trusted current time, or `null` if no server time was recorded since
  /// start. When `null`: locks cannot expire and locked blocks are active.
  DateTime? get trustedNow {
    final anchor = _anchorTime;
    if (anchor == null) return null;
    return anchor.add(_monotonic.elapsed - _anchorElapsed);
  }

  /// Best available time, for what is not lock-related (unlocked blocks,
  /// creating a lock): trusted time if known, otherwise the system clock,
  /// but never earlier than the last persisted trusted time.
  DateTime get bestEffortNow {
    final trusted = trustedNow;
    if (trusted != null) return trusted;
    final system = _system.now().toUtc();
    final floor = _persisted;
    return floor != null && system.isBefore(floor) ? floor : system;
  }

  /// Value to persist so the next start knows a lower bound of the time.
  DateTime? get lastKnownTrustedTime => trustedNow ?? _persisted;
}
