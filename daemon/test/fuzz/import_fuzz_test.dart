import 'dart:io';

import 'fuzz_harness.dart';
import 'import_targets.dart';

/// Random and damaged exports of blocks (fixed seed; see
/// `fuzz_harness.dart`).
void main() {
  declareFuzzTests(importTargets, seed: fuzzTestSeed(Platform.environment));
}
