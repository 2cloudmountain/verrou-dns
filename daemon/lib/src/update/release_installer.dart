import 'dart:io';

import 'package:verroudns_daemon/src/system/binary_files.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/macos/launchd.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/windows/windows_api.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';
import 'package:verroudns_daemon/src/update/update_manager.dart';

// Puts the binary of a release in place on each platform (decision 018).
// Order: spare copy first, then the installed binary, so that the guardian
// (which puts back an installed binary that differs from the spare one,
// decision 015 F14) follows the change instead of undoing it.

/// Common file work; the platforms only differ in how a binary is finished
/// (owner, mode) and how a running one is replaced.
abstract base class FileReleaseInstaller implements ReleaseInstaller {
  FileReleaseInstaller({
    required this.installed,
    required this.spare,
    required this.keepAside,
  });

  /// The binary the services run.
  final File installed;

  /// Its spare copy, in the data folder (SYSTEM / root only).
  final File spare;

  /// Whether a running binary has to be renamed to make room for the new one.
  final bool keepAside;

  @override
  File get spareExecutable => spare;

  @override
  String get executableName => installed.uri.pathSegments.last;

  @override
  Future<void> putInPlace(File source, void Function(String) log) async {
    for (final target in [spare, installed]) {
      await replaceBinary(source, target, finish: finish, keepAside: keepAside);
    }
    log('Binaire mis en place : ${installed.path} (et sa copie de secours).');
  }

  /// Owner and mode of a freshly copied binary.
  Future<void> finish(File file);
}

/// Windows: a running executable cannot be overwritten, but it can be
/// renamed; the service uses the new file at its next start.
final class WindowsReleaseInstaller extends FileReleaseInstaller {
  WindowsReleaseInstaller({required this.layout, required this.services})
    : super(
        installed: File(layout.installedExecutable),
        spare: File('${layout.dataPaths.bin.path}\\${layout.executableName}'),
        keepAside: true,
      );

  final WindowsLayout layout;
  final ServiceControl services;

  @override
  Future<void> finish(File file) async {
    // Rights come from the folder (set by `install`).
  }

  /// The engine's cross guard starts a stopped guardian within 5 s, on the
  /// new binary.
  @override
  Future<void> restartGuardian(void Function(String) log) async {
    services.stop(layout.guardianService);
    log('Gardien arrêté : redémarré par le moteur sur le nouveau binaire.');
  }

  /// The guardian starts a stopped engine within 5 s.
  @override
  Future<void> restartEngine(void Function(String) log) async {
    services.stop(layout.engineService);
    log('Moteur arrêté : redémarré par le gardien.');
  }
}

/// macOS: the new file is renamed over the old one (atomic); launchd runs
/// it at the next start.
final class MacReleaseInstaller extends FileReleaseInstaller {
  MacReleaseInstaller({required this.layout, required this.commands})
    : super(
        installed: File(layout.installedExecutable),
        spare: File(layout.spareExecutable),
        keepAside: false,
      );

  final MacLayout layout;
  final CommandRunner commands;

  @override
  Future<void> finish(File file) async {
    // As `install` and the guardian set them; the umask would give 700.
    await _run('/usr/sbin/chown', ['root:wheel', file.path]);
    await _run('/bin/chmod', ['755', file.path]);
  }

  @override
  Future<void> restartGuardian(void Function(String) log) async {
    await _run(kLaunchctl, [
      'kickstart',
      '-k',
      'system/${layout.label(LaunchdJob.guardian)}',
    ]);
    log('Gardien relancé sur le nouveau binaire.');
  }

  @override
  Future<void> restartEngine(void Function(String) log) async {
    await _run(kLaunchctl, [
      'kickstart',
      '-k',
      'system/${layout.label(LaunchdJob.engine)}',
    ]);
    log('Moteur relancé par le gardien.');
  }

  Future<void> _run(String executable, List<String> arguments) async {
    final result = await commands.run(executable, arguments);
    if (!result.ok) {
      throw StateError('${formatCommandLine(executable, arguments)} : $result');
    }
  }
}
