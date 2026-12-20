import 'dart:io';

import 'package:verroudns_daemon/verroudns_daemon.dart';

Future<void> main(List<String> args) async {
  exitCode = await runCli(args, out: stdout, err: stderr);
}
