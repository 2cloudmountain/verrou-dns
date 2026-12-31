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

  test(
    'engine-model: an unsaved change of VPN waits again after a clock jump',
    unsavedVpnChangeThenClockJump,
  );
}
