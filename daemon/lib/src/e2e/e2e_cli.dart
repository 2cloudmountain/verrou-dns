import 'dart:io';

import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/local_filter_ops.dart';
import 'package:verroudns_daemon/src/e2e/local_filter_scenario.dart';
import 'package:verroudns_daemon/src/e2e/macos_bypass_scenario.dart';
import 'package:verroudns_daemon/src/e2e/macos_e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/macos_outage_scenario.dart';
import 'package:verroudns_daemon/src/e2e/macos_owner_scenario.dart';
import 'package:verroudns_daemon/src/e2e/macos_scenario.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';
import 'package:verroudns_daemon/src/e2e/windows_bypass_scenario.dart';
import 'package:verroudns_daemon/src/e2e/windows_e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/windows_scenario.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';

const String e2eUsageWindows = r'''
Utilisation (PowerShell administrateur, à la racine du dépôt) :
  .\build\verroudns-e2e.exe run [--reboot]
      Tout le scénario de la checklist (décision 012). Avec --reboot,
      s'arrête avant la phase E et demande de redémarrer.
  .\build\verroudns-e2e.exe bypass
      Campagne de contournement Windows (docs/checklists/bypass.md, section 2).
  .\build\verroudns-e2e.exe options
      Options de verrou (décision 020) : créneaux, gel, démarrages programmés.
  .\build\verroudns-e2e.exe filtrage
      Filtrage local (décision 024). GitHub Actions seulement.
  .\build\verroudns-e2e.exe resume
      Reprend après le redémarrage.
  .\build\verroudns-e2e.exe rescue
      Remet la machine en état (en SYSTEM), comme après un échec.

Rapport : build\e2e\<date-heure>\rapport.md (chemin du dernier dans
build\e2e\DERNIER.txt).''';

const String e2eUsageMac = '''
Utilisation (Terminal, à la racine du dépôt) :
  sudo ./build/verroudns-e2e run [--reboot]
      Tout le scénario de la checklist macOS (décision 012). Avec --reboot,
      s'arrête avant la phase E et demande de redémarrer.
  sudo ./build/verroudns-e2e bypass
      Campagne de contournement macOS (docs/checklists/bypass.md, section 3).
  sudo ./build/verroudns-e2e options
      Options de verrou (décision 020) : créneaux, gel, démarrages programmés.
  sudo ./build/verroudns-e2e filtrage
      Filtrage local (décision 024). GitHub Actions seulement.
  sudo ./build/verroudns-e2e coupure
      Serveurs DNS muets (panne du 2026-12-21, décision 023) : fuites, reprise.
  sudo ./build/verroudns-e2e proprio
      Essais guidés sur ton propre Mac : Surfshark, veille, Cold Turkey.
      Le script te dit quoi faire ; tout le reste est vérifié seul.
  sudo ./build/verroudns-e2e resume
      Reprend après le redémarrage.
  sudo ./build/verroudns-e2e rescue
      Remet le Mac en état (par la minuterie launchd), comme après un échec.

Rapport : build/e2e/<date-heure>/rapport.md (chemin du dernier dans
build/e2e/DERNIER.txt).''';

/// Entry point of `verroudns-e2e` (decision 012). Modifies the system: run
/// only by the owner (or by Claude on a disposable CI runner), never by the
/// automated tests (CLAUDE.md, rules 1, 3). [operatingSystem] is injectable for
/// tests.
Future<int> runE2eCli(
  List<String> args, {
  required StringSink out,
  String? operatingSystem,
}) async {
  final os = operatingSystem ?? Platform.operatingSystem;
  if (os == 'windows') return await _windows(args, out);
  if (os == 'macos') return await _mac(args, out);
  out.writeln('Windows et macOS seulement.');
  return E2eExit.refused;
}

/// The command, or `null` when [args] are not valid.
({String command, Set<String> options})? _parse(
  List<String> args,
  Set<String> internal,
) {
  final command = args.isEmpty ? null : args.first;
  final options = args.skip(1).toSet();
  final allowed = switch (command) {
    'run' => {'--reboot'},
    'bypass' ||
    'options' ||
    'filtrage' ||
    'coupure' ||
    'proprio' ||
    'resume' ||
    'rescue' => <String>{},
    final c? when internal.contains(c) => <String>{},
    _ => null,
  };
  if (allowed == null || !allowed.containsAll(options)) return null;
  return (command: command!, options: options);
}

/// `filtrage` changes routes or the firewall, which the rescue does not put
/// back: disposable machines only.
bool _refusedHere(String command, StringSink out) {
  if (command != 'filtrage' || Platform.environment['GITHUB_ACTIONS'] != null) {
    return false;
  }
  out.writeln('« filtrage » : seulement sur une machine GitHub Actions.');
  return true;
}

Future<int> _windows(List<String> args, StringSink out) async {
  final parsed = _parse(args, {'rescue-system'});
  if (parsed == null || const {'proprio', 'coupure'}.contains(parsed.command)) {
    out.writeln(e2eUsageWindows);
    return E2eExit.refused;
  }
  if (_refusedHere(parsed.command, out)) return E2eExit.refused;
  final layout = WindowsLayout(
    programFiles: WindowsLayout.fromEnvironment().programFiles,
    programData: WindowsLayout.fromEnvironment().programData,
    dev: true,
  );
  final self = File(Platform.resolvedExecutable);

  if (parsed.command == 'rescue-system') {
    // The task runs the copy in the work folder, next to its own binary.
    final host = WindowsE2eHost(
      layout: layout,
      devBinary: File('${self.parent.path}\\verroudns-dev.exe'),
      workDir: self.parent,
    );
    final result = await host.rescueAsSystem();
    out.writeln(result.report);
    return result.complete ? E2eExit.ok : E2eExit.failedNotRestored;
  }

  if (!self.path.toLowerCase().endsWith('verroudns-e2e.exe')) {
    out.writeln(
      'À lancer depuis le binaire compilé (la tâche de secours en a besoin) :\n'
      '  dart run tool/build.dart dev\n'
      r'  .\build\verroudns-e2e.exe run',
    );
    return E2eExit.refused;
  }
  final build = self.parent;
  final host = WindowsE2eHost(
    layout: layout,
    devBinary: File('${build.path}\\verroudns-dev.exe'),
  );
  if (!host.isAdmin) {
    out.writeln(
      'Droits administrateur nécessaires (PowerShell « Exécuter en tant '
      'qu’administrateur »).',
    );
    return E2eExit.refused;
  }
  if (parsed.command == 'rescue') {
    if (!host.beforeFile.existsSync()) {
      out.writeln(
        'Aucune photo d’avant (${host.beforeFile.path}) : aucun essai n’a '
        'été lancé, ou il a déjà été remis en état. En cas de doute : '
        'checklist Windows, section G.',
      );
      return E2eExit.refused;
    }
    out.writeln('Remise en état (tâche SYSTEM)…');
    final result = await host.runRescue();
    out.writeln(result.report);
    return result.complete ? E2eExit.ok : E2eExit.failedNotRestored;
  }
  return await _runOrResume(
    host: host,
    phases: switch (parsed.command) {
      'bypass' => windowsBypassPhases(host, layout),
      'options' => windowsOptionsPhases(host, layout),
      'filtrage' => LocalFilterScenario(
        WindowsScenario(host, layout),
        WindowsLocalFilterOps(host),
      ).phases(),
      _ => windowsPhases(host, layout),
    },
    build: build,
    command: parsed.command,
    reboot: parsed.options.contains('--reboot'),
    out: out,
  );
}

Future<int> _mac(List<String> args, StringSink out) async {
  final parsed = _parse(args, {'watchdog'});
  if (parsed == null) {
    out.writeln(e2eUsageMac);
    return E2eExit.refused;
  }
  if (_refusedHere(parsed.command, out)) return E2eExit.refused;
  final layout = MacLayout(dev: true);
  final self = File(Platform.resolvedExecutable);

  if (parsed.command == 'watchdog') {
    // launchd runs the copy in the work folder, next to its own binary.
    final host = MacE2eHost(
      layout: layout,
      devBinary: File('${self.parent.path}/${layout.executableName}'),
      workDir: self.parent,
    );
    final result = await host.watchdog();
    if (result == null) {
      out.writeln('Minuterie désarmée : rien à faire.');
      return E2eExit.ok;
    }
    out.writeln(result.report);
    return result.complete ? E2eExit.ok : E2eExit.failedNotRestored;
  }

  if (!self.path.endsWith('/verroudns-e2e')) {
    out.writeln(
      'À lancer depuis le binaire compilé (la minuterie de sécurité en a '
      'besoin) :\n'
      '  dart run tool/build.dart dev\n'
      '  sudo ./build/verroudns-e2e run',
    );
    return E2eExit.refused;
  }
  final build = self.parent;
  final host = MacE2eHost(
    layout: layout,
    devBinary: File('${build.path}/${layout.executableName}'),
  );
  if (!host.isAdmin) {
    out.writeln(
      'Droits root nécessaires :\n'
      '  sudo ./build/verroudns-e2e ${args.join(' ')}',
    );
    return E2eExit.refused;
  }
  try {
    if (parsed.command == 'rescue') {
      if (!host.beforeFile.existsSync()) {
        out.writeln(
          'Aucune photo d’avant (${host.beforeFile.path}) : aucun essai n’a '
          'été lancé, ou il a déjà été remis en état. En cas de doute : '
          'checklist macOS, section H.',
        );
        return E2eExit.refused;
      }
      out.writeln('Remise en état (minuterie launchd)…');
      final result = await host.runRescue();
      out.writeln(result.report);
      return result.complete ? E2eExit.ok : E2eExit.failedNotRestored;
    }
    return await _runOrResume(
      host: host,
      phases: switch (parsed.command) {
        'bypass' => macosBypassPhases(MacosBypassOps(host), layout),
        'coupure' => macosOutagePhases(MacosBypassOps(host), layout),
        'proprio' => macosOwnerPhases(MacosBypassOps(host), layout),
        'options' => macOptionsPhases(host, layout),
        'filtrage' => LocalFilterScenario(
          MacScenario(host, layout),
          MacLocalFilterOps(host),
        ).phases(),
        _ => macPhases(host, layout),
      },
      build: build,
      command: parsed.command,
      reboot: parsed.options.contains('--reboot'),
      out: out,
    );
  } finally {
    await _giveBackReports(build, out);
  }
}

Future<int> _runOrResume({
  required E2eHost host,
  required List<Phase> phases,
  required Directory build,
  required String command,
  required bool reboot,
  required StringSink out,
}) async {
  final sep = Platform.pathSeparator;
  final e2eRoot = Directory('${build.path}${sep}e2e');
  final latest = File('${e2eRoot.path}${sep}DERNIER.txt');
  final Directory reportDir;
  if (command == 'resume') {
    if (!latest.existsSync()) {
      out.writeln('Aucun essai à reprendre (${latest.path} absent).');
      return E2eExit.refused;
    }
    reportDir = Directory(latest.readAsStringSync().trim());
  } else {
    reportDir = Directory('${e2eRoot.path}$sep${_stamp(DateTime.now())}')
      ..createSync(recursive: true);
    latest.writeAsStringSync(reportDir.path);
  }

  final runner = E2eRunner(
    host: host,
    phases: phases,
    reportDir: reportDir,
    binaryVersion: await host.devBinaryVersion() ?? 'introuvable',
    progress: out.writeln,
  );
  return command == 'resume'
      ? await runner.resume()
      : await runner.run(reboot: reboot);
}

/// Under `sudo`, the reports belong to root: given back to the account that
/// ran `sudo`, so it can read and delete them.
Future<void> _giveBackReports(Directory build, StringSink out) async {
  final uid = Platform.environment['SUDO_UID'];
  final gid = Platform.environment['SUDO_GID'];
  final reports = Directory('${build.path}/e2e');
  if (uid == null || gid == null || !reports.existsSync()) return;
  final r = await Process.run('/usr/sbin/chown', [
    '-R',
    '$uid:$gid',
    reports.path,
  ]);
  if (r.exitCode != 0) {
    out.writeln('Note : rapports laissés à root (${r.stderr}).'.trim());
  }
}

String _stamp(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year}${two(t.month)}${two(t.day)}-'
      '${two(t.hour)}${two(t.minute)}${two(t.second)}';
}
