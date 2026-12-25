/// Shared harness of the robustness tests (random inputs, random action
/// sequences). Every case is reproducible: case `i` of a run with seed `S`
/// uses `Random(caseSeed(S, i))`, and a failure prints the command that
/// replays it alone.
///
/// Used by the fast tests (`dart test`, fixed seeds, few iterations) and by
/// the long runner `daemon/tool/fuzz.dart` (`--seed`, `--iterations`).
library;

import 'dart:async';
import 'dart:math';

import 'package:test/test.dart';

/// One case of a target: [random] is the only source of randomness allowed.
typedef FuzzCase = FutureOr<void> Function(Random random);

/// A named family of random cases.
final class FuzzTarget {
  const FuzzTarget(
    this.name,
    this.description,
    this.body, {
    this.testIterations = 200,
  });

  /// Stable name, used by `--target`.
  final String name;
  final String description;
  final FuzzCase body;

  /// Iterations in `dart test` (keep each target under a few seconds).
  final int testIterations;
}

/// A failed case, with what is needed to replay it.
final class FuzzFailure implements Exception {
  FuzzFailure(
    this.target,
    this.seed,
    this.iteration,
    this.caseSeed,
    this.error,
    this.stack,
  );

  final String target;
  final int seed;
  final int iteration;
  final Object error;
  final StackTrace stack;

  final int caseSeed;

  @override
  String toString() =>
      'Fuzz target "$target" failed (seed $seed, iteration $iteration, '
      'case $caseSeed): $error\n'
      'Replay: dart run tool/fuzz.dart --target $target '
      '--case $caseSeed\n$stack';
}

/// Seed of case [iteration] of a run seeded with [seed] (31-bit, stable).
int fuzzCaseSeed(int seed, int iteration) {
  // SplitMix-like mixing, kept within 31 bits for Random().
  var x = (seed * 0x9E3779B1 + iteration * 0x85EBCA77) & 0x7FFFFFFF;
  x = ((x ^ (x >> 15)) * 0x2C1B3C6D) & 0x7FFFFFFF;
  x = ((x ^ (x >> 12)) * 0x297A2D39) & 0x7FFFFFFF;
  return x ^ (x >> 15);
}

/// Runs [iterations] cases of [target]. Throws a [FuzzFailure] on the first
/// failing case.
Future<void> runFuzzTarget(
  FuzzTarget target, {
  required int seed,
  required int iterations,
  int firstIteration = 0,
}) async {
  for (var i = firstIteration; i < firstIteration + iterations; i++) {
    await runFuzzCase(target, seed: seed, iteration: i);
  }
}

/// Runs case [iteration] of [target] with [seed].
Future<void> runFuzzCase(
  FuzzTarget target, {
  required int seed,
  required int iteration,
}) => replayFuzzCase(
  target,
  fuzzCaseSeed(seed, iteration),
  seed: seed,
  iteration: iteration,
);

/// Runs one case from its case seed (see [FuzzFailure.caseSeed]).
Future<void> replayFuzzCase(
  FuzzTarget target,
  int caseSeed, {
  int seed = -1,
  int iteration = -1,
}) async {
  try {
    await target.body(Random(caseSeed));
  } on FuzzFailure {
    rethrow;
  } on Object catch (e, stack) {
    // TestFailure included: the expectation of the case failed.
    throw FuzzFailure(target.name, seed, iteration, caseSeed, e, stack);
  }
}

/// Seed of the fast tests. Fixed for reproducible runs; the environment
/// variable `VERROU_FUZZ_SEED` can change it for a one-off exploration.
int fuzzTestSeed(Map<String, String> environment) =>
    int.tryParse(environment['VERROU_FUZZ_SEED'] ?? '') ?? 20261213;

/// Declares one `test` per target, with [seed] and the target's own number
/// of iterations.
void declareFuzzTests(List<FuzzTarget> targets, {required int seed}) {
  for (final target in targets) {
    test(
      '${target.name}: ${target.description}',
      () =>
          runFuzzTarget(target, seed: seed, iterations: target.testIterations),
      // `engine-model` alone takes about 45 s on the Windows CI machines.
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
}

/// Fails the current case with [message] (a [TestFailure], like `expect`).
Never fuzzFail(String message) => throw TestFailure(message);

// --- Random helpers ---------------------------------------------------------

extension FuzzRandom on Random {
  /// One element of [items].
  T pick<T>(List<T> items) => items[nextInt(items.length)];

  /// `true` with probability [p].
  bool chance(double p) => nextDouble() < p;

  /// An integer in `[min, max]`.
  int range(int min, int max) => min + nextInt(max - min + 1);

  /// [length] random bytes.
  List<int> bytes(int length) => [
    for (var i = 0; i < length; i++) nextInt(256),
  ];

  /// A random string of [length] code units drawn from [alphabet] or, when
  /// null, from a mix of ASCII, control characters, accents, emoji and lone
  /// surrogates.
  String text(int length, {String? alphabet}) {
    if (alphabet != null) {
      return String.fromCharCodes([
        for (var i = 0; i < length; i++)
          alphabet.codeUnitAt(nextInt(alphabet.length)),
      ]);
    }
    final buffer = StringBuffer();
    for (var i = 0; i < length; i++) {
      buffer.write(switch (nextInt(10)) {
        0 => String.fromCharCode(nextInt(32)),
        1 => pick(const [
          '\u00e9',
          '\u00df',
          '\u0416',
          '\u4e2d',
          '\u200b',
          '\u202e',
          '\ufeff',
        ]),
        2 => pick(const [
          '\u{1F600}',
          '\u{1F44D}\u{1F3FD}',
          '\u{1F1EB}\u{1F1F7}',
        ]),
        3 => String.fromCharCode(0xD800 + nextInt(0x800)), // Lone surrogate.
        4 => pick(const ['"', r'\', '/', '{', '}', '[', ']', ':', ',', '%']),
        _ => String.fromCharCode(0x20 + nextInt(0x5F)),
      });
    }
    return buffer.toString();
  }
}
