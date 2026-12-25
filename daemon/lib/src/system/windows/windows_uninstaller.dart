import 'dart:async';
import 'dart:io';

import 'package:verroudns_daemon/src/system/system_adapter.dart';
import 'package:verroudns_daemon/src/system/windows/windows_api.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';

/// Name of the report left in the archive folder for the owner.
const String kUninstallReportName = 'uninstall-report.txt';

/// SID of `BUILTIN\Administrators`.
const String kAdministratorsSid = '*S-1-5-32-544';

/// Uninstallation done by the engine itself, as SYSTEM (decision 009 §6):
/// the Administrators can neither stop nor delete the services.
///
/// 1. `uninstalling` file: the engine and the guardian stop repairing each
///    other;
/// 2. system restored (DNS, firewall, browser policies);
/// 3. guardian stopped and deleted, engine service marked for deletion;
/// 4. data folder archived (without the API key) to
///    `C:\ProgramData\VerrouDNS…-archive-<date>`, Administrators granted on
///    it, then removed as far as possible, with the spare copy of the state.
///
/// A failing step does not stop the next ones: the owner, as admin, can fix
/// DNS or firewall leftovers by hand, but never the services. Every problem
/// is written to `uninstall-report.txt` in the archive; the CLI prints it.
final class WindowsUninstaller {
  WindowsUninstaller({
    required this.system,
    required this.services,
    required this.commands,
    required this.layout,
    required this.now,
    this.stopTimeout = const Duration(seconds: 20),
  });

  final SystemAdapter system;
  final ServiceControl services;
  final CommandRunner commands;
  final WindowsLayout layout;

  /// System time, only for the archive name and the report.
  final DateTime Function() now;
  final Duration stopTimeout;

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

    final guardian = layout.guardianService;
    try {
      if (services.query(guardian) != null) {
        try {
          services.stop(guardian);
          await _waitStopped(guardian);
        } on Object catch (e) {
          // Still deleted below: Windows then removes it once it stops.
          problem('service $guardian : $e');
        }
        services.delete(guardian);
        log('Désinstallation : service $guardian supprimé.');
      }
    } on Object catch (e) {
      problem('service $guardian : $e');
    }
    try {
      services.delete(layout.engineService);
      log(
        'Désinstallation : service ${layout.engineService} marqué pour '
        'suppression (effective à l’arrêt du moteur).',
      );
    } on Object catch (e) {
      problem('service ${layout.engineService} : $e');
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
    final report = File('${archive.path}\\$kUninstallReportName');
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
        ].join('\r\n'),
        flush: true,
      );
    } on Object catch (e) {
      log('Désinstallation : rapport non écrit : $e');
    }
    for (final dir in [archive.path, paths.directory.path]) {
      final result = await commands.run('icacls.exe', [
        dir,
        '/grant',
        '$kAdministratorsSid:(OI)(CI)F',
        '/T',
        '/C',
        '/Q',
      ]);
      if (!result.ok) log('Désinstallation : icacls $dir : $result');
    }
    _removeTree(paths.directory, log);
  }

  Future<void> _waitStopped(String name) async {
    final waited = Stopwatch()..start();
    while (waited.elapsed < stopTimeout) {
      final state = services.query(name);
      if (state == null || state == ServiceState.stopped) return;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    throw TimeoutException('le service $name ne s’arrête pas', stopTimeout);
  }

  /// Copies [from] into [to], without the API key, the spare binaries and
  /// temporary files.
  static Future<void> _copyTree(
    Directory from,
    Directory to,
    void Function(String) problem,
  ) async {
    await to.create(recursive: true);
    final root = from.absolute.path;
    await for (final entity in from.list(recursive: true, followLinks: false)) {
      final relative = entity.path.substring(root.length + 1);
      final lower = relative.toLowerCase();
      if (lower == 'api_key' ||
          lower == 'api_key.dpapi' ||
          lower == 'bin' ||
          lower.startsWith(r'bin\') ||
          lower.endsWith('.tmp')) {
        continue;
      }
      final target = '${to.path}\\$relative';
      try {
        if (entity is Directory) {
          await Directory(target).create(recursive: true);
        } else if (entity is File) {
          await File(target).parent.create(recursive: true);
          await entity.copy(target);
        }
      } on Object catch (e) {
        problem('copie de $relative : $e');
      }
    }
  }

  /// Deletes what can be deleted (the logs held open by WinSW stay; the CLI
  /// removes them once the services are gone). The API key goes first.
  static void _removeTree(Directory dir, void Function(String) log) {
    for (final name in ['api_key.dpapi', 'api_key']) {
      final key = File('${dir.path}\\$name');
      try {
        if (key.existsSync()) key.deleteSync();
      } on Object catch (e) {
        log('Désinstallation : $name non supprimé : $e');
      }
    }
    try {
      for (final entity in dir.listSync()) {
        try {
          entity.deleteSync(recursive: true);
        } on FileSystemException {
          // Open file (logs): left for the CLI.
        }
      }
    } on Object catch (e) {
      log('Désinstallation : nettoyage de ${dir.path} : $e');
    }
  }

  static String _stamp(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}${two(t.month)}${two(t.day)}-'
        '${two(t.hour)}${two(t.minute)}${two(t.second)}';
  }
}
