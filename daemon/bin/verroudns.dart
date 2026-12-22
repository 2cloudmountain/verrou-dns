import 'dart:io';

import 'package:verroudns_daemon/verroudns_daemon.dart';

Future<void> main(List<String> args) async {
  // A log that cannot be written (disk full, closed terminal) fails later,
  // through `done`. Unobserved, that error stopped the engine, then again
  // at every restart: no DNS until some space was freed.
  stdout.done.ignore();
  stderr.done.ignore();
  final code = await runCli(args, out: stdout, err: stderr);
  // Exit explicitly: a leftover handle (a socket still closing, a timer)
  // must not keep the process alive. launchd and WinSW start the new
  // binary of an update only once the old process has exited; without
  // this the guardian rolled the update back after 2 min on a real Mac.
  try {
    await Future.wait([stdout.flush(), stderr.flush()]);
  } on Object {
    // A closed stream: nothing left to write.
  }
  exit(code);
}
