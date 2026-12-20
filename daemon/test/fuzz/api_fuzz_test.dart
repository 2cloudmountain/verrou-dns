import 'dart:io';

import 'api_targets.dart';
import 'fuzz_harness.dart';

/// Random requests to the local API on 127.0.0.1, random port, engine on
/// fakes (fixed seed; see `fuzz_harness.dart`).
void main() {
  declareFuzzTests(apiTargets, seed: fuzzTestSeed(Platform.environment));
}
