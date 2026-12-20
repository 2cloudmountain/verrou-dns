import 'dart:math';

/// Characters used by text challenges (PLAN §3.4.1): upper and lower case
/// letters and digits 2–9, without the ambiguous `0 O o 1 l I i`.
/// Case-sensitive.
abstract final class ChallengeAlphabet {
  static const String characters =
      'abcdefghjkmnpqrstuvwxyz'
      'ABCDEFGHJKLMNPQRSTUVWXYZ'
      '23456789';

  /// Characters that must never appear.
  static const String excluded = '0Oo1lIi';
}

/// Generates a random challenge text of [length] characters.
/// Use `Random.secure()` outside tests.
String generateChallengeText(int length, Random random) {
  if (length <= 0) {
    throw ArgumentError.value(length, 'length', 'must be positive');
  }
  const chars = ChallengeAlphabet.characters;
  return String.fromCharCodes([
    for (var i = 0; i < length; i++)
      chars.codeUnitAt(random.nextInt(chars.length)),
  ]);
}

/// Splits [text] into groups of [groupSize] characters separated by spaces,
/// for display in the challenge image. The spaces are not typed.
String groupForDisplay(String text, {int groupSize = 5}) {
  final groups = <String>[
    for (var i = 0; i < text.length; i += groupSize)
      text.substring(i, min(i + groupSize, text.length)),
  ];
  return groups.join(' ');
}

/// Thresholds below which typing is considered not human (PLAN §3.4.1).
final class TypingRules {
  const TypingRules({
    this.minMedianInterval = const Duration(milliseconds: 40),
    this.minTimePerCharacter = const Duration(milliseconds: 80),
  });

  /// The median delay between two keystrokes must be at least this.
  final Duration minMedianInterval;

  /// The total typing time must be at least `length ×` this.
  final Duration minTimePerCharacter;
}

/// Why a challenge was replaced by a new one.
enum ChallengeResetReason {
  /// A paste (shortcut, context menu, drag and drop) was reported.
  pasted,

  /// A key event did not contain exactly one character.
  invalidKeyEvent,

  /// Typing was too fast to be human.
  typedTooFast,

  /// The submitted text was wrong.
  wrongText,
}

/// Outcome of a challenge event.
sealed class ChallengeOutcome {
  const ChallengeOutcome();
}

/// The event was recorded; the challenge goes on.
final class ChallengeContinues extends ChallengeOutcome {
  const ChallengeContinues();
}

/// A new challenge text was generated (the UI must fetch the new image).
final class ChallengeWasReset extends ChallengeOutcome {
  const ChallengeWasReset(this.reason);
  final ChallengeResetReason reason;
}

/// The challenge is passed.
final class ChallengePassed extends ChallengeOutcome {
  const ChallengePassed();
}

/// One text challenge session, fed with keystrokes one by one.
///
/// Lives in the daemon only: [target] is never sent to a client in clear
/// (only rendered as an image). Timestamps are the daemon's reception times
/// on a monotonic clock.
final class ChallengeSession {
  ChallengeSession({
    required this.length,
    required Random random,
    this.rules = const TypingRules(),
  }) : _random = random {
    _target = generateChallengeText(length, random);
  }

  final int length;
  final TypingRules rules;
  final Random _random;

  late String _target;
  final StringBuffer _typed = StringBuffer();
  final List<Duration> _eventTimes = [];
  int _generation = 0;
  bool _passed = false;

  /// The text to type. Daemon-only: render it, never send it.
  String get target => _target;

  /// Incremented each time a new text is generated (starts at 0).
  int get generation => _generation;

  /// Number of characters currently typed.
  int get typedLength => _typed.length;

  bool get isPassed => _passed;

  /// A key event. Must contain exactly one character (one code point).
  ChallengeOutcome key(String character, Duration receivedAt) {
    _ensureOpen();
    if (character.runes.length != 1) {
      return _reset(ChallengeResetReason.invalidKeyEvent);
    }
    _typed.write(character);
    _eventTimes.add(receivedAt);
    return const ChallengeContinues();
  }

  /// Deletes the last typed character (no-op when nothing is typed).
  ChallengeOutcome backspace(Duration receivedAt) {
    _ensureOpen();
    final typed = _typed.toString();
    if (typed.isNotEmpty) {
      final runes = typed.runes.toList()..removeLast();
      _typed
        ..clear()
        ..write(String.fromCharCodes(runes));
    }
    _eventTimes.add(receivedAt);
    return const ChallengeContinues();
  }

  /// A paste was attempted: always generates a new challenge.
  ChallengeOutcome paste() {
    _ensureOpen();
    return _reset(ChallengeResetReason.pasted);
  }

  /// Validates the typed text. Too fast or wrong: new challenge.
  ChallengeOutcome submit() {
    _ensureOpen();
    if (_typedTooFast()) return _reset(ChallengeResetReason.typedTooFast);
    if (_typed.toString() != _target) {
      return _reset(ChallengeResetReason.wrongText);
    }
    _passed = true;
    return const ChallengePassed();
  }

  bool _typedTooFast() {
    final times = _eventTimes;
    if (times.length < 2) return true;
    final intervals = [
      for (var i = 1; i < times.length; i++) times[i] - times[i - 1],
    ]..sort();
    final mid = intervals.length ~/ 2;
    final median = intervals.length.isOdd
        ? intervals[mid]
        : (intervals[mid - 1] + intervals[mid]) ~/ 2;
    final total = times.last - times.first;
    return median < rules.minMedianInterval ||
        total < rules.minTimePerCharacter * length;
  }

  ChallengeOutcome _reset(ChallengeResetReason reason) {
    _target = generateChallengeText(length, _random);
    _typed.clear();
    _eventTimes.clear();
    _generation++;
    return ChallengeWasReset(reason);
  }

  void _ensureOpen() {
    if (_passed) throw StateError('Challenge already passed');
  }
}
