/// Property tests of the text challenge (PLAN §3.4.1): typing rules checked
/// against an independent oracle, and the text never leaves the daemon in
/// clear (image, JSON of the API).
library;

import 'dart:convert';
import 'dart:math';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import '../support/dns_fixtures.dart' show FakeMonotonicClock;
import 'fuzz_harness.dart';

final challengeTargets = <FuzzTarget>[
  const FuzzTarget(
    'challenge-typing',
    'paste, too fast, wrong text, backspace and random rhythms follow the '
        'rules',
    _typing,
    testIterations: 500,
  ),
  const FuzzTarget(
    'challenge-secrecy',
    'the challenge text is never in the image nor in the API JSON',
    _secrecy,
    testIterations: 15,
  ),
];

/// What the oracle expects from `submit`.
enum _Expected { passed, tooFast, wrong }

/// Independent re-implementation of the rules of PLAN §3.4.1.
final class _Oracle {
  _Oracle(this.length, this.rules);

  final int length;
  final TypingRules rules;
  final typed = <int>[]; // Runes.
  final times = <Duration>[];

  void reset() {
    typed.clear();
    times.clear();
  }

  _Expected submit(String target) {
    if (_tooFast()) return _Expected.tooFast;
    return String.fromCharCodes(typed) == target
        ? _Expected.passed
        : _Expected.wrong;
  }

  bool _tooFast() {
    if (times.length < 2) return true;
    final gaps = [
      for (var i = 1; i < times.length; i++)
        (times[i] - times[i - 1]).inMicroseconds,
    ]..sort();
    final n = gaps.length;
    final median = n.isOdd
        ? gaps[n ~/ 2]
        : (gaps[n ~/ 2 - 1] + gaps[n ~/ 2]) ~/ 2;
    final total = (times.last - times.first).inMicroseconds;
    return median < rules.minMedianInterval.inMicroseconds ||
        total < rules.minTimePerCharacter.inMicroseconds * length;
  }
}

/// Delay before the next event, in a rhythm chosen for the whole case.
Duration _gap(Random r, int rhythm) => Duration(
  milliseconds: switch (rhythm) {
    0 => r.range(0, 15), // A bot.
    1 => r.range(80, 400), // A person.
    2 => r.chance(0.9) ? r.range(30, 50) : r.range(500, 3000), // Bursts.
    3 => r.chance(0.5) ? 0 : r.range(150, 250), // Half instant.
    _ => r.range(35, 90), // Around the thresholds.
  },
);

Future<void> _typing(Random r) async {
  final length = r.pick([20, 21, 50, 200, 500]);
  final rules = r.chance(0.8)
      ? const TypingRules()
      : TypingRules(
          minMedianInterval: Duration(milliseconds: r.range(0, 60)),
          minTimePerCharacter: Duration(milliseconds: r.range(0, 120)),
        );
  final session = ChallengeSession(
    length: length,
    random: Random(r.nextInt(1 << 32)),
    rules: rules,
  );
  final oracle = _Oracle(length, rules);
  final rhythm = r.nextInt(5);
  var now = Duration(seconds: r.range(0, 100000));
  var generation = 0;

  void checkText() {
    final target = session.target;
    if (target.length != length) fuzzFail('text of ${target.length} chars');
    for (final c in target.split('')) {
      if (!ChallengeAlphabet.characters.contains(c) ||
          ChallengeAlphabet.excluded.contains(c)) {
        fuzzFail('character "$c" outside the alphabet');
      }
    }
  }

  void expectReset(ChallengeOutcome outcome, ChallengeResetReason reason) {
    if (outcome is! ChallengeWasReset || outcome.reason != reason) {
      fuzzFail('expected a reset ($reason), got $outcome');
    }
    generation++;
    oracle.reset();
    if (session.generation != generation || session.typedLength != 0) {
      fuzzFail('reset did not clear the session');
    }
    checkText();
  }

  // A diligent typist fixes typos and submits once done; the others act at
  // random.
  final diligent = r.chance(0.6);
  checkText();
  for (var step = 0, n = r.range(1, 4 * length); step < n; step++) {
    now += _gap(r, rhythm);
    final target = session.target;
    final position = oracle.typed.length;
    final typedText = String.fromCharCodes(oracle.typed);
    final int choice;
    if (!diligent) {
      choice = r.nextInt(100);
    } else if (!target.startsWith(typedText)) {
      choice = 75; // Backspace.
    } else if (position == target.length) {
      choice = 99; // Submit.
    } else {
      choice = r.chance(0.98) ? 0 : r.nextInt(100);
    }
    switch (choice) {
      case < 70: // The expected character, or a typo.
        final char = position < target.length && r.chance(diligent ? 0.97 : 0.9)
            ? target[position]
            : r.text(1, alphabet: 'abcXYZ23oO0l1Ii');
        final outcome = session.key(char, now);
        if (outcome is! ChallengeContinues) fuzzFail('key refused: $outcome');
        oracle
          ..typed.add(char.runes.single)
          ..times.add(now);
      case < 78:
        session.backspace(now);
        if (oracle.typed.isNotEmpty) oracle.typed.removeLast();
        oracle.times.add(now);
      case < 80: // Not exactly one character (code point).
        final bad = r.pick(['', 'ab', 'aaa', '\u{1F600}x', 'e\u0301']);
        expectReset(
          session.key(bad, now),
          ChallengeResetReason.invalidKeyEvent,
        );
      case < 81: // One code point outside the alphabet: accepted, wrong.
        final odd = r.pick(['\u{1F600}', '\u00e9', ' ', '\u0000', '\u202e']);
        session.key(odd, now);
        oracle
          ..typed.add(odd.runes.single)
          ..times.add(now);
      case < 83:
        expectReset(session.paste(), ChallengeResetReason.pasted);
      default:
        final expected = oracle.submit(target);
        final outcome = session.submit();
        switch (expected) {
          case _Expected.passed:
            if (outcome is! ChallengePassed) {
              fuzzFail('oracle says passed, session says $outcome');
            }
            // A passed challenge accepts nothing more.
            try {
              session.key('a', now);
              fuzzFail('event accepted after the pass');
              // The session refuses use after a pass, on purpose.
              // ignore: avoid_catching_errors
            } on StateError {
              return;
            }
          case _Expected.tooFast:
            expectReset(outcome, ChallengeResetReason.typedTooFast);
          case _Expected.wrong:
            expectReset(outcome, ChallengeResetReason.wrongText);
        }
    }
  }
}

Future<void> _secrecy(Random r) async {
  final clock = FakeMonotonicClock();
  final manager = ChallengeManager(
    random: Random(r.nextInt(1 << 32)),
    clock: clock,
    renderer: ChallengeImageRenderer(random: Random(r.nextInt(1 << 32))),
  );
  final length = r.pick([20, 50, 200, 500]);
  final challenge = manager.start(
    r.chance(0.8) ? ExitPurpose('b${r.nextInt(3)}') : const FallbackPurpose(),
    length,
  );
  for (var i = 0, n = r.range(1, 3); i < n; i++) {
    final target = challenge.session.target;
    final image = manager.imageOf(challenge);
    final payloads = [
      jsonEncode(ExitChallengeStarted(image).toJson()),
      jsonEncode(
        ChallengeResetEvent(
          reason: r.pick(ChallengeResetReason.values),
          challenge: image,
        ).toJson(),
      ),
    ];
    final png = latin1.decode(image.png);
    final pieces = [
      target,
      groupForDisplay(target),
      target.toLowerCase(),
      // Any 12 characters in a row would already say too much.
      for (var at = 0; at + 12 <= target.length; at += 12)
        target.substring(at, at + 12),
    ];
    for (final piece in pieces) {
      for (final payload in [...payloads, png, base64.encode(image.png)]) {
        if (payload.contains(piece)) {
          fuzzFail('challenge text "$piece" found in a payload');
        }
      }
    }
    if (image.length != length) fuzzFail('image length ${image.length}');
    challenge.session.paste(); // New text, new image.
  }
}
