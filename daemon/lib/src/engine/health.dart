import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/storage/engine_config.dart';

/// Tracks the health of NextDNS and of the Internet connection, on the
/// monotonic clock (insensitive to system clock changes), and decides the
/// fallback and API-loss conditions (PLAN §3.6, decision 006 §4).
final class HealthMonitor {
  HealthMonitor({required this._clock, required this.timings});

  final MonotonicClock _clock;
  final EngineTimings timings;

  Duration? _dohFailingSince;
  bool _dohEverSucceeded = false;
  Duration? _apiDeniedSince;
  Duration? _lastApiAnswer;
  Duration? _fallbackUntil;

  // --- NextDNS DoH -------------------------------------------------------

  void recordDohSuccess() {
    _dohFailingSince = null;
    _dohEverSucceeded = true;
  }

  void recordDohFailure() => _dohFailingSince ??= _clock.elapsed;

  /// Whether the last NextDNS DoH exchange succeeded (true until a failure).
  bool get dohReachable => _dohFailingSince == null;

  bool get dohEverSucceeded => _dohEverSucceeded;

  /// How long NextDNS DoH has been failing without interruption.
  Duration? get dohFailingFor {
    final since = _dohFailingSince;
    return since == null ? null : _clock.elapsed - since;
  }

  // --- NextDNS API -------------------------------------------------------

  /// The API answered (any HTTP status). [denied]: 401/403.
  void recordApiAnswer({required bool denied}) {
    _lastApiAnswer = _clock.elapsed;
    if (denied) {
      _apiDeniedSince ??= _clock.elapsed;
    } else {
      _apiDeniedSince = null;
    }
  }

  /// A probe got an HTTP answer whose meaning is unknown: proves only that
  /// the API is reachable.
  void recordApiReachable() => _lastApiAnswer = _clock.elapsed;

  /// Forgets the denial, e.g. after a new API key was set up.
  void resetApi() {
    _apiDeniedSince = null;
  }

  /// 401/403 without interruption for [EngineTimings.apiDeniedBeforeLoss].
  bool get apiAccessLost {
    final since = _apiDeniedSince;
    return since != null &&
        _clock.elapsed - since >= timings.apiDeniedBeforeLoss;
  }

  bool get apiAnsweredRecently {
    final last = _lastApiAnswer;
    return last != null && _clock.elapsed - last <= timings.apiAnswerFreshness;
  }

  // --- Reference points --------------------------------------------------

  /// Number of reference points that answered at the last probe.
  int referencePointsReachable = 0;

  // --- Fallback ----------------------------------------------------------

  /// Fallback may start: NextDNS DoH down long enough, and Internet
  /// reachable (2 reference points, or a recent API answer: option 3).
  bool get fallbackAvailable {
    final failing = dohFailingFor;
    return failing != null &&
        failing >= timings.dohFailureBeforeFallback &&
        (referencePointsReachable >= EngineConfig.requiredReferencePoints ||
            apiAnsweredRecently);
  }

  void activateFallback() =>
      _fallbackUntil = _clock.elapsed + timings.fallbackDuration;

  void endFallback() => _fallbackUntil = null;

  /// Time left in fallback mode, `null` when not active. Zero or negative
  /// means it must end now.
  Duration? get fallbackRemaining {
    final until = _fallbackUntil;
    return until == null ? null : until - _clock.elapsed;
  }

  bool get fallbackActive => _fallbackUntil != null;
}
