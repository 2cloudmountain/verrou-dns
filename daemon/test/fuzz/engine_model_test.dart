import 'dart:io';

import 'package:test/test.dart';

import 'engine_model_targets.dart';
import 'fuzz_harness.dart';

/// Model-based tests of the engine and lock rules on fakes (fixed seed; see
/// `fuzz_harness.dart`).
void main() {
  declareFuzzTests(
    engineModelTargets,
    seed: fuzzTestSeed(Platform.environment),
  );

  // Case found on 2026-12-29: a due change of VPN, not saved yet, waits again
  // when the system clock jumps (the trusted time may then be late).
  test('engine-model: an unsaved change of VPN and a clock jump', () async {
    final target = engineModelTargets.firstWhere(
      (target) => target.name == 'engine-model',
    );
    await replayFuzzCase(target, 1147828419);
  });
}
