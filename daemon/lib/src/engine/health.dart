import 'package:verroudns_core/verroudns_core.dart';

/// Tracks whether the DNS servers answer, on the monotonic clock
/// (insensitive to system clock changes).
final class HealthMonitor {
  HealthMonitor({required this._clock});

  final MonotonicClock _clock;

  Duration? _failingSince;

  void recordSuccess() => _failingSince = null;

  void recordFailure() => _failingSince ??= _clock.elapsed;

  /// Whether the last exchange succeeded (true until a failure).
  bool get reachable => _failingSince == null;

  /// How long every server has been failing without interruption.
  Duration? get failingFor {
    final since = _failingSince;
    return since == null ? null : _clock.elapsed - since;
  }
}
