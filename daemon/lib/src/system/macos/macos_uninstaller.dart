import 'dart:async';
import 'dart:io';

import 'package:verroudns_daemon/src/system/macos/launchd.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';

/// Name of the report left in the archive folder for the owner.
const String kMacUninstallReportName = 'uninstall-report.txt';

/// Uninstallation done by the engine itself, as root (decision 011 §7), so
/// that the lock rules stay applied by the engine:
/// 1. `uninstalling` file: the engine and the guardian stop repairing each
///    other;
/// 2. system restored (services DNS, published DNS, `pf`, Firefox);
/// 3. guardian job unloaded, both plists deleted;
/// 4. data folder archived (without the API key) to
///    `…/VerrouDNS-dev-archive-<date>`, then deleted, with the spare copy
///    of the state;
/// 5. the engine job unloaded **last**, by a detached `launchctl bootout`:
///    launchd then stops this process (SIGTERM). Waiting for it here would
///    wait for our own end.
///
/// A failing step does not stop the next ones; every problem is written to
/// `uninstall-report.txt` in the archive, which the CLI prints. The binary
/// and the command link are removed by the CLI once both jobs are gone.
final class MacUninstaller {
  MacUninstaller({
    required this.system,
    required this.launchd,
    required this.layout,
    required this.now,
    required this.startDetached,
  });

  final SystemAdapter system;
  final LaunchdControl launchd;
  final MacLayout layout;

  /// System time, only for the archive name and the report.
  final DateTime Function() now;

  /// Starts a command without waiting for it (`Process.start` detached).
  final Future<void> Function(String executable, List<String> arguments)
  startDetached;

  Future<void> call(void Function(String message) log) async {
    final paths = layout.dataPaths;
    final problems = <String>[];
    void problem(String message) {
      problems.add(message);
      log('Désinstallation : $message');
    }

    await paths.directory.create(recursive: true);
    await paths.uninstalling.writeAsString('');

    try {
      await system.restore();
      log('Désinstallation : système restauré.');
    } on SystemAdapterException catch (e) {
      for (final error in e.errors) {
        problem('restauration incomplète : $error');
      }
    } on Object catch (e) {
      problem('restauration en échec : $e');
    }

    final guardian = layout.label(LaunchdJob.guardian);
    try {
      if (await launchd.state(guardian) != JobState.absent) {
        await launchd.bootout(guardian);
      }
      log('Désinstallation : service $guardian retiré.');
    } on Object catch (e) {
      problem('service $guardian : $e');
    }
    for (final job in LaunchdJob.values) {
      final plist = File(layout.plistPath(job));
      try {
        if (plist.existsSync()) await plist.delete();
      } on Object catch (e) {
        problem('${plist.path} : $e');
      }
    }

    final stamp = _stamp(now());
    final archive = Directory(layout.archiveDir(stamp));
    try {
      await _copyTree(paths.directory, archive, problem);
      log('Désinstallation : données archivées dans ${archive.path}.');
    } on Object catch (e) {
      problem('archive : $e');
    }
    // Before the data folder: if this stops halfway, the state remains.
    final copy = Directory(layout.stateCopyDir);
    try {
      if (copy.existsSync()) await copy.delete(recursive: true);
    } on Object catch (e) {
      problem('copie de secours ${copy.path} : $e');
    }
    final report = File('${archive.path}/$kMacUninstallReportName');
    try {
      await report.parent.create(recursive: true);
      await report.writeAsString(
        [
          'Désinstallation de ${layout.baseName} le ${now().toIso8601String()}',
          if (problems.isEmpty)
            'Aucun problème.'
          else ...[
            'Problèmes (à corriger à la main si besoin) :',
            for (final p in problems) '- $p',
          ],
        ].join('\n'),
        flush: true,
      );
    } on Object catch (e) {
      log('Désinstallation : rapport non écrit : $e');
    }
    try {
      await paths.directory.delete(recursive: true);
    } on Object catch (e) {
      log('Désinstallation : dossier de données non supprimé : $e');
    }

    final engine = layout.label(LaunchdJob.engine);
    log('Désinstallation : retrait du service $engine (arrêt du moteur).');
    try {
      await startDetached(kLaunchctl, ['bootout', 'system/$engine']);
    } on Object catch (e) {
      log('Désinstallation : $engine non retiré : $e');
    }
  }

  /// Copies [from] into [to], without the API key (never archived).
  static Future<void> _copyTree(
    Directory from,
    Directory to,
    void Function(String) problem,
  ) async {
    await to.create(recursive: true);
    await for (final entity in from.list(recursive: true, followLinks: false)) {
      final relative = entity.path.substring(from.path.length + 1);
      if (relative == 'api_key' || relative.startsWith('bin/')) continue;
      // A write in progress: renamed or gone before it can be copied.
      if (relative.endsWith('.tmp')) continue;
      final target = '${to.path}/$relative';
      try {
        if (entity is Directory) {
          await Directory(target).create(recursive: true);
        } else if (entity is File) {
          await File(target).parent.create(recursive: true);
          await entity.copy(target);
        }
      } on Object catch (e) {
        problem('archive de $relative : $e');
      }
    }
  }

  static String _stamp(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}${two(t.month)}${two(t.day)}-'
        '${two(t.hour)}${two(t.minute)}${two(t.second)}';
  }
}
