import 'dart:io';

import 'package:verroudns_daemon/src/storage/state_copy.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';

/// The spare copy of the state on macOS, readable by root alone.
StateCopy macStateCopy(MacLayout layout, CommandRunner commands) => StateCopy(
  Directory(layout.stateCopyDir),
  protect: (directory) async {
    for (final (executable, arguments) in [
      ('/usr/sbin/chown', ['root:wheel', directory.path]),
      ('/bin/chmod', ['700', directory.path]),
    ]) {
      final result = await commands.run(executable, arguments);
      if (!result.ok) {
        throw FileSystemException('droits : $result', directory.path);
      }
    }
  },
);
