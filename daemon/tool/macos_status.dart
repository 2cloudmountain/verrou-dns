// Read-only view of what VerrouDNS manages on macOS (decision 011): DNS of
// the network services, DNS published in the dynamic store, default
// resolver, `pf` and the VerrouDNS anchor, Firefox policy, launchd jobs,
// files and port 53. Changes nothing. Used by the owner's checklist
// (docs/checklists/macos.md).
//
// Some reads need root (`pfctl`, `launchctl print system/…`, `lsof` of root
// processes): run `sudo -v` first; the tool then uses `sudo -n` for those
// read-only commands only, and shows « ? (sudo -v d’abord) » otherwise.
//
//   dart run daemon/tool/macos_status.dart          (dev names)
//   dart run daemon/tool/macos_status.dart --final  (final names)
import 'dart:io';

import 'package:verroudns_daemon/src/diagnostics/macos_report.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';

Future<void> main(List<String> args) async {
  if (!Platform.isMacOS) {
    stderr.writeln('Outil macOS seulement.');
    exitCode = 64;
    return;
  }
  final layout = MacLayout(dev: !args.contains('--final'));
  await writeMacSystemReport(layout, stdout);
}
