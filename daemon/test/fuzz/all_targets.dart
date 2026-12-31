/// Every robustness target, for the long runner `daemon/tool/fuzz.dart`.
library;

import 'api_targets.dart';
import 'challenge_targets.dart';
import 'dns_targets.dart';
import 'doh_targets.dart';
import 'engine_model_targets.dart';
import 'fuzz_harness.dart';
import 'import_targets.dart';
import 'json_targets.dart';

final allFuzzTargets = <FuzzTarget>[
  ...dnsTargets,
  ...dohTargets,
  ...apiTargets,
  ...engineModelTargets,
  ...challengeTargets,
  ...jsonTargets,
  ...importTargets,
];
