import 'dart:io';

import 'doh_targets.dart';
import 'fuzz_harness.dart';

/// Misbehaving DoH servers and outages (fixed seed; see `fuzz_harness.dart`).
/// The servers bind 127.0.0.1 on random high ports, never 53.
void main() {
  declareFuzzTests(dohTargets, seed: fuzzTestSeed(Platform.environment));
}
