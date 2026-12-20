import 'dart:io';

import 'engine_model_targets.dart';
import 'fuzz_harness.dart';

/// Model-based tests of the engine and lock rules on fakes (fixed seed; see
/// `fuzz_harness.dart`).
void main() {
  declareFuzzTests(
    engineModelTargets,
    seed: fuzzTestSeed(Platform.environment),
  );
}
