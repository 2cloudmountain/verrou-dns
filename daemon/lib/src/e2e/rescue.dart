import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';

/// Puts the machine back as it was before the system test (decision 012
/// §4), from the gentlest means to the strongest:
/// 1. `uninstall --force`;
/// 2. the development kill switch;
/// 3. the emergency procedure: `uninstalling` file, services stopped then
///    deleted.
///
/// Then the system settings, the folders and the kill switch, whatever the
/// level. Nothing is restored while a service still runs: the engine would
/// apply everything again.
final class Rescuer {
  Rescuer(this.host);

  final RescueHost host;

  static const killSwitchWait = Duration(seconds: 30);
  static const stopWait = Duration(seconds: 30);

  Future<RescueResult> run({
    required SystemSnapshot before,
    bool emergencyOnly = false,
  }) async {
    final lines = <String>[];
    void log(String line) => lines.add(line);

    var current = await host.snapshot();
    if (!current.anyService) {
      log('Aucun service VerrouDNS-dev : rien à arrêter.');
    } else {
      if (!emergencyOnly) {
        log('Niveau 1 : uninstall --force.');
        final r = await host.uninstallForce();
        log('  ${r.ok ? 'accepté' : 'échec'} (${r.tail(3)})');
        current = await host.snapshot();
      }
      if (current.anyService && !emergencyOnly) {
        log('Niveau 2 : coupe-circuit.');
        await host.createKillSwitch();
        current = await _waitFor(killSwitchWait, (s) => !s.anyService);
        log(
          current.anyService
              ? '  services toujours là après ${killSwitchWait.inSeconds} s.'
              : '  services retirés par le moteur.',
        );
      }
      if (current.anyService) {
        log('Niveau 3 : procédure de secours.');
        await host.writeUninstallingFile();
        log('  fichier uninstalling écrit (gardien croisé suspendu).');
        for (final name in host.serviceNames) {
          if (current.services[name] == null) continue;
          final r = await host.stopService(name);
          log('  arrêt de $name : ${r.ok ? 'demandé' : r.tail(2)}');
        }
        current = await _waitFor(stopWait, _allStopped);
        if (!_allStopped(current)) {
          log(
            'IMPOSSIBLE d’arrêter les services : rien d’autre n’est tenté '
            '(le moteur réappliquerait tout). Suivre la procédure de secours '
            'de la checklist.',
          );
          return RescueResult(complete: false, report: lines.join('\n'));
        }
        for (final name in host.serviceNames) {
          if (current.services[name] == null) continue;
          final r = await host.deleteService(name);
          log('  suppression de $name : ${r.ok ? 'faite' : r.tail(2)}');
        }
        current = await _waitFor(stopWait, (s) => !s.anyService);
      }
    }

    log('Remise en état du système (DNS d’avant, règles, stratégies).');
    for (final e in await host.restoreSystem(before)) {
      log('  erreur : $e');
    }
    for (final e in await host.removeFolders()) {
      log('  erreur : $e');
    }
    if (host.killSwitchExists) {
      await host.removeKillSwitch();
      log('Coupe-circuit supprimé.');
    }

    final after = await host.snapshot();
    final diffs = diffSnapshots(before, after);
    final remaining = diffs.where((d) => !d.known).toList();
    if (diffs.isEmpty) {
      log('État identique à la photo d’avant.');
    } else {
      log('Écarts avec la photo d’avant :');
      for (final d in diffs) {
        log('  - $d');
      }
    }
    final complete = !after.anyService && remaining.isEmpty;
    log(complete ? 'Remise en état complète.' : 'Remise en état INCOMPLÈTE.');
    return RescueResult(complete: complete, report: lines.join('\n'));
  }

  static bool _allStopped(SystemSnapshot s) =>
      s.services.values.every((state) => state == null || state == 'stopped');

  Future<SystemSnapshot> _waitFor(
    Duration max,
    bool Function(SystemSnapshot s) done,
  ) async {
    final end = host.now().add(max);
    var current = await host.snapshot();
    while (!done(current) && host.now().isBefore(end)) {
      await host.sleep(const Duration(seconds: 1));
      current = await host.snapshot();
    }
    return current;
  }
}
