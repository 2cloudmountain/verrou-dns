import 'dart:io';

import 'package:verroudns_daemon/src/system/binary_files.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/update/update_manager.dart';

/// Gives the data folder the rights and files `install` gives it, at each
/// start of the engine. A folder lost and made again by the engine is root's
/// alone: the state came back from its copy, but the app could not read its
/// token any more, and no update could be installed. Never throws.
Future<void> repairMacFiles(
  MacLayout layout,
  CommandRunner commands,
  void Function(String) log,
) async {
  final paths = layout.dataPaths;
  Future<bool> run(String executable, List<String> arguments) async {
    final result = await commands.run(executable, arguments);
    if (!result.ok) {
      log('${formatCommandLine(executable, arguments)} : $result');
    }
    return result.ok;
  }

  try {
    await paths.logs.create(recursive: true);
    for (final (mode, path) in [
      ('711', layout.dataDir),
      ('755', paths.logs.path),
      ('644', paths.clientToken.path),
      ('600', paths.adminToken.path),
    ]) {
      await run('/bin/chmod', [mode, path]);
    }
    final installed = File(layout.installedExecutable);
    final spare = File(layout.spareExecutable);
    if (spare.existsSync() ||
        !installed.existsSync() ||
        UpdatePaths(paths).pending.existsSync()) {
      return;
    }
    await replaceBinary(
      installed,
      spare,
      finish: (fresh) async {
        await run('/usr/sbin/chown', ['root:wheel', fresh.path]);
        await run('/bin/chmod', ['755', fresh.path]);
      },
    );
    log('Copie de secours du binaire absente : refaite.');
  } on Object catch (e) {
    log('Droits du dossier de données : $e');
  }
}
