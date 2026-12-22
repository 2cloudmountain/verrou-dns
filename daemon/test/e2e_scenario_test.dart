import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/e2e/rescue.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';
import 'package:verroudns_daemon/src/e2e/scenario.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';
import 'package:verroudns_daemon/src/e2e/windows_scenario.dart';

import 'support/e2e_fakes.dart';

// The system test (decision 012) on a simulated machine: no admin right,
// nothing real touched (CLAUDE.md, rule 3).

void main() {
  late Directory dir;
  late FakeMachine machine;
  late List<String> console;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('verrou_e2e_');
    machine = FakeMachine();
    console = [];
  });

  tearDown(() => dir.deleteSync(recursive: true));

  E2eRunner runner() => E2eRunner(
    host: machine,
    phases: windowsPhases(machine),
    reportDir: dir,
    binaryVersion: 'verroudns 0.0.1 (dev)',
    progress: console.add,
  );

  String report() => File('${dir.path}/rapport.md').readAsStringSync();

  group('a machine that behaves', () {
    test('passes every phase and ends as it started', () async {
      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      final text = report();
      expect(text, contains('✅ Tout est conforme.'));
      for (final id in ['A.', 'B.', 'C.', 'D.', 'F1.', 'F2.', 'F3.', 'G.']) {
        expect(text, contains('| $id'));
      }
      expect(text, isNot(contains('E. Après redémarrage')));
      expect(machine.installed, isFalse);
      expect(machine.killSwitch, isFalse);
      expect(machine.adapters['{eth}']!.ipv4, '192.168.1.1');
    });

    test(
      'arms the watchdog before installing and disarms it at the end',
      () async {
        await runner().run();

        final install = machine.commands.indexOf('verroudns install');
        expect(machine.prepared, 1);
        expect(machine.watchdog.first, isNotNull);
        expect(machine.commands.indexOf('arm'), lessThan(install));
        expect(machine.watchdog.last, isNull);
        expect(machine.armedUntil, isNull);
      },
    );

    test('runs the emergency procedure in phase G only', () async {
      await runner().run();

      expect(machine.rescues, [true]);
      expect(
        machine.commands,
        containsAllInOrder(['uninstalling', 'stop $guardian', 'stop $engine']),
      );
    });

    test('tries every bypass of the checklist', () async {
      await runner().run();

      expect(
        machine.commands,
        containsAllInOrder([
          'Set-DnsClientServerAddress Wi-Fi 1.1.1.1',
          'Disable-NetFirewallRule VerrouDNS-dev-DNS-UDP',
          'Remove-ItemProperty Chrome',
          'sc stop $engine',
          'sc stop $guardian',
          'sc delete $engine',
          'sc config $engine start= disabled',
          'taskkill verroudns.exe',
          'verroudns lock add test --for 3m --text 20',
          'verroudns block update test --remove-domain example.org',
          'verroudns uninstall',
        ]),
      );
    });

    test('waits for the end of the lock before the normal uninstall', () async {
      await runner().run();

      final lock = machine.commands.indexOf(
        'verroudns lock add test --for 3m --text 20',
      );
      final uninstalls = [
        for (final (i, c) in machine.commands.indexed)
          if (c == 'verroudns uninstall' && i > lock) i,
      ];
      // Refused during the lock (D), then accepted after it (F1).
      expect(uninstalls, hasLength(greaterThanOrEqualTo(2)));
      expect(report(), contains('uninstall réussi'));
    });
  });

  group('refusals before any change', () {
    test('without admin rights nothing is installed', () async {
      machine.isAdmin = false;

      final code = await runner().run();

      expect(code, E2eExit.refused);
      expect(machine.commands, isEmpty);
      expect(machine.watchdog, isEmpty);
      expect(report(), contains('Essai refusé'));
    });

    test('a final binary is refused', () async {
      machine.binaryVersion = 'verroudns 0.0.1 (final)';

      expect(await runner().run(), E2eExit.refused);
      expect(machine.commands, isEmpty);
    });

    test('a kill switch left behind is refused', () async {
      machine.killSwitch = true;

      expect(await runner().run(), E2eExit.refused);
      expect(machine.commands, isEmpty);
    });

    test('a watchdog that cannot be armed refuses the run', () async {
      machine.faults.add('arm-fails');

      expect(await runner().run(), E2eExit.refused);
      expect(machine.commands, isEmpty);
      expect(report(), contains('minuterie de sécurité'));
    });

    test('a static DNS is noted, not refused', () async {
      final code = await runner().run();

      expect(code, E2eExit.ok);
      expect(report(), contains('DNS statique sur « Ethernet »'));
    });
  });

  group('a failure stops the run and restores the machine', () {
    test('a failed install starts the rescue and runs nothing more', () async {
      machine.faults.add('install-fails');

      final code = await runner().run();

      expect(code, E2eExit.failedRestored);
      expect(
        machine.commands.where((c) => c.startsWith('verroudns block')),
        isEmpty,
      );
      expect(machine.rescues, [false]);
      final text = report();
      expect(text, contains('❌ Échec, machine remise en état.'));
      expect(text, contains('install réussi'));
      expect(text, contains('accès refusé'));
    });

    test('a policy that is not restored fails phase D', () async {
      machine.faults.add('no-policy-repair');

      final code = await runner().run();

      expect(code, E2eExit.failedRestored);
      expect(report(), contains('Stratégie Chrome rétablie'));
      expect(machine.rescues, [false]);
      expect(machine.installed, isFalse);
      expect(machine.policyValues.values.every((v) => v == null), isTrue);
    });

    test('a DNS that is not restored fails phase D', () async {
      machine.faults.add('no-dns-repair');

      expect(await runner().run(), E2eExit.failedRestored);
      expect(report(), contains('DNS de « Wi-Fi » rétabli'));
      expect(machine.adapters['{wifi}']!.ipv4, '');
    });

    test('a service that admins can stop fails phase D', () async {
      machine.faults.add('sc-allowed');

      expect(await runner().run(), E2eExit.failedRestored);
      expect(report(), contains('sc stop $engine refusé'));
    });

    test('a lock that does not protect fails phase D', () async {
      machine.faults.add('lock-ignored');

      expect(await runner().run(), E2eExit.failedRestored);
      expect(report(), contains('Retrait d’un domaine verrouillé refusé'));
    });

    test('a weak service security descriptor fails phase B', () async {
      machine.faults.add('weak-sddl');

      expect(await runner().run(), E2eExit.failedRestored);
      expect(report(), contains('Droits du service $engine (SDDL)'));
    });

    test('an anti-bypass list with ATTENTION fails phase B', () async {
      machine.faults.add('bypass-list-warning');

      expect(await runner().run(), E2eExit.failedRestored);
      expect(report(), contains('Liste anti-contournement chargée'));
    });

    test(
      'an anti-bypass list with fewer than 10000 domains fails phase B',
      () async {
        machine.faults.add('bypass-list-small');

        expect(await runner().run(), E2eExit.failedRestored);
        expect(report(), contains('Liste anti-contournement chargée'));
      },
    );

    test('an archive containing api_key.dpapi fails phase F1', () async {
      machine.faults.add('archive-leaks-api-key');

      expect(await runner().run(), E2eExit.failedRestored);
      expect(report(), contains('Archive créée, sans clé API'));
    });

    test('an uninstall that leaves a rule fails phase F1', () async {
      machine.faults.add('uninstall-leaves-rule');

      expect(await runner().run(), E2eExit.failedRestored);
      final text = report();
      expect(text, contains('État identique à la photo d’avant'));
      expect(text, contains('VerrouDNS-dev-DNS-TCP'));
      expect(machine.ruleStates.values.every((r) => r == 'absente'), isTrue);
    });

    test('an incomplete rescue is reported as such', () async {
      machine.faults.addAll({'install-fails', 'rescue-fails'});

      final code = await runner().run();

      expect(code, E2eExit.failedNotRestored);
      expect(report(), contains('INCOMPLÈTE'));
    });

    test('a rescue started by the watchdog stops the run', () async {
      final r = runner();
      machine.faults.add('no-policy-repair');
      // Simulates the watchdog firing during phase B.
      final future = r.run();
      machine.startedRescue = true;
      final code = await future;

      expect(code, isNot(E2eExit.ok));
      expect(report(), contains('Remise en état déjà lancée'));
    });

    test('the evidence keeps the full output of each command', () async {
      machine.faults.add('install-fails');

      await runner().run();

      final evidence = Directory('${dir.path}/preuves').listSync();
      final names = evidence.map((e) => e.uri.pathSegments.last).toList();
      expect(names.any((n) => n.contains('verroudns-install')), isTrue);
      expect(names.any((n) => n.contains('diagnostic')), isTrue);
      expect(names.any((n) => n.contains('photo-avant')), isTrue);
    });
  });

  group('restart (--reboot)', () {
    test('stops before phase E, then resumes and finishes', () async {
      final first = await runner().run(reboot: true);

      expect(first, E2eExit.rebootPending);
      expect(machine.installed, isTrue);
      expect(
        machine.armedUntil,
        machine.clock.add(E2eRunner.rebootWatchdogDelay),
      );
      expect(report(), contains('En attente du redémarrage'));
      expect(
        File('${dir.path}/${E2eRunner.stateFileName}').existsSync(),
        isTrue,
      );

      final second = await runner().resume();

      expect(second, E2eExit.ok, reason: console.join('\n'));
      final text = report();
      expect(text, contains('| E. Après redémarrage'));
      expect(text, contains('| A. Préparation'));
      expect(machine.installed, isFalse);
    });

    test('resume without a pending run is refused', () async {
      expect(await runner().resume(), E2eExit.refused);
    });
  });

  group('Rescuer', () {
    /// Installs and returns the snapshot taken before.
    Future<SystemSnapshot> install() async {
      final before = await machine.snapshot();
      await machine.verroudns(['install']);
      return before;
    }

    test('stops at level 1 when uninstall --force works', () async {
      final before = await install();

      final result = await Rescuer(machine).run(before: before);

      expect(result.complete, isTrue, reason: result.report);
      expect(result.report, contains('Niveau 1'));
      expect(result.report, isNot(contains('Niveau 2')));
    });

    test('goes to the emergency procedure when the engine hangs', () async {
      final before = await install();
      machine.faults.add('engine-hung');

      final result = await Rescuer(machine).run(before: before);

      expect(result.complete, isTrue, reason: result.report);
      expect(result.report, contains('Niveau 2'));
      expect(result.report, contains('Niveau 3'));
      expect(machine.killSwitch, isFalse);
      expect(machine.installed, isFalse);
    });

    test('restores nothing while the services keep running', () async {
      final before = await install();
      machine.faults.addAll({'engine-hung', 'stop-ignored'});

      final result = await Rescuer(machine).run(before: before);

      expect(result.complete, isFalse);
      expect(result.report, contains('IMPOSSIBLE'));
      expect(machine.commands, isNot(contains('restore')));
      expect(machine.ruleStates.values.every((r) => r == 'conforme'), isTrue);
    });

    test('suspends the cross guardian before stopping the services', () async {
      final before = await install();

      await Rescuer(machine).run(before: before, emergencyOnly: true);

      expect(
        machine.commands,
        containsAllInOrder(['uninstalling', 'stop $guardian', 'stop $engine']),
      );
      expect(machine.commands, isNot(contains('verroudns uninstall --force')));
      expect(machine.installed, isFalse);
    });

    test('puts back the DNS of the snapshot, static ones included', () async {
      final before = await machine.snapshot();
      await machine.verroudns(['install']);
      expect(machine.adapters['{eth}']!.ipv4, '127.0.0.1');

      final result = await Rescuer(machine).run(before: before);

      expect(result.complete, isTrue, reason: result.report);
      expect(machine.adapters['{eth}']!.ipv4, '192.168.1.1');
      expect(machine.adapters['{wifi}']!.ipv4, '');
    });
  });

  group('lock options (verroudns-e2e options)', () {
    E2eRunner optionsRunner() => E2eRunner(
      host: machine,
      phases: windowsOptionsPhases(machine),
      reportDir: dir,
      binaryVersion: 'verroudns 0.0.1 (dev)',
      progress: console.add,
    );

    test('passes every phase and ends as it started', () async {
      final code = await optionsRunner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      final text = report();
      for (final id in ['A.', 'B.', 'L1.', 'L2.', 'L3.', 'Z.']) {
        expect(text, contains('| $id'));
      }
      expect(machine.installed, isFalse);
      expect(
        machine.commands,
        containsAllInOrder([
          'verroudns lock add creneaux --during-slots --freeze 2m',
          'verroudns lock remove creneaux',
          'verroudns lock add creneaux --during-slots --freeze 2m',
          'verroudns uninstall',
          'verroudns uninstall --force',
        ]),
      );
    });

    test('a lock that stays removable while in force fails L2', () async {
      machine.faults.add('options-lock-ignored');
      final code = await optionsRunner().run();

      expect(code, isNot(E2eExit.ok));
      expect(report(), contains('retrait du verrou refusé'));
    });

    test('a range starts in the machine local time', () {
      final start = DateTime(2026, 12, 18, 22, 30); // a Friday
      expect(
        E2eScenario.rangeArgument(start, const Duration(hours: 2)),
        'fri=22:30-00:30',
      );
    });
  });
}
