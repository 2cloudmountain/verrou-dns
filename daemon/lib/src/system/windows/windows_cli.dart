import 'dart:async';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_source.dart';
import 'package:verroudns_daemon/src/cli/api_client.dart';
import 'package:verroudns_daemon/src/cli/cli_format.dart';
import 'package:verroudns_daemon/src/storage/client_token.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/orphan_restore.dart';
import 'package:verroudns_daemon/src/system/protected_domains.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';
import 'package:verroudns_daemon/src/system/uninstall_marker.dart';
import 'package:verroudns_daemon/src/system/windows/ip_helper.dart';
import 'package:verroudns_daemon/src/system/windows/registry.dart';
import 'package:verroudns_daemon/src/system/windows/service_guard.dart';
import 'package:verroudns_daemon/src/system/windows/service_manager.dart';
import 'package:verroudns_daemon/src/system/windows/windows_host.dart';
import 'package:verroudns_daemon/src/system/windows/windows_installer.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';
import 'package:verroudns_daemon/src/system/windows/windows_system_adapter.dart';
import 'package:verroudns_daemon/src/system/windows/windows_uninstaller.dart';
import 'package:verroudns_daemon/src/system/windows/winsw.dart';
import 'package:verroudns_daemon/src/update/release_installer.dart';
import 'package:verroudns_daemon/src/update/update_manager.dart';

// `install`, `uninstall` and `guardian` on Windows (decision 009 §4–§6).
// Run by the owner (admin) or by WinSW, never by the automated tests.

/// Builds the real Windows system adapter for [layout].
WindowsSystemAdapter realWindowsAdapter(
  WindowsLayout layout, {
  CommandRunner? commands,
}) => WindowsSystemAdapter(
  network: Win32NetworkDns(),
  registry: Win32Registry(),
  commands: commands ?? ProcessCommandRunner(),
  dnsBackup: layout.dataPaths.dnsBackup,
  hosts: HostsFile.system(backup: layout.dataPaths.hostsBackup),
  rulePrefixName: layout.baseName,
);

/// `verroudns install`.
Future<int> windowsInstall({
  required StringSink out,
  required StringSink err,
}) async {
  final layout = WindowsLayout.fromEnvironment();
  final commands = ProcessCommandRunner(echo: (c) => out.writeln('  > $c'));
  final installer = WindowsInstaller(
    layout: layout,
    environment: InstallEnvironment(
      isAdmin: isElevated,
      sourceExecutable: File(Platform.resolvedExecutable),
      port53Occupant: () => port53Occupant(ProcessCommandRunner()),
      downloadBypassList: downloadBypassListForInstall,
    ),
    services: Win32ServiceControl(),
    commands: commands,
    adapter: realWindowsAdapter(layout, commands: commands),
    out: out,
    killSwitch: kVerrouDev ? KillSwitch.forPlatform().file : null,
  );
  out.writeln('Installation de ${layout.baseName} ($kBuildModeLabel)…');
  try {
    await installer.install();
  } on InstallRefused catch (e) {
    err.writeln('Installation refusée, rien n’a été modifié :');
    for (final reason in e.reasons) {
      err.writeln('  - $reason');
    }
    return 1;
  } on Object catch (e) {
    err.writeln('Installation en échec (défaite ci-dessus) : $e');
    return 1;
  }
  out.writeln('\nServices démarrés. Attente de l’API du moteur…');
  final status = await _waitForApi(layout, const Duration(seconds: 30));
  if (status == null) {
    err.writeln(
      'Le moteur ne répond pas encore : voir ${layout.dataPaths.logs.path}.',
    );
    return 1;
  }
  out
    ..writeln(formatStatus(status))
    ..writeln()
    ..writeln('Installé. Créer les blocs dans l’application.');
  if (kVerrouDev) {
    out.writeln(
      'Mode dev : coupe-circuit = créer le fichier '
      '${KillSwitch.forPlatform().file.path}.',
    );
  }
  return 0;
}

/// `verroudns uninstall [--force]`: asks the engine (SYSTEM) to uninstall
/// itself, waits for both services to go, then removes the leftovers.
Future<int> windowsUninstall({
  required bool force,
  required StringSink out,
  required StringSink err,
}) async {
  final layout = WindowsLayout.fromEnvironment();
  if (!isElevated()) {
    err.writeln(
      'Droits administrateur nécessaires (terminal « Exécuter en tant '
      'qu’administrateur »).',
    );
    return 1;
  }
  final services = Win32ServiceControl();
  final installed =
      services.query(layout.engineService) != null ||
      services.query(layout.guardianService) != null;
  if (installed) {
    final token = readClientToken(layout.dataPaths.clientToken);
    if (token == null) {
      err.writeln('Jeton client illisible : le moteur ne peut pas être joint.');
      _printEmergency(err, layout);
      return 1;
    }
    // Readable by the administrators only (decision 015, F5).
    final adminToken = readClientToken(layout.dataPaths.adminToken);
    if (adminToken == null) {
      err.writeln(
        'Jeton administrateur illisible '
        '(${layout.dataPaths.adminToken.path}) : le moteur refusera la '
        'désinstallation.',
      );
      _printEmergency(err, layout);
      return 1;
    }
    final client = ApiClient(port: kApiPort, token: token);
    try {
      await client.uninstall(adminToken: adminToken, force: force);
    } on ApiException catch (e) {
      err.writeln('Refusé [${e.error.code}] : ${e.error.message}');
      if (e.statusCode == 0) _printEmergency(err, layout);
      return 1;
    } finally {
      client.close();
    }
    out.writeln('Désinstallation acceptée par le moteur. Attente…');
    final gone = await _waitServicesGone(
      services,
      layout,
      const Duration(seconds: 90),
    );
    if (!gone) {
      err.writeln(
        'Les services sont toujours là après 90 s : voir les journaux dans '
        '${layout.dataPaths.logs.path}.',
      );
      _printEmergency(err, layout);
      return 1;
    }
  } else {
    out.writeln('Aucun service VerrouDNS : restauration, puis nettoyage.');
    final restored = await restoreWithoutEngine(
      system: realWindowsAdapter(layout),
      dataDir: layout.dataPaths.directory,
      log: out.writeln,
    );
    if (!restored) {
      err.writeln('Données gardées dans ${layout.dataDir}.');
      _printEmergency(err, layout);
      return 1;
    }
  }
  _printReport(out, layout);
  await _removeLeftovers(out, layout);
  out.writeln('Désinstallation terminée.');
  return 0;
}

/// `verroudns guardian`, run by its WinSW service: restarts or reinstalls
/// the engine service every 5 s (decision 009 §4).
Future<int> windowsGuardian({required StringSink out}) async {
  final layout = WindowsLayout.fromEnvironment();
  void log(String message) =>
      out.writeln('${formatInstant(const RealSystemClock().now())}  $message');
  final guard = ServiceGuard(
    services: Win32ServiceControl(),
    commands: ProcessCommandRunner(),
    layout: layout,
    registry: Win32Registry(),
    log: log,
  );
  final services = Win32ServiceControl();
  final watch = UpdateWatch(
    paths: UpdatePaths(layout.dataPaths),
    installer: WindowsReleaseInstaller(layout: layout, services: services),
    wallClock: const RealSystemClock().now,
  );
  log('Gardien ${layout.guardianService} démarré ($kBuildModeLabel).');
  final stop = Completer<void>();
  final sigint = ProcessSignal.sigint.watch().listen((_) {
    if (!stop.isCompleted) stop.complete();
  });
  var busy = false;
  Future<void> tick() async {
    if (busy) return;
    busy = true;
    try {
      await guard.check(VerrouService.engine);
      if (!uninstallInProgress(
        layout.dataPaths,
        now: const RealSystemClock().now(),
      )) {
        await watch.check(log);
      }
    } finally {
      busy = false;
    }
  }

  await tick();
  final timer = Timer.periodic(ServiceGuard.interval, (_) => unawaited(tick()));
  await stop.future;
  timer.cancel();
  await sigint.cancel();
  log('Gardien arrêté.');
  return 0;
}

Future<EngineStatus?> _waitForApi(WindowsLayout layout, Duration max) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < max) {
    final token = readClientToken(layout.dataPaths.clientToken);
    if (token != null) {
      final client = ApiClient(
        port: kApiPort,
        token: token,
        timeout: const Duration(seconds: 3),
      );
      try {
        return await client.status();
      } on ApiException {
        // Not up yet.
      } finally {
        client.close();
      }
    }
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  return null;
}

Future<bool> _waitServicesGone(
  Win32ServiceControl services,
  WindowsLayout layout,
  Duration max,
) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < max) {
    if (services.query(layout.engineService) == null &&
        services.query(layout.guardianService) == null) {
      return true;
    }
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  return false;
}

void _printReport(StringSink out, WindowsLayout layout) {
  final archives = <Directory>[];
  final root = Directory(layout.programData);
  final prefix = '${layout.baseName}-archive-'.toLowerCase();
  try {
    for (final entity in root.listSync()) {
      final name = entity.uri.pathSegments
          .where((s) => s.isNotEmpty)
          .last
          .toLowerCase();
      if (entity is Directory && name.startsWith(prefix)) archives.add(entity);
    }
  } on Object {
    return;
  }
  if (archives.isEmpty) return;
  archives.sort((a, b) => a.path.compareTo(b.path));
  final latest = archives.last;
  final report = File('${latest.path}\\$kUninstallReportName');
  out.writeln('Archive des données : ${latest.path}');
  if (report.existsSync()) {
    out
      ..writeln('--- Rapport du moteur ---')
      ..writeln(report.readAsStringSync().trim())
      ..writeln('-------------------------');
  }
}

Future<void> _removeLeftovers(StringSink out, WindowsLayout layout) async {
  final data = Directory(layout.dataDir);
  if (data.existsSync()) {
    try {
      await deleteDirectoryRetrying(data);
      out.writeln('Supprimé : ${data.path}');
    } on Object catch (e) {
      out.writeln('Non supprimé : ${data.path} ($e)');
    }
  }
  final install = Directory(layout.installDir);
  if (!install.existsSync()) return;
  final self = File(Platform.resolvedExecutable).absolute.path.toLowerCase();
  if (self.startsWith('${install.absolute.path.toLowerCase()}\\')) {
    for (final entity in install.listSync()) {
      if (entity.absolute.path.toLowerCase() == self) continue;
      try {
        entity.deleteSync(recursive: true);
      } on Object catch (e) {
        out.writeln('Non supprimé : ${entity.path} ($e)');
      }
    }
    out.writeln(
      'Ce binaire tourne depuis ${install.path} : supprimer ce dossier à la '
      'main une fois la commande terminée.',
    );
    return;
  }
  try {
    await deleteDirectoryRetrying(install);
    out.writeln('Supprimé : ${install.path}');
  } on Object catch (e) {
    out.writeln('Non supprimé : ${install.path} ($e)');
  }
}

/// Deletes [dir], trying again for up to [max]: right after the services
/// are gone, their processes may still hold the binaries open for a moment
/// ("Access is denied", CI on 2026-12-17).
Future<void> deleteDirectoryRetrying(
  Directory dir, {
  Duration max = const Duration(seconds: 15),
  Duration interval = const Duration(milliseconds: 500),
}) async {
  final watch = Stopwatch()..start();
  while (true) {
    try {
      await dir.delete(recursive: true);
      return;
    } on FileSystemException {
      if (!dir.existsSync()) return;
      if (watch.elapsed >= max) rethrow;
      await Future<void>.delayed(interval);
    }
  }
}

/// What the emergency SYSTEM task runs: suspends the cross guardian with
/// the `uninstalling` file, then stops the guardian and the engine.
String emergencyStopCommand(WindowsLayout layout) =>
    'cmd.exe /c type nul > ${layout.dataPaths.uninstalling.path} '
    '& sc.exe stop ${layout.guardianService} '
    '& sc.exe stop ${layout.engineService}';

void _printEmergency(StringSink err, WindowsLayout layout) {
  err
    ..writeln()
    ..writeln('Procédure de secours (décision 007), en administrateur :');
  if (kVerrouDev) {
    err.writeln(
      '  - dev : créer le fichier ${KillSwitch.forPlatform().file.path} '
      '(le moteur se désinstalle tout seul) ;',
    );
  }
  // One task: the `uninstalling` file first, or each service restarts the
  // other within 5 s (cross guardian).
  err
    ..writeln(
      '  - schtasks /create /ru SYSTEM /sc once /st 00:00 /f '
      '/tn VerrouDNS-secours /tr "${emergencyStopCommand(layout)}"',
    )
    ..writeln('    schtasks /run /tn VerrouDNS-secours')
    ..writeln(
      '  - puis remettre le DNS des cartes en automatique et supprimer les '
      'règles ${layout.firewallRulePrefix}* du pare-feu.',
    );
}
