import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/system/file_hash.dart';
import 'package:verroudns_daemon/src/system/uninstall_marker.dart';
import 'package:verroudns_daemon/src/system/windows/windows_api.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';
import 'package:verroudns_daemon/src/system/windows/winsw.dart';
import 'package:verroudns_daemon/src/update/update_manager.dart';

/// Cross guardian (PLAN §5.4, decision 009 §4): the guardian watches the
/// engine service and the engine watches the guardian, every 5 s. A stopped
/// service is started; a missing one is reinstalled from the spare copy in
/// `bin\` of the data folder, then started.
///
/// Since decision 015 (F7, F14) it also puts back what an administrator can
/// change without stopping the service: its registry configuration (start
/// type, program, account), the XML of WinSW, and replaced binaries.
///
/// Nothing is done during an uninstallation ([uninstallInProgress]).
final class ServiceGuard {
  ServiceGuard({
    required this.services,
    required this.commands,
    required this.layout,
    this.registry,
    this.verifyWinsw = isTrustedWinsw,
    this.hashFile = sha256Of,
    this.now = _systemNow,
    void Function(String message)? log,
  }) : _log = log ?? ((_) {});

  final ServiceControl services;
  final CommandRunner commands;
  final WindowsLayout layout;

  /// Reads and repairs the service keys; `null` skips that check.
  final RegistryAccess? registry;

  /// Checks the WinSW binary (its SHA-256; replaceable in tests).
  final Future<bool> Function(File file) verifyWinsw;

  /// SHA-256 of a file, `null` when it cannot be read (replaceable in
  /// tests).
  final Future<String?> Function(File file) hashFile;

  /// System time, compared with the date of the `uninstalling` file.
  final DateTime Function() now;
  static DateTime _systemNow() => const RealSystemClock().now();
  final void Function(String message) _log;

  static const interval = Duration(seconds: 5);

  /// Files are compared once every this many checks (about one minute):
  /// hashing the binary every 5 s would be wasteful.
  static const filesEvery = 12;

  /// `Start` value of an automatic service.
  static const autoStart = 2;

  /// Registry key of the service [name].
  static String serviceKey(String name) =>
      r'SYSTEM\CurrentControlSet\Services\' + name;

  int _checks = 0;

  /// One check of [target]. Never throws: failures are logged and retried
  /// at the next check.
  Future<void> check(VerrouService target) async {
    if (uninstallInProgress(layout.dataPaths, now: now(), log: _log)) return;
    final name = target.nameIn(layout);
    try {
      final state = services.query(name);
      if (state == null) {
        _log('Gardien : service $name absent, réinstallation.');
        await reinstall(target);
        services.start(name);
        _log('Gardien : service $name réinstallé et démarré.');
        return;
      }
      repairConfiguration(target);
      if (_checks++ % filesEvery == 0) await repairFiles(target);
      if (state == ServiceState.stopped) {
        services.start(name);
        _log('Gardien : service $name arrêté, redémarré.');
      }
    } on Object catch (e) {
      _log('Gardien : $name : $e');
    }
  }

  /// Puts back the registry values that decide whether and how the service
  /// starts at the next boot: `Start=4` (disabled) then a reboot would
  /// otherwise stop both services for good (decision 015, F7). SYSTEM may
  /// write them, the Administrators may not (key ACL set by `install`).
  void repairConfiguration(VerrouService target) {
    final registry = this.registry;
    if (registry == null) return;
    final name = target.nameIn(layout);
    final key = serviceKey(name);
    final fixed = <String>[];

    final start = registry.read(key, 'Start');
    if (start != autoStart) {
      registry.writeDword(key, 'Start', autoStart);
      fixed.add('Start $start → $autoStart');
    }
    final program = layout.wrapperExe(name);
    final image = registry.read(key, 'ImagePath');
    if (image is! String || !_samePath(image, program)) {
      registry.writeString(key, 'ImagePath', '"$program"');
      fixed.add('ImagePath');
    }
    final account = registry.read(key, 'ObjectName');
    if (account is! String || account.toLowerCase() != 'localsystem') {
      registry.writeString(key, 'ObjectName', 'LocalSystem');
      fixed.add('ObjectName $account → LocalSystem');
    }
    if (fixed.isNotEmpty) {
      _log(
        'Gardien : configuration du service $name remise '
        '(${fixed.join(', ')}).',
      );
    }
  }

  /// Puts back the files of [target] that are missing or differ from the
  /// spare copies (folder `bin\`, SYSTEM's alone): the binary, the WinSW
  /// wrapper and its XML (decision 015, F14). A replaced file is renamed
  /// aside first, which Windows allows even while it runs; the service
  /// uses the good one at its next start.
  Future<void> repairFiles(VerrouService target) async {
    final name = target.nameIn(layout);
    final spare = layout.dataPaths.bin.path;
    final spareExe = File('$spare\\${layout.executableName}');
    // Not during an update: it rewrites the spare copy then the binary,
    // and the update watch puts the previous version back if needed.
    final updating = UpdatePaths(layout.dataPaths).pending.existsSync();
    final spareHash = updating ? null : await hashFile(spareExe);
    if (spareHash != null) {
      final installed = File(layout.installedExecutable);
      if (await hashFile(installed) != spareHash) {
        await _replace(installed, spareExe);
      }
    }
    final wrapper = File(layout.wrapperExe(name));
    if (!await verifyWinsw(wrapper)) {
      final spareWinsw = File('$spare\\${WindowsLayout.winswFileName}');
      if (await verifyWinsw(spareWinsw)) await _replace(wrapper, spareWinsw);
    }
    final xml = File(layout.wrapperXml(name));
    final wanted = winswXml(target, layout);
    if (!fileMatchesUtf8(xml, wanted)) {
      await xml.parent.create(recursive: true);
      await xml.writeAsString(wanted, flush: true);
      _log('Gardien : configuration WinSW remise : ${xml.path}');
    }
  }

  /// Puts back the missing files from `bin\`, registers the service with
  /// WinSW and applies the SDDL (decision 007).
  Future<void> reinstall(VerrouService target) async {
    final name = target.nameIn(layout);
    final spare = layout.dataPaths.bin.path;
    await _restoreFile(
      '$spare\\${layout.executableName}',
      layout.installedExecutable,
    );
    final winsw = File('$spare\\${WindowsLayout.winswFileName}');
    if (!await verifyWinsw(winsw)) {
      throw StateError('copie de secours de WinSW absente ou modifiée');
    }
    await _restoreFile(winsw.path, layout.wrapperExe(name));
    final xml = File(layout.wrapperXml(name));
    await xml.parent.create(recursive: true);
    await xml.writeAsString(winswXml(target, layout), flush: true);
    await _run(layout.wrapperExe(name), ['install']);
    final acl = await commands.run(
      'powershell.exe',
      serviceKeyAclArguments(name),
    );
    if (!acl.ok) _log('Gardien : clé de registre de $name non protégée : $acl');
    await _run('sc.exe', ['sdset', name, kServiceSddl]);
  }

  Future<void> _replace(File target, File source) async {
    if (target.existsSync()) {
      final stamp = DateTime.now().toUtc().millisecondsSinceEpoch;
      await target.rename('${target.path}.replaced-$stamp');
    }
    await target.parent.create(recursive: true);
    await source.copy(target.path);
    _log(
      'Gardien : fichier remplacé ou absent, remis en place : '
      '${target.path}',
    );
  }

  Future<void> _restoreFile(String from, String to) async {
    final target = File(to);
    if (target.existsSync()) return;
    final source = File(from);
    if (!source.existsSync()) {
      throw StateError('copie de secours absente : $from');
    }
    await target.parent.create(recursive: true);
    await source.copy(to);
    _log('Gardien : fichier remis en place : $to');
  }

  Future<void> _run(String executable, List<String> arguments) async {
    final result = await commands.run(executable, arguments);
    if (!result.ok) {
      throw StateError('$executable ${arguments.join(' ')} : $result');
    }
  }

  static bool _samePath(String image, String program) {
    var path = image.trim();
    if (path.length >= 2 && path.startsWith('"') && path.endsWith('"')) {
      path = path.substring(1, path.length - 1);
    }
    return path.toLowerCase() == program.toLowerCase();
  }
}
