import 'dart:io';

import 'challenge_targets.dart';
import 'fuzz_harness.dart';

/// Property tests of the text challenge (fixed seed; see `fuzz_harness.dart`).
void main() {
  declareFuzzTests(challengeTargets, seed: fuzzTestSeed(Platform.environment));
}
