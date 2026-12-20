import 'dart:math';

/// Exponential backoff with jitter for transient failures (429, 5xx,
/// network).
final class RetryPolicy {
  const RetryPolicy({
    this.maxAttempts = 5,
    this.initialDelay = const Duration(seconds: 1),
    this.maxDelay = const Duration(seconds: 60),
    this.multiplier = 2,
  }) : assert(maxAttempts >= 1, 'at least one attempt');

  /// No retry at all.
  static const none = RetryPolicy(maxAttempts: 1);

  /// Total attempts, the first one included.
  final int maxAttempts;
  final Duration initialDelay;
  final Duration maxDelay;
  final num multiplier;

  /// Delay before retry number [retry] (1 for the first retry): between 50 %
  /// and 100 % of `initialDelay × multiplier^(retry − 1)`, capped at
  /// [maxDelay].
  Duration delayBeforeRetry(int retry, Random random) {
    final base = initialDelay.inMilliseconds * pow(multiplier, retry - 1);
    final capped = min(base.toDouble(), maxDelay.inMilliseconds.toDouble());
    final jittered = capped * (0.5 + random.nextDouble() * 0.5);
    return Duration(milliseconds: jittered.round());
  }
}
