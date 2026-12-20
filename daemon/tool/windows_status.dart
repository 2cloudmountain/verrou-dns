// Read-only view of what VerrouDNS manages on Windows (decision 009):
// adapters and their static DNS, the VerrouDNS firewall rules, the browser
// policies, the services and the port 53. Changes nothing, needs no admin
// right; the only commands it runs are `netstat` and `tasklist`. Used by the
// owner's checklist (docs/checklists/windows.md).
//
//   dart run daemon/tool/windows_status.dart          (dev names)
//   dart run daemon/tool/windows_status.dart --final  (final names)
import 'dart:io';

import 'package:verroudns_daemon/src/diagnostics/windows_report.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';

Future<void> main(List<String> args) async {
  if (!Platform.isWindows) {
    stderr.writeln('Outil Windows seulement.');
    exitCode = 64;
    return;
  }
  final layout = WindowsLayout(
    programFiles: WindowsLayout.fromEnvironment().programFiles,
    programData: WindowsLayout.fromEnvironment().programData,
    dev: !args.contains('--final'),
  );
  await writeWindowsSystemReport(layout, stdout);
}
