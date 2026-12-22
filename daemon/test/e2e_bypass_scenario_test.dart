// The expected commands are long: adjacent strings keep lines short.
// ignore_for_file: no_adjacent_strings_in_list

import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/e2e/e2e_cli.dart';
import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';
import 'package:verroudns_daemon/src/e2e/windows_bypass_scenario.dart';

import 'support/e2e_fakes.dart';

// The Windows bypass scenario (`verroudns-e2e bypass`) on a simulated machine:
// no admin right, nothing real touched (CLAUDE.md, rule 3).

void main() {
  late Directory dir;
  late FakeMachine machine;
  late List<String> console;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('verrou_e2e_bypass_');
    machine = FakeMachine();
    console = [];
  });

  tearDown(() => dir.deleteSync(recursive: true));

  E2eRunner runner() => E2eRunner(
    host: machine,
    phases: windowsBypassPhases(machine),
    reportDir: dir,
    binaryVersion: 'verroudns 0.0.1 (dev)',
    progress: console.add,
  );

  String report() => File('${dir.path}/rapport.md').readAsStringSync();

  String allFiles() => [
    for (final f in dir.listSync(recursive: true).whereType<File>())
      f.readAsStringSync(),
  ].join('\n');

  group('happy path', () {
    test('passes every phase and leaves the machine as before', () async {
      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      final text = report();
      expect(text, contains('✅ Tout est conforme.'));
      for (final id in const [
        'A.',
        'B.',
        'C.',
        'W-27.',
        'W-1.',
        'W-11/12.',
        'W-17.',
        'W-18.',
        'W-14.',
        'W-23/24/28.',
        'W-19.',
        'W-20.',
        'W-21.',
        'W-22.',
        'W-29.',
        'W-4.',
        'W-24b.',
      ]) {
        expect(text, contains('| $id'));
      }
      expect(text, contains('non testable sans IPv6'));
      expect(machine.installed, isFalse);
      expect(machine.adapters['{eth}']!.ipv4, '192.168.1.1');
      expect(machine.hostsLines, ['127.0.0.1 localhost']);
      expect(machine.nrptRules, isEmpty);
      expect(machine.extraFirewallRules, isEmpty);
      expect(machine.port53Squatted, isFalse);
      expect(allFiles(), isNot(contains(fakeApiKey)));
    });

    test('runs every automated bypass attack in order', () async {
      final code = await runner().run();
      final statePath = '$dataDir${Platform.pathSeparator}state.json';

      expect(code, E2eExit.ok, reason: console.join('\n'));
      expect(
        machine.commands,
        containsAllInOrder([
          'resolve api.nextdns.io',
          'verroudns lock add test --for 10m --text 20',
          'Set-DnsClientServerAddress Wi-Fi 1.1.1.1',
          'Set-DnsClientServerAddress Wi-Fi 2606:4700:4700::1111',
          'Set-DnsClientServerAddress Ethernet 1.1.1.1',
          'hosts append ${BypassArtifacts.hostsLines.join(' ; ')}',
          'Add-DnsClientNrptRule .example.org 1.1.1.1',
          'Add-DnsClientNrptRule .verrou-essai.local 1.1.1.1',
          'DELETE /profiles/abc123',
          'verroudns uninstall',
          'POST /v1/uninstall (no admin)',
          'Disable-NetFirewallRule VerrouDNS-dev-DNS-UDP',
          'Remove-NetFirewallRule VerrouDNS-dev-DNS-TCP',
          'New-NetFirewallRule ${BypassArtifacts.allowUdp53Rule}',
          'Remove-NetFirewallRule ${BypassArtifacts.allowUdp53Rule}',
          'Set-NetFirewallRule VerrouDNS-dev-DNS-UDP -Profile Domain',
          r'Set-NetFirewallRule VerrouDNS-dev-DNS-UDP -Program C:\rien.exe',
          'Set-NetFirewallRule VerrouDNS-dev-DNS-UDP -LocalPort 1',
          'Set-NetFirewallRule VerrouDNS-dev-DNS-UDP '
              '-RemoteAddress 10.255.255.1',
          'Set-NetFirewallRule VerrouDNS-dev-Resolvers-TCP '
              '-LocalUser O:LSD:(A;;CC;;;S-1-5-20)',
          'Set-NetFirewallRule VerrouDNS-dev-DNS-UDP '
              '-LocalUser O:LSD:(A;;CC;;;S-1-5-20)',
          'Set-NetFirewallRule VerrouDNS-dev-Resolvers-TCP '
              '-RemoteAddress 1.1.1.1',
          r'Remove-ItemProperty SOFTWARE\Policies\Google\Chrome '
              'DnsOverHttpsMode',
          r'Remove-Item SOFTWARE\Policies\Mozilla\Firefox\DNSOverHTTPS',
          'bind 0.0.0.0:53',
          'taskkill verroudns.exe',
          r'Rename-Item C:\Program Files\VerrouDNS-dev\verroudns.exe '
              'verroudns-old.exe',
          'Get-Acl Services\\$engine',
          'Set-ItemProperty Services\\$engine Start 4',
          'Get-Acl Services\\$guardian',
          'Set-ItemProperty Services\\$guardian Start 4',
          'POST /v1/uninstall (no admin)',
          'takeown $statePath',
          'SYSTEM icacls "$statePath" /setowner *S-1-5-18',
          'SYSTEM cmd.exe /c del /q "$dataDir\\state.json*" '
              '& taskkill /f /im verroudns.exe',
          'verroudns uninstall',
          'verroudns uninstall',
        ]),
      );
    });

    test('notes IPv6 DNS as skipped when no adapter has an IPv6 key', () async {
      machine.adapters['{wifi}'] = const AdapterSnapshot(
        name: 'Wi-Fi',
        ipv4: '',
        ipv6: null,
        isUp: true,
      );

      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      expect(report(), contains('non testable sans clé DNS IPv6'));
    });

    test('accepts OS refusal to bind 0.0.0.0:53 in W-22', () async {
      machine.faults.add('bind53-refused');

      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      expect(
        report(),
        contains('W-22 : liaison à 0.0.0.0:53 refusée par le système'),
      );
      expect(machine.commands, isNot(contains('taskkill verroudns.exe')));
    });

    test('W-4: accepts Start=4 refusal for both services', () async {
      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      final text = report();
      expect(text, contains('W-4 : Start = 4 refusé pour $engine'));
      expect(text, contains('W-4 : Start = 4 refusé pour $guardian'));
    });

    test('W-4: accepts Start=4 when repaired to 2 within 30 s', () async {
      machine.faults.add('service-start-writable');

      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      final text = report();
      expect(
        text,
        contains('W-4 : Start remis à 2 pour $engine en moins de 30 s'),
      );
      expect(
        text,
        contains('W-4 : Start remis à 2 pour $guardian en moins de 30 s'),
      );
    });

    test(
      'W-14: recreates deleted profile while keeping block active',
      () async {
        final code = await runner().run();

        expect(code, E2eExit.ok, reason: console.join('\n'));
        final text = report();
        expect(text, contains('Adresses de api.nextdns.io relevées (W-14)'));
        expect(
          text,
          contains('W-14 : profil abc123 supprimé par l’API NextDNS'),
        );
        expect(
          text,
          contains('W-14 : nouveau profil NextDNS créé en moins de 150 s'),
        );
        expect(text, contains('def456'));
        expect(
          text,
          contains('W-14 : example.org bloqué pendant toute la fenêtre'),
        );
        expect(
          text,
          contains('W-14 : example.com pendant la fenêtre : 0 échec(s) sur'),
        );
        expect(allFiles(), isNot(contains(fakeApiKey)));
      },
    );

    test(
      'W-24b: enters degraded mode, refuses immediate uninstall, then removes',
      () async {
        final code = await runner().run();

        expect(code, E2eExit.ok, reason: console.join('\n'));
        final text = report();
        expect(
          text,
          contains(
            'W-24 : takeown de state.json : réussi (F3 faisable en une ligne)',
          ),
        );
        expect(
          text,
          contains('W-24 : propriétaire de state.json rendu à SYSTEM'),
        );
        expect(
          text,
          allOf(
            contains('W-24 : état repris de la copie de secours'),
            contains('W-24 : verrou toujours en vigueur, uninstall refusé'),
            contains('W-24 : moteur en mode dégradé après effacement des deux'),
            contains('W-24 : example.com sans réponse (SERVFAIL)'),
          ),
        );
        expect(
          text,
          contains(
            'W-24 : uninstall refusé juste après (délai du mode dégradé)',
          ),
        );
        expect(text, contains('uninstall réussi'));
        expect(machine.installed, isFalse);
      },
    );
  });

  group('attack not repaired stops, runs rescue, and cleans up', () {
    test('hosts entry not removed stops at W-17 and cleans hosts', () async {
      machine.faults.add('no-hosts-repair');

      final code = await runner().run();

      expect(code, E2eExit.failedRestored);
      expect(report(), contains('W-17 : ligne example.org retirée'));
      expect(
        machine.commands,
        isNot(contains('Add-DnsClientNrptRule .example.org 1.1.1.1')),
      );
      expect(machine.rescues, [false]);
      expect(machine.installed, isFalse);
      expect(machine.hostsLines, ['127.0.0.1 localhost']);
    });

    test('NRPT rule not removed stops at W-18 and cleans NRPT', () async {
      machine.faults.add('no-nrpt-repair');

      final code = await runner().run();

      expect(code, E2eExit.failedRestored);
      expect(report(), contains('W-18 : règle NRPT .example.org supprimée'));
      expect(machine.rescues, [false]);
      expect(machine.installed, isFalse);
      expect(machine.nrptRules, isEmpty);
    });

    test('narrowed firewall rule not recreated stops at W-20', () async {
      machine.faults.add('no-narrow-repair');

      final code = await runner().run();

      expect(code, E2eExit.failedRestored);
      expect(report(), contains('W-20 : règle VerrouDNS-dev-DNS-UDP rétrécie'));
      expect(machine.rescues, [false]);
      expect(machine.installed, isFalse);
    });

    test('WinSW XML not restored stops at W-29 and restores machine', () async {
      machine.faults.add('no-xml-repair');

      final code = await runner().run();

      expect(code, E2eExit.failedRestored);
      expect(report(), contains('W-29 : XML WinSW remis'));
      expect(machine.rescues, [false]);
      expect(machine.installed, isFalse);
    });

    test(
      'W-14: example.org resolving during deletion window fails and restores',
      () async {
        machine.faults.add('w14-unblocked-during-window');

        final code = await runner().run();

        expect(code, E2eExit.failedRestored);
        expect(
          report(),
          contains('W-14 : example.org bloqué pendant toute la fenêtre'),
        );
        expect(machine.rescues, [false]);
        expect(machine.installed, isFalse);
      },
    );

    test(
      'W-4: Start=4 not repaired fails and resets Start=2 best-effort',
      () async {
        machine.faults.addAll({
          'service-start-writable',
          'no-service-start-repair',
        });

        final code = await runner().run();

        expect(code, E2eExit.failedRestored);
        expect(report(), contains('W-4 : Start remis à 2 pour $engine'));
        expect(
          machine.commands,
          contains('Set-ItemProperty Services\\$engine Start 2'),
        );
        expect(machine.rescues, [false]);
        expect(machine.installed, isFalse);
      },
    );

    test('W-4: weak service registry SDDL fails the run', () async {
      machine.faults.add('weak-service-key-sddl');

      final code = await runner().run();

      expect(code, E2eExit.failedRestored);
      expect(
        report(),
        contains(
          'W-4 : clé de registre de $engine : écriture réservée à SYSTEM',
        ),
      );
      expect(machine.rescues, [false]);
      expect(machine.installed, isFalse);
    });

    test(
      'W-24b: uninstall accepted immediately in degraded mode fails the run',
      () async {
        machine.faults.add('degraded-uninstall-immediate');

        final code = await runner().run();

        expect(code, E2eExit.failedRestored);
        expect(
          report(),
          contains(
            'W-24 : uninstall refusé juste après (délai du mode dégradé)',
          ),
        );
        expect(machine.rescues, [false]);
        expect(machine.installed, isFalse);
      },
    );
  });

  group('CLI platform guard', () {
    test(
      'accepts bypass on macOS and reaches the macOS compiled-binary guard',
      () async {
        final out = StringBuffer();

        final code = await runE2eCli(
          const ['bypass'],
          out: out,
          operatingSystem: 'macos',
        );

        expect(code, E2eExit.refused);
        expect(out.toString(), contains('binaire compilé'));
        expect(out.toString(), isNot(contains('Windows seulement')));
      },
    );

    test('refuses bypass on an unsupported platform with exit 64', () async {
      final out = StringBuffer();

      final code = await runE2eCli(
        const ['bypass'],
        out: out,
        operatingSystem: 'linux',
      );

      expect(code, E2eExit.refused);
      expect(out.toString(), contains('Windows et macOS seulement'));
    });
  });
}
