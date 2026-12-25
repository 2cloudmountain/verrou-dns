import 'dart:async';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_source.dart';
import 'package:verroudns_daemon/src/cli/api_client.dart';
import 'package:verroudns_daemon/src/cli/cli_format.dart';
import 'package:verroudns_daemon/src/storage/client_token.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/install_refused.dart';
import 'package:verroudns_daemon/src/system/macos/launchd.dart';
import 'package:verroudns_daemon/src/system/macos/macos_host.dart';
import 'package:verroudns_daemon/src/system/macos/macos_installer.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/macos/macos_system_adapter.dart';
import 'package:verroudns_daemon/src/system/macos/macos_tools.dart';
import 'package:verroudns_daemon/src/system/macos/macos_uninstaller.dart';
import 'package:verroudns_daemon/src/system/open_file_limit.dart';
import 'package:verroudns_daemon/src/system/orphan_restore.dart';
import 'package:verroudns_daemon/src/system/protected_domains.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';
import 'package:verroudns_daemon/src/system/uninstall_marker.dart';
import 'package:verroudns_daemon/src/update/release_installer.dart';
import 'package:verroudns_daemon/src/update/update_manager.dart';

// `install`, `uninstall` and `guardian` on macOS (decision 011 §5–§7). Run
// by the owner (sudo) or by launchd, never by the automated tests.

/// Builds the real macOS system adapter for [layout].
MacSystemAdapter realMacAdapter(
  MacLayout layout, {
  CommandRunner? commands,
  void Function(String message)? log,
}) {
  final runner = commands ?? ProcessCommandRunner();
  final paths = layout.dataPaths;
  return MacSystemAdapter(
    network: NetworkSetup(runner),
    store: DynamicStore(runner),
    filter: PacketFilter(runner, anchor: layout.pfAnchor),
    firefox: FirefoxPolicy(runner),
    dnsBackup: paths.dnsBackup,
    scutilBackup: paths.scutilBackup,
    pfToken: paths.pfToken,
    hosts: HostsFile(file: layout.hostsFile, backup: paths.hostsBackup),
    resolverDirectory: layout.resolverDirectory,
    log: log,
  );
}

/// The uninstaller the engine runs (decision 011 §7).
MacUninstaller realMacUninstaller(
  MacLayout layout,
  SystemAdapter system,
  DateTime Function() now,
) => MacUninstaller(
  system: system,
  launchd: LaunchdControl(ProcessCommandRunner()),
  layout: layout,
  now: now,
  startDetached: (executable, arguments) async {
    await Process.start(executable, arguments, mode: ProcessStartMode.detached);
  },
);

/// `sudo verroudns-dev install`.
Future<int> macInstall({
  required StringSink out,
  required StringSink err,
}) async {
  final layout = MacLayout();
  if (!isRoot()) {
    err.writeln(
      'Installation refusée, rien n’a été modifié : droits root nécessaires '
      '(lancer avec « sudo »).',
    );
    return 1;
  }
  // Files created by the installer are root's alone, unless given a mode.
  restrictUmask();
  final commands = ProcessCommandRunner(echo: (c) => out.writeln('  > $c'));
  final quiet = ProcessCommandRunner();
  final installer = MacInstaller(
    layout: layout,
    environment: MacInstallEnvironment(
      isRoot: isRoot,
      sourceExecutable: File(Platform.resolvedExecutable),
      port53Occupant: () => macPort53Occupant(quiet),
      nextDnsLeftovers: () => nextDnsLeftovers(quiet),
      downloadBypassList: downloadBypassListForInstall,
    ),
    launchd: LaunchdControl(commands),
    commands: commands,
    adapter: realMacAdapter(layout, commands: commands),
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
      'Le moteur ne répond pas encore : voir ${layout.dataPaths.logs.path} '
      '(sudo).',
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

/// `sudo verroudns-dev uninstall [--force]`: asks the engine (root) to
/// uninstall itself, waits for both jobs to go, then removes the leftovers.
Future<int> macUninstall({
  required bool force,
  required StringSink out,
  required StringSink err,
}) async {
  final layout = MacLayout();
  if (!isRoot()) {
    err.writeln('Droits root nécessaires : lancer avec « sudo ».');
    return 1;
  }
  final launchd = LaunchdControl(ProcessCommandRunner());
  final installed = await _anyJob(launchd, layout);
  if (installed) {
    final token = readClientToken(layout.dataPaths.clientToken);
    if (token == null) {
      err.writeln('Jeton client illisible : le moteur ne peut pas être joint.');
      _printEmergency(err, layout);
      return 1;
    }
    // Readable by root only (decision 015, F5).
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
    final gone = await _waitJobsGone(
      launchd,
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
      system: realMacAdapter(layout, log: out.writeln),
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

/// `verroudns-dev guardian`, run by launchd: repairs the engine job every
/// 5 s (decision 011 §5).
Future<int> macGuardian({required StringSink out}) async {
  restrictUmask();
  raiseOpenFileLimit();
  final layout = MacLayout();
  void log(String message) =>
      out.writeln('${formatInstant(const RealSystemClock().now())}  $message');
  final commands = ProcessCommandRunner();
  final guard = LaunchdGuard(
    launchd: LaunchdControl(commands),
    commands: commands,
    layout: layout,
    log: log,
  );
  final watch = UpdateWatch(
    paths: UpdatePaths(layout.dataPaths),
    installer: MacReleaseInstaller(layout: layout, commands: commands),
    wallClock: const RealSystemClock().now,
  );
  log(
    'Gardien ${layout.label(LaunchdJob.guardian)} démarré '
    '($kBuildModeLabel).',
  );
  final stop = Completer<void>();
  final signals = [
    for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm])
      signal.watch().listen((_) {
        if (!stop.isCompleted) stop.complete();
      }),
  ];
  var busy = false;
  Future<void> tick() async {
    if (busy) return;
    busy = true;
    try {
      await guard.check(LaunchdJob.engine);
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
  final timer = Timer.periodic(LaunchdGuard.interval, (_) => unawaited(tick()));
  await stop.future;
  timer.cancel();
  for (final s in signals) {
    await s.cancel();
  }
  log('Gardien arrêté.');
  return 0;
}

Future<bool> _anyJob(LaunchdControl launchd, MacLayout layout) async {
  for (final job in LaunchdJob.values) {
    if (await launchd.state(layout.label(job)) != JobState.absent) return true;
  }
  return false;
}

Future<EngineStatus?> _waitForApi(MacLayout layout, Duration max) async {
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

Future<bool> _waitJobsGone(
  LaunchdControl launchd,
  MacLayout layout,
  Duration max,
) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < max) {
    if (!await _anyJob(launchd, layout)) return true;
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  return false;
}

void _printReport(StringSink out, MacLayout layout) {
  final archives = <Directory>[];
  final parent = Directory(layout.dataDir).parent;
  final prefix = '${layout.baseName}-archive-';
  try {
    for (final entity in parent.listSync()) {
      if (entity is Directory &&
          entity.uri.pathSegments
              .where((s) => s.isNotEmpty)
              .last
              .startsWith(prefix)) {
        archives.add(entity);
      }
    }
  } on Object {
    return;
  }
  if (archives.isEmpty) return;
  archives.sort((a, b) => a.path.compareTo(b.path));
  final latest = archives.last;
  final report = File('${latest.path}/$kMacUninstallReportName');
  out.writeln('Archive des données : ${latest.path}');
  if (report.existsSync()) {
    out
      ..writeln('--- Rapport du moteur ---')
      ..writeln(report.readAsStringSync().trim())
      ..writeln('-------------------------');
  }
}

Future<void> _removeLeftovers(StringSink out, MacLayout layout) async {
  for (final job in LaunchdJob.values) {
    await _remove(out, layout.plistPath(job));
  }
  await _remove(out, layout.commandLink);
  await _remove(out, layout.installedExecutable);
  await _remove(out, layout.dataDir);
  await _remove(out, layout.stateCopyDir);
}

Future<void> _remove(StringSink out, String path) async {
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return;
  try {
    await switch (type) {
      FileSystemEntityType.directory => Directory(path).delete(recursive: true),
      FileSystemEntityType.link => Link(path).delete(),
      _ => File(path).delete(),
    };
    out.writeln('Supprimé : $path');
  } on Object catch (e) {
    out.writeln('Non supprimé : $path ($e)');
  }
}

/// The emergency procedure (decision 011 §7), as root. The `uninstalling`
/// file comes first, or each job reloads the other within 5 s.
List<String> macEmergencyCommands(MacLayout layout) {
  final files = [
    for (final job in LaunchdJob.values) layout.plistPath(job),
    layout.installedExecutable,
    layout.commandLink,
  ];
  return [
    'sudo touch "${layout.dataPaths.uninstalling.path}"',
    'sudo launchctl bootout system/${layout.label(LaunchdJob.guardian)}',
    'sudo launchctl bootout system/${layout.label(LaunchdJob.engine)}',
    'sudo pfctl -a ${layout.pfAnchor} -F all',
    'networksetup -listallnetworkservices   (puis, pour chaque service :)',
    'sudo networksetup -setdnsservers "<service>" Empty',
    'sudo rm -f ${files.join(' ')}',
    'sudo rm -rf "${layout.dataDir}" "${layout.stateCopyDir}"',
  ];
}

void _printEmergency(StringSink err, MacLayout layout) {
  err
    ..writeln()
    ..writeln('Procédure de secours (décision 011 §7) :');
  if (kVerrouDev) {
    err.writeln(
      '  - dev : créer le fichier ${KillSwitch.forPlatform().file.path} '
      '(le moteur se désinstalle tout seul) ;',
    );
  }
  for (final command in macEmergencyCommands(layout)) {
    err.writeln('  $command');
  }
}
