import 'dart:math';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

void main() {
  group('ChallengeAlphabet', () {
    const chars = ChallengeAlphabet.characters;

    test('has 55 distinct characters', () {
      expect(chars.length, 55);
      expect(chars.split('').toSet().length, 55);
    });

    test('excludes the ambiguous characters 0 O o 1 l I i', () {
      for (final c in ChallengeAlphabet.excluded.split('')) {
        expect(chars, isNot(contains(c)), reason: c);
      }
    });

    test('contains lower case, upper case and digits 2 to 9', () {
      for (final c in ['a', 'z', 'A', 'L', 'Z', '2', '9']) {
        expect(chars, contains(c));
      }
    });
  });

  group('generateChallengeText', () {
    test('has the requested length and only alphabet characters', () {
      final text = generateChallengeText(500, Random(1));
      expect(text.length, 500);
      expect(
        text.split('').every(ChallengeAlphabet.characters.contains),
        isTrue,
      );
    });

    test('uses the given random source', () {
      expect(
        generateChallengeText(50, Random(7)),
        generateChallengeText(50, Random(7)),
      );
      expect(
        generateChallengeText(50, Random(7)),
        isNot(generateChallengeText(50, Random(8))),
      );
    });

    test('rejects a non-positive length', () {
      expect(() => generateChallengeText(0, Random()), throwsArgumentError);
    });
  });

  test('groupForDisplay splits in groups of 5', () {
    expect(groupForDisplay('abcdefghijkl'), 'abcde fghij kl');
    expect(groupForDisplay('abcde'), 'abcde');
    expect(groupForDisplay(''), '');
  });

  group('ChallengeSession', () {
    const humanPace = Duration(milliseconds: 150);

    ChallengeSession session({int length = 20}) =>
        ChallengeSession(length: length, random: Random(3));

    /// Types [text] one character every [interval], starting at [from].
    Duration type(
      ChallengeSession s,
      String text, {
      Duration interval = humanPace,
      Duration from = Duration.zero,
    }) {
      var t = from;
      for (final c in text.split('')) {
        expect(s.key(c, t), isA<ChallengeContinues>());
        t += interval;
      }
      return t;
    }

    test('passes when the text is typed correctly at a human pace', () {
      final s = session();
      type(s, s.target);
      expect(s.typedLength, 20);
      expect(s.submit(), isA<ChallengePassed>());
      expect(s.isPassed, isTrue);
      expect(s.generation, 0);
    });

    test('is case-sensitive', () {
      final s = session();
      final target = s.target;
      final swapped = target.split('').map((c) {
        final upper = c.toUpperCase();
        return upper == c ? c.toLowerCase() : upper;
      }).join();
      // Only meaningful if the target contains at least one letter.
      expect(swapped, isNot(target));
      type(s, swapped);
      expect(
        s.submit(),
        isA<ChallengeWasReset>().having(
          (r) => r.reason,
          'reason',
          ChallengeResetReason.wrongText,
        ),
      );
    });

    test('a wrong text generates a new challenge', () {
      final s = session();
      final first = s.target;
      type(s, 'x' * 20);
      final outcome = s.submit();
      expect(
        outcome,
        isA<ChallengeWasReset>().having(
          (r) => r.reason,
          'reason',
          ChallengeResetReason.wrongText,
        ),
      );
      expect(s.generation, 1);
      expect(s.typedLength, 0);
      expect(s.target, isNot(first));
      expect(s.target.length, 20);
    });

    test('a paste generates a new challenge', () {
      final s = session();
      final first = s.target;
      type(s, s.target.substring(0, 5));
      expect(
        s.paste(),
        isA<ChallengeWasReset>().having(
          (r) => r.reason,
          'reason',
          ChallengeResetReason.pasted,
        ),
      );
      expect(s.target, isNot(first));
      expect(s.typedLength, 0);
    });

    for (final bad in ['ab', '', 'abcdefghijklmnopqrst']) {
      test('a key event with "${bad.length}" characters resets', () {
        final s = session();
        expect(
          s.key(bad, Duration.zero),
          isA<ChallengeWasReset>().having(
            (r) => r.reason,
            'reason',
            ChallengeResetReason.invalidKeyEvent,
          ),
        );
        expect(s.generation, 1);
      });
    }

    test('backspace removes the last character and allows corrections', () {
      final s = session();
      final target = s.target;
      var t = type(s, target.substring(0, 10));
      expect(s.key('#', t), isA<ChallengeContinues>());
      t += humanPace;
      expect(s.typedLength, 11);
      expect(s.backspace(t), isA<ChallengeContinues>());
      t += humanPace;
      expect(s.typedLength, 10);
      type(s, target.substring(10), from: t);
      expect(s.submit(), isA<ChallengePassed>());
    });

    test('backspace on an empty input does nothing', () {
      final s = session();
      expect(s.backspace(Duration.zero), isA<ChallengeContinues>());
      expect(s.typedLength, 0);
    });

    test('typing with a median interval below 40 ms is too fast', () {
      final s = session();
      type(s, s.target, interval: const Duration(milliseconds: 30));
      expect(
        s.submit(),
        isA<ChallengeWasReset>().having(
          (r) => r.reason,
          'reason',
          ChallengeResetReason.typedTooFast,
        ),
      );
    });

    test('a total time below length × 80 ms is too fast', () {
      // 50 ms between keys passes the median rule, but 19 × 50 ms = 950 ms
      // is below 20 × 80 ms = 1600 ms.
      final s = session();
      type(s, s.target, interval: const Duration(milliseconds: 50));
      expect(
        s.submit(),
        isA<ChallengeWasReset>().having(
          (r) => r.reason,
          'reason',
          ChallengeResetReason.typedTooFast,
        ),
      );
    });

    test('a fast burst hidden among slow keys is caught by the median', () {
      final s = session();
      final target = s.target;
      // 15 keys 10 ms apart, then 5 keys 1 s apart: the total is long
      // enough, but the median interval (10 ms) is not human.
      var t = type(
        s,
        target.substring(0, 15),
        interval: const Duration(milliseconds: 10),
      );
      t += const Duration(seconds: 1);
      type(
        s,
        target.substring(15),
        interval: const Duration(seconds: 1),
        from: t,
      );
      expect(
        s.submit(),
        isA<ChallengeWasReset>().having(
          (r) => r.reason,
          'reason',
          ChallengeResetReason.typedTooFast,
        ),
      );
    });

    test('typing just above both thresholds passes', () {
      final s = session();
      // Median 85 ms ≥ 40 ms; total 19 × 85 = 1615 ms ≥ 1600 ms.
      type(s, s.target, interval: const Duration(milliseconds: 85));
      expect(s.submit(), isA<ChallengePassed>());
    });

    test('custom typing rules are honoured', () {
      final s = ChallengeSession(
        length: 20,
        random: Random(3),
        rules: const TypingRules(
          minMedianInterval: Duration(milliseconds: 200),
        ),
      );
      type(s, s.target);
      expect(s.submit(), isA<ChallengeWasReset>());
    });

    test('no event is accepted once passed', () {
      final s = session();
      type(s, s.target);
      s.submit();
      expect(() => s.key('a', Duration.zero), throwsStateError);
      expect(s.paste, throwsStateError);
      expect(s.submit, throwsStateError);
    });

    test('the fallback challenge has 500 characters, 20 in dev builds', () {
      final s = session(length: ExitPolicyDefaults.fallbackChallengeLength);
      expect(s.target.length, kVerrouDev ? 20 : 500);
    });

    test('the fallback mode is available after 5 min and lasts 30 min, '
        '30 s and 5 min in dev builds', () {
      expect(FallbackDelays.releaseAvailableAfter, const Duration(minutes: 5));
      expect(FallbackDelays.releaseDuration, const Duration(minutes: 30));
      expect(
        FallbackDelays.availableAfter,
        kVerrouDev ? const Duration(seconds: 30) : const Duration(minutes: 5),
      );
      expect(
        FallbackDelays.duration,
        kVerrouDev ? const Duration(minutes: 5) : const Duration(minutes: 30),
      );
    });
  });
}
