import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_source.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_store.dart';
import 'package:verroudns_daemon/src/storage/client_token.dart';
import 'package:verroudns_daemon/src/storage/state_store.dart';
import 'package:verroudns_daemon/src/system/install_refused.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';
import 'package:verroudns_daemon/src/system/windows/windows_api.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';
import 'package:verroudns_daemon/src/system/windows/windows_system_adapter.dart';
import 'package:verroudns_daemon/src/system/windows/windows_uninstaller.dart';
import 'package:verroudns_daemon/src/system/windows/winsw.dart';

export 'package:verroudns_daemon/src/system/install_refused.dart';

/// SID of `NT AUTHORITY\SYSTEM`.
const String kSystemSid = '*S-1-5-18';

/// SID of `BUILTIN\Users`.
const String kUsersSid = '*S-1-5-32-545';

/// What `install` needs from the machine (injectable for tests).
final class InstallEnvironment {
  InstallEnvironment({
    required this.isAdmin,
    required this.sourceExecutable,
    required this.port53Occupant,
    required this.downloadBypassList,
    this.verifyWinsw = isTrustedWinsw,
  });

  final bool Function() isAdmin;

  /// The running `verroudns.exe` (copied to Program Files).
  final File sourceExecutable;

  /// `null` when 53 is free on `127.0.0.1` and `::1`, else who holds it.
  final Future<String?> Function() port53Occupant;

  /// Downloads the anti-bypass list; throws when it cannot be used.
  final Future<BypassList> Function() downloadBypassList;
  final Future<bool> Function(File file) verifyWinsw;

  /// `WinSW-x64.exe` next to [sourceExecutable].
  File get winsw =>
      File('${sourceExecutable.parent.path}\\${WindowsLayout.winswFileName}');
}

/// `verroudns install` on Windows (decision 009 §5), run as admin by the
/// owner. Every command is printed; on failure the steps already done are
/// undone, in reverse order.
final class WindowsInstaller {
  WindowsInstaller({
    required this.layout,
    required this.environment,
    required this.services,
    required this.commands,
    required this.adapter,
    required this.out,
    Random? random,
    this.killSwitch,
    this.systemDeleteTimeout = const Duration(seconds: 30),
  }) : _random = random ?? Random.secure();

  final WindowsLayout layout;
  final InstallEnvironment environment;
  final ServiceControl services;

  /// Must print each command (see `ProcessCommandRunner.echo`).
  final CommandRunner commands;
  final WindowsSystemAdapter adapter;
  final StringSink out;

  /// Development kill switch file, `null` in final builds.
  final File? killSwitch;

  /// How long the rollback waits for SYSTEM to delete the data folder.
  final Duration systemDeleteTimeout;
  final Random _random;

  /// The data folder belongs to SYSTEM alone (or may, after a failure
  /// halfway through its lock-down).
  bool _dataDirLocked = false;

  /// Checks every prerequisite; throws [InstallRefused] with all failures.
  /// Returns the anti-bypass list, downloaded last: without it, nothing is
  /// installed (decision 024, D12).
  Future<BypassList> checkPrerequisites() async {
    final reasons = <String>[];
    if (!environment.isAdmin()) {
      reasons.add(
        'Droits administrateur nécessaires : lancer la commande depuis un '
        'terminal « Exécuter en tant qu’administrateur ».',
      );
    }
    final exe = environment.sourceExecutable;
    if (!exe.path.toLowerCase().endsWith('.exe') ||
        exe.uri.pathSegments.last.toLowerCase().startsWith('dart')) {
      reasons.add(
        r'Lancer le binaire compilé (build\verroudns-dev.exe), pas '
        '« dart run ».',
      );
    }
    if (services.query('NextDNSService') != null) {
      reasons.add(
        'L’application NextDNS est installée (service NextDNSService) : la '
        'désinstaller d’abord (décision 008).',
      );
    }
    for (final name in [layout.engineService, layout.guardianService]) {
      if (services.query(name) != null) {
        reasons.add('Le service $name existe déjà : VerrouDNS est installé.');
      }
    }
    for (final dir in [layout.installDir, layout.dataDir]) {
      if (Directory(dir).existsSync()) {
        reasons.add('Le dossier $dir existe déjà (installation précédente ?).');
      }
    }
    final ks = killSwitch;
    if (ks != null && ks.existsSync()) {
      reasons.add(
        'Le coupe-circuit ${ks.path} est présent : le supprimer d’abord, '
        'sinon le moteur se désinstallerait aussitôt.',
      );
    }
    if (!await environment.verifyWinsw(environment.winsw)) {
      reasons.add(
        '${environment.winsw.path} absent ou différent de WinSW v2.12.0 '
        '(empreinte SHA-256, décision 007).',
      );
    }
    final occupant = await environment.port53Occupant();
    if (occupant != null) {
      reasons.add('Le port 53 est déjà pris sur la boucle locale : $occupant');
    }
    if (reasons.isNotEmpty) throw InstallRefused(reasons);
    try {
      return await environment.downloadBypassList();
    } on Object catch (e) {
      final reason = switch (e) {
        BypassListDownloadException(:final message) ||
        BypassListRefusedException(:final message) => message,
        _ => '$e',
      };
      final refusal =
          'Liste anti-contournement impossible à télécharger : $reason. '
          'Vérifier la connexion à Internet, puis relancer.';
      throw InstallRefused([refusal]);
    }
  }

  /// Installs and starts both services. Throws [InstallRefused] before any
  /// change, or rethrows the failure of a step after undoing the others.
  Future<void> install() async {
    final bypassList = await checkPrerequisites();
    final undo = <(String, Future<void> Function())>[];
    final paths = layout.dataPaths;
    try {
      _step('1/7 Dossier de données ${layout.dataDir}');
      await paths.directory.create(recursive: true);
      undo
        ..add(('dossier de données', _removeDataDir))
        // Written by the engine once started, as SYSTEM. One left by an
        // older installation is replaced then.
        ..add(('copie de l’état', () => _deleteAsSystem(layout.stateCopyDir)));
      // The first state, written here and not by the engine: a started
      // engine that finds none knows they were deleted (decision 015, F3).
      await StateStore(paths).save(EngineState.initial());

      _step('2/7 Sauvegarde du DNS de chaque carte (dns-backup.json)');
      final backup = await adapter.backupDns();
      for (final MapEntry(:value) in backup.entries) {
        out.writeln(
          '    ${value.name} : IPv4 ${_dns(value.ipv4)}, '
          'IPv6 ${value.ipv6 == null ? '-' : _dns(value.ipv6!)}',
        );
      }

      _step('3/7 Liste anti-contournement (bypass-list.json)');
      await BypassListStore(paths.bypassList).save(bypassList);
      out.writeln('    ${bypassList.domains.length} domaines');

      _step('4/7 Binaires dans ${layout.installDir} (et copie de secours)');
      undo.add(('binaires', () => _deleteDir(layout.installDir)));
      await _copyBinaries();

      _step('5/7 Jeton client, journaux et droits du dossier de données');
      final token = paths.clientToken;
      if (token.existsSync()) token.deleteSync();
      loadOrCreateClientToken(token, _random);
      final adminToken = paths.adminToken;
      if (adminToken.existsSync()) adminToken.deleteSync();
      loadOrCreateClientToken(adminToken, _random);
      await paths.logs.create(recursive: true);
      // The Users' explicit grants come first: once the folder is SYSTEM's
      // alone, the Administrators can no longer change its ACLs. Explicit
      // entries survive the inheritance change below.
      await _run('icacls.exe', [token.path, '/grant', '$kUsersSid:R', '/Q']);
      // Not the Users: `uninstall` is for the administrators (decision 015,
      // F5).
      await _run('icacls.exe', [
        adminToken.path,
        '/grant',
        '$kAdministratorsSid:R',
        '/Q',
      ]);
      await _run('icacls.exe', [
        paths.logs.path,
        '/grant',
        '$kUsersSid:(OI)(CI)RX',
        '/Q',
      ]);
      // Set before the lock-down: a failure halfway through it may already
      // have taken the folder from the Administrators, who can then no
      // longer take it back (`icacls /setowner` does not force). SYSTEM
      // deletes it instead.
      _dataDirLocked = true;
      await _run('icacls.exe', [
        layout.dataDir,
        '/inheritance:r',
        '/grant:r',
        '$kSystemSid:(OI)(CI)F',
        '/Q',
      ]);
      await _run('icacls.exe', [
        layout.dataDir,
        '/setowner',
        kSystemSid,
        '/T',
        '/C',
        '/Q',
      ]);

      _step(
        '6/7 Services ${layout.engineService} et ${layout.guardianService}',
      );
      // Undone in reverse order: the services stop before the system is
      // restored, or the engine would enforce it again.
      undo.add(('réglages du système', _restoreSystem));
      for (final service in VerrouService.values) {
        final name = service.nameIn(layout);
        await _run(layout.wrapperExe(name), ['install']);
        undo.add(('service $name', () => _removeService(name)));
      }
      for (final service in VerrouService.values) {
        services.start(service.nameIn(layout));
      }

      _step('7/7 Protection des services (SDDL, décision 007)');
      for (final service in VerrouService.values) {
        // Before the SDDL, which leaves no way to undo the step. Not fatal:
        // the guardian also repairs the key (decision 015, F7).
        final name = service.nameIn(layout);
        final acl = await commands.run(
          'powershell.exe',
          serviceKeyAclArguments(name),
        );
        if (!acl.ok) {
          out.writeln(
            '    ATTENTION : clé de registre du service $name non protégée '
            '($acl). Le gardien remettra sa configuration.',
          );
        }
      }
      for (final service in VerrouService.values) {
        await _run('sc.exe', ['sdset', service.nameIn(layout), kServiceSddl]);
      }
    } on Object catch (e) {
      out
        ..writeln()
        ..writeln('ÉCHEC : $e')
        ..writeln('Retour en arrière…');
      for (final (what, action) in undo.reversed) {
        try {
          await action();
          out.writeln('    défait : $what');
        } on Object catch (u) {
          out.writeln('    IMPOSSIBLE de défaire « $what » : $u');
        }
      }
      rethrow;
    }
  }

  /// Name of the one-shot scheduled task that deletes a protected folder.
  String get cleanupTaskName => '${layout.baseName}-cleanup';

  Future<void> _removeDataDir() => _dataDirLocked
      ? _deleteAsSystem(layout.dataDir)
      : _deleteDir(layout.dataDir);

  /// Deletes the SYSTEM-only folder [path] through a one-shot scheduled task
  /// run as SYSTEM: an administrator can neither read the folder nor take
  /// it back with `icacls` (`takeown /R` would need a `/D` answer letter that
  /// depends on the language of Windows). Only when VerrouDNS no longer runs.
  Future<void> _deleteAsSystem(String path) async {
    final dir = Directory(path);
    if (!dir.existsSync()) return;
    if (path.contains(' ') || path.contains('"')) {
      // Quoting inside `/tr` is not reliable: never risk a wrong `rmdir`.
      throw FileSystemException(
        'suppression en SYSTEM impossible (espace dans le chemin)',
        path,
      );
    }
    final task = cleanupTaskName;
    await _run('schtasks.exe', [
      '/create',
      '/ru',
      'SYSTEM',
      '/sc',
      'once',
      '/st',
      '00:00',
      '/f',
      '/tn',
      task,
      '/tr',
      'cmd.exe /c rmdir /s /q $path',
    ]);
    try {
      await _run('schtasks.exe', ['/run', '/tn', task]);
      final waited = Stopwatch()..start();
      while (dir.existsSync() && waited.elapsed < systemDeleteTimeout) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    } finally {
      await commands.run('schtasks.exe', ['/delete', '/tn', task, '/f']);
    }
    if (dir.existsSync()) {
      throw FileSystemException(
        'dossier toujours présent après la suppression en SYSTEM',
        path,
      );
    }
  }

  Future<void> _copyBinaries() async {
    final exe = environment.sourceExecutable;
    final winsw = environment.winsw;
    final bin = layout.dataPaths.bin;
    await Directory(layout.installDir).create(recursive: true);
    await bin.create(recursive: true);
    await exe.copy(layout.installedExecutable);
    await exe.copy('${bin.path}\\${layout.executableName}');
    await winsw.copy('${bin.path}\\${WindowsLayout.winswFileName}');
    for (final service in VerrouService.values) {
      final name = service.nameIn(layout);
      await winsw.copy(layout.wrapperExe(name));
      await File(layout.wrapperXml(name))
          .writeAsString(winswXml(service, layout), flush: true);
    }
  }

  Future<void> _removeService(String name) async {
    if (services.query(name) == null) return;
    await commands.run(layout.wrapperExe(name), ['stop']);
    final result = await commands.run(layout.wrapperExe(name), ['uninstall']);
    if (services.query(name) != null) {
      throw StateError('le service est toujours là ($result)');
    }
  }

  Future<void> _restoreSystem() async {
    try {
      await adapter.restore();
    } on SystemAdapterException catch (e) {
      out.writeln('    restauration incomplète : $e');
    }
  }

  Future<void> _run(String executable, List<String> arguments) async {
    final result = await commands.run(executable, arguments);
    if (!result.ok) {
      throw StateError('${executable.split(r'\').last} : $result');
    }
  }

  void _step(String title) => out.writeln('\n== $title');

  static String _dns(String value) => value.isEmpty ? 'automatique' : value;

  static Future<void> _deleteDir(String path) async {
    final dir = Directory(path);
    if (dir.existsSync()) await dir.delete(recursive: true);
    // Never report a folder as removed while it is still there.
    if (dir.existsSync()) {
      throw FileSystemException('dossier toujours présent', path);
    }
  }
}
