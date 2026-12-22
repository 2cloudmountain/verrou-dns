import 'dart:io';

import 'package:verroudns_daemon/src/storage/state_copy.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/windows/windows_installer.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';

/// The spare copy of the state on Windows, open to SYSTEM alone like the
/// data folder. Written by the engine, never by `install`: once protected,
/// the Administrators cannot write there either.
StateCopy windowsStateCopy(WindowsLayout layout, CommandRunner commands) =>
    StateCopy(
      Directory(layout.stateCopyDir),
      protect: (directory) async {
        // Any user can create folders in ProgramData: the owner and the
        // rights a planted folder may carry are replaced, not completed.
        for (final arguments in [
          ['/setowner', kSystemSid, '/T', '/C', '/Q'],
          ['/reset', '/T', '/C', '/Q'],
          ['/inheritance:r', '/grant:r', '$kSystemSid:(OI)(CI)F', '/Q'],
        ]) {
          final result = await commands.run('icacls.exe', [
            directory.path,
            ...arguments,
          ]);
          if (!result.ok) {
            throw FileSystemException('droits : $result', directory.path);
          }
        }
      },
    );
