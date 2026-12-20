// System test of the development build (decision 012): runs the Windows or
// macOS checklist on the real machine, restores it on failure and writes a
// report in build/e2e/. MODIFIES THE SYSTEM: run by the owner only (or by
// Claude inside the test VM), as administrator or root, from the compiled
// binary (`dart run tool/build.dart dev`):
//
//   .\build\verroudns-e2e.exe run [--reboot] | bypass | resume | rescue
//   sudo --preserve-env=NEXTDNS_API_KEY ./build/verroudns-e2e run …
import 'dart:io';

import 'package:verroudns_daemon/src/e2e/e2e_cli.dart';

Future<void> main(List<String> args) async {
  exitCode = await runE2eCli(args, out: stdout);
}
