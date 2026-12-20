import 'dart:io';

import 'dns_targets.dart';
import 'fuzz_harness.dart';

/// Random and malformed DNS messages (fixed seed; see `fuzz_harness.dart`).
/// The server binds 127.0.0.1 on a random high port, never 53.
void main() {
  declareFuzzTests(dnsTargets, seed: fuzzTestSeed(Platform.environment));
}
