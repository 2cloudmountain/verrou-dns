import 'dart:io';

import 'fuzz_harness.dart';
import 'json_targets.dart';

/// Damaged JSON and data files (fixed seed; see `fuzz_harness.dart`).
void main() {
  declareFuzzTests(jsonTargets, seed: fuzzTestSeed(Platform.environment));
}
