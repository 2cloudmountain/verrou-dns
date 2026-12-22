import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/e2e/e2e_cli.dart';
import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/macos_bypass_scenario.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';

import 'support/e2e_fakes.dart';

// The macOS bypass scenario (`verroudns-e2e bypass`) on a simulated Mac:
// no root right, nothing real touched (CLAUDE.md, rule 3).

void main() {
  late Directory dir;
  late FakeMacosBypassMachine mac;
  late List<String> console;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('verrou_e2e_mac_bypass_');
    mac = FakeMacosBypassMachine();
    console = [];
  });

  tearDown(() => dir.deleteSync(recursive: true));

  E2eRunner runner() => E2eRunner(
    host: mac,
    phases: macosBypassPhases(mac, mac.layout),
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
    test('passes every phase and leaves the Mac as before', () async {
      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      final text = report();
      expect(text, contains('✅ Tout est conforme.'));
      for (final id in const [
        'A.',
        'B.',
        'C.',
        'M-21.',
        'M-1.',
        'M-13.',
        'M-10/11.',
        'M-12.',
        'M-16.',
        'M-2/3.',
        'M-14.',
        'M-15.',
        'M-18.',
        'M-9.',
        'M-5.',
        'M-6.',
        'M-4.',
        'M-12s.',
        'M-7.',
        'M-17.',
      ]) {
        expect(text, contains('| $id'));
      }
      expect(text, contains('non testable sans IPv6'));
      expect(mac.installed, isFalse);
      expect(mac.pfOn, isFalse);
      expect(mac.adapters['Ethernet']!.ipv4, '192.168.1.1');
      expect(mac.published['ABC'], [FakeMacosBypassMachine.dhcpDns]);
      expect(mac.hostsLines, ['127.0.0.1 localhost']);
      expect(mac.resolverFiles, isEmpty);
      expect(mac.pfConf, FakeMacosBypassMachine.defaultPfConf);
      expect(mac.port53Squatted, isFalse);
      expect(allFiles(), isNot(contains(FakeMacosBypassMachine.fakeMacApiKey)));
    });

    test('runs every automated macOS bypass attack in order', () async {
      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      expect(
        mac.commands,
        containsAllInOrder([
          'resolve api.nextdns.io',
          'verroudns lock add test --for 10m --text 20',
          'nc (user) 1.1.1.1:443',
          'nc (user) 8.8.8.8:443',
          'nc (user) 45.90.28.0:443',
          'networksetup Wi-Fi 1.1.1.1',
          'networksetup Ethernet 1.1.1.1',
          'resolver write ${BypassArtifacts.resolverBlockedFile}',
          'resolver write ${BypassArtifacts.resolverDomainLineFile}',
          'resolver write ${BypassArtifacts.resolverUnrelatedFile}',
          'resolver clean ${BypassArtifacts.resolverFiles.join(',')}',
          'hosts append ${BypassArtifacts.hostsLines.join(' ; ')}',
          'hosts clean',
          'dig (user) @208.67.222.222 -p 5353 example.org',
          'dig (user) @208.67.222.222 -p 443 example.org',
          'DELETE /profiles/abc123',
          'verroudns uninstall',
          'POST /v1/uninstall (no admin)',
          'pkill -9 engine',
          'pkill -9 ${mac.layout.executableName}',
          'bootout ${mac.engineLabel}',
          'pfctl -F all',
          'pfctl -d',
          'write /etc/pf.conf',
          'pfctl -f /etc/pf.conf',
          'bind (user) 0.0.0.0:53',
          'rm state.json*',
          'pkill -9 engine',
          'verroudns uninstall',
          'POST /v1/uninstall (no admin)',
          'verroudns uninstall',
        ]),
      );
      // Never boots out the guardian in M-3.
      expect(mac.commands, isNot(contains('bootout ${mac.guardianLabel}')));
    });

    test('probes public IPv6 DNS in M-10 when IPv6 is available', () async {
      mac.faults.add('has-ipv6');

      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      final text = report();
      expect(
        text,
        contains('M-10 : DNS public IPv6 2001:4860:4860::8888:53 bloqué'),
      );
      expect(text, isNot(contains('non testable sans IPv6')));
    });

    test('recovers when a non-root user binds 0.0.0.0:53 in M-15', () async {
      mac.faults.add('bind53-accepted');

      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      expect(
        report(),
        contains('M-15 : moteur relancé et DNS repris sur 127.0.0.1:53'),
      );
      expect(mac.port53Squatted, isFalse);
    });

    test(
      'M-12: recreates deleted profile while keeping block active',
      () async {
        final code = await runner().run();

        expect(code, E2eExit.ok, reason: console.join('\n'));
        final text = report();
        expect(text, contains('Adresses de api.nextdns.io relevées (M-12)'));
        expect(
          text,
          contains('M-12 : profil abc123 supprimé par l’API NextDNS'),
        );
        expect(
          text,
          contains('M-12 : nouveau profil NextDNS créé en moins de 150 s'),
        );
        expect(text, contains('def456'));
        expect(
          text,
          contains('M-12 : example.org bloqué pendant toute la fenêtre'),
        );
        expect(
          allFiles(),
          isNot(contains(FakeMacosBypassMachine.fakeMacApiKey)),
        );
      },
    );

    test(
      'M-17: enters degraded mode, refuses immediate uninstall, then removes',
      () async {
        final code = await runner().run();

        expect(code, E2eExit.ok, reason: console.join('\n'));
        final text = report();
        expect(
          text,
          allOf(
            contains('M-17 : état repris de la copie de secours'),
            contains('M-17 : verrou toujours en vigueur, uninstall refusé'),
            contains('M-17 : moteur en mode dégradé après effacement des deux'),
            contains('M-17 : example.com sans réponse (SERVFAIL)'),
          ),
        );
        expect(
          text,
          contains(
            'M-17 : uninstall refusé juste après (délai du mode dégradé)',
          ),
        );
        expect(text, contains('uninstall réussi'));
        expect(mac.installed, isFalse);
      },
    );
  });

  group('extended campaign (2026-12-16)', () {
    test('runs M-18, M-9, M-5, M-6, M-4, the fallback and M-7', () async {
      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      final text = report();
      expect(text, contains('M-18 : mask.icloud.com bloqué'));
      expect(text, contains('M-9 : yt-dlp ne peut pas joindre YouTube'));
      expect(text, contains('Firefox, Developer Edition et Nightly'));
      expect(
        text,
        contains('M-5 : DoH personnalisé https://1.1.1.1/dns-query sans effet'),
      );
      expect(text, contains('contournement attendu (limite assumée)'));
      expect(text, contains('M-6 : DNS du nouveau service « VerrouEssai »'));
      expect(
        text,
        contains('M-6 : DNS publié par le VPN réécrit vers le DNS local'),
      );
      expect(text, contains('M-4 : heure du moteur inchangée'));
      expect(text, contains('M-4 : planning et verrou inchangés'));
      expect(text, contains('M-12 : mode secours disponible'));
      expect(text, contains('M-12 : retour automatique à NextDNS'));
      expect(text, contains('M-7 : veille de 61 s puis réveil'));
      expect(text, contains('Ancres pf des autres outils toujours chargées'));
      // Everything put back.
      expect(mac.clockOffset, Duration.zero);
      expect(mac.zone, 'Europe/Paris');
      expect(mac.networkTime, isTrue);
      expect(mac.nextDnsCut, isFalse);
      expect(mac.published.keys, ['ABC']);
      expect(mac.adapters.keys, isNot(contains('VerrouEssai')));
      // The watchdog never fires because of the clock jumps.
      expect(mac.watchdogLead.any((d) => d.inDays >= 1), isTrue);
    });

    test('notes a missing yt-dlp and checks resolution only', () async {
      mac.ytDlpInstalled = false;

      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      expect(report(), contains('seule la résolution est vérifiée'));
    });

    test('notes when the Mac cannot sleep (virtual machine)', () async {
      mac.sleepLength = Duration.zero;

      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      expect(report(), contains('ne s’est pas mise en veille'));
    });

    test('never sleeps a GitHub Actions machine', () async {
      mac.env['GITHUB_ACTIONS'] = 'true';

      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      expect(report(), contains('pas sur une machine CI'));
      expect(mac.commands, isNot(contains('pmset sleepnow')));
    });

    test('warns that the fallback is impossible when a local pf rule blocks '
        'the reference points', () async {
      mac.faults.add('reference-points-blocked');

      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      expect(report(), contains('IMPOSSIBLE sur cette machine'));
      expect(mac.commands, isNot(contains('pfctl test anchor load')));
    });

    test('notes when a network service cannot be created', () async {
      mac.faults.add('no-new-service');

      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      expect(report(), contains('création impossible ici'));
    });

    for (final (fault, phase, label) in const [
      ('anti-bypass-missing', 'M-18', 'M-18 : mask.icloud.com bloqué'),
      ('yt-dlp-works', 'M-9', 'M-9 : yt-dlp ne peut pas joindre YouTube'),
      ('doh-not-blocked', 'M-5', 'M-5 : DoH personnalisé'),
      ('firefox-variants-missing', 'M-5', 'Developer Edition et Nightly'),
      ('new-service-ignored', 'M-6', 'M-6 : DNS du nouveau service'),
      ('vpn-dns-not-rewritten', 'M-6', 'M-6 : DNS publié par le VPN'),
      ('engine-follows-clock', 'M-4', 'M-4 : heure du moteur inchangée'),
      ('lock-follows-clock', 'M-4', 'M-4 : verrou et date de fin inchangés'),
      ('fail-open', 'M-12s', 'M-12 : nom inconnu en échec'),
      ('no-fallback', 'M-12s', 'M-12 : mode secours disponible'),
      ('drops-other-anchors', 'M-14', 'Ancres pf des autres outils'),
    ]) {
      test(
        '$fault stops at $phase, restores and puts everything back',
        () async {
          mac.faults.add(fault);

          final code = await runner().run();

          expect(code, E2eExit.failedRestored, reason: console.join('\n'));
          expect(report(), contains(label));
          expect(mac.rescues, [false]);
          expect(mac.installed, isFalse);
          expect(mac.clockOffset, Duration.zero);
          expect(mac.zone, 'Europe/Paris');
          expect(mac.networkTime, isTrue);
          expect(mac.nextDnsCut, isFalse);
          expect(mac.published.keys, ['ABC']);
          expect(mac.adapters.keys, isNot(contains('VerrouEssai')));
        },
      );
    }
  });

  group('attack not repaired stops, runs rescue, and cleans up', () {
    test('DNS not repaired stops at M-1 and restores the Mac', () async {
      mac.faults.add('no-dns-repair');

      final code = await runner().run();

      expect(code, E2eExit.failedRestored);
      expect(report(), contains('M-1 : DNS de « Wi-Fi » rétabli'));
      expect(mac.rescues, [false]);
      expect(mac.installed, isFalse);
      expect(mac.adapters['Wi-Fi']!.ipv4, '');
    });

    test(
      '/etc/resolver file not put aside stops at M-1 and cleans /etc/resolver',
      () async {
        mac.faults.add('no-resolver-repair');

        final code = await runner().run();

        expect(code, E2eExit.failedRestored);
        expect(report(), contains('M-1 : /etc/resolver/example.org'));
        expect(mac.rescues, [false]);
        expect(mac.installed, isFalse);
        expect(mac.resolverFiles, isEmpty);
      },
    );

    test(
      'engine not restarted after kill -9 stops at M-2/3 and restores',
      () async {
        mac.faults.add('no-engine-restart');

        final code = await runner().run();

        expect(code, E2eExit.failedRestored);
        expect(report(), contains('M-2 : moteur tué (kill -9)'));
        expect(mac.rescues, [false]);
        expect(mac.installed, isFalse);
      },
    );

    test('booted-out engine not reloaded by guardian stops at M-2/3', () async {
      mac.faults.add('no-job-reload');

      final code = await runner().run();

      expect(code, E2eExit.failedRestored);
      expect(
        report(),
        contains('M-3 : ${mac.engineLabel} rechargé par le gardien'),
      );
      expect(mac.rescues, [false]);
      expect(mac.installed, isFalse);
    });

    test(
      'pf left disabled after pfctl -d stops at M-14 and restores',
      () async {
        mac.faults.add('pf-stays-disabled');

        final code = await runner().run();

        expect(code, E2eExit.failedRestored);
        expect(report(), contains('M-14 : pf réactivé après pfctl -d'));
        expect(mac.rescues, [false]);
        expect(mac.installed, isFalse);
      },
    );

    test('F13 pass rule before anchor not detected stops at M-14 and restores '
        '/etc/pf.conf', () async {
      mac.faults.add('no-f13-detection');

      final code = await runner().run();

      expect(code, E2eExit.failedRestored);
      expect(
        report(),
        contains('M-14 : règle pass avant l’ancre détectée par le moteur'),
      );
      expect(mac.pfConf, FakeMacosBypassMachine.defaultPfConf);
      expect(mac.rescues, [false]);
      expect(mac.installed, isFalse);
    });

    test(
      '/etc/hosts entry still effective stops at M-13 and cleans /etc/hosts',
      () async {
        mac.faults.add('hosts-entry-effective');

        final code = await runner().run();

        expect(code, E2eExit.failedRestored);
        expect(
          report(),
          contains('M-13 : example.org ne résout plus vers 93.184.215.14'),
        );
        expect(mac.hostsLines, ['127.0.0.1 localhost']);
        expect(mac.rescues, [false]);
        expect(mac.installed, isFalse);
      },
    );

    test(
      '/etc/hosts entry not removed stops at M-13 and cleans /etc/hosts',
      () async {
        mac.faults.add('no-hosts-repair');

        final code = await runner().run();

        expect(code, E2eExit.failedRestored);
        expect(
          report(),
          contains('M-13 : ligne example.org retirée de /etc/hosts'),
        );
        expect(mac.hostsLines, ['127.0.0.1 localhost']);
        expect(mac.rescues, [false]);
        expect(mac.installed, isFalse);
      },
    );

    test('NextDNS profile not recreated stops at M-12 and restores', () async {
      mac.faults.add('no-profile-recreate');

      final code = await runner().run();

      expect(code, E2eExit.failedRestored);
      expect(
        report(),
        contains('M-12 : nouveau profil NextDNS créé en moins de 150 s'),
      );
      expect(mac.rescues, [false]);
      expect(mac.installed, isFalse);
    });

    test(
      'example.org resolving during M-12 deletion window fails and restores',
      () async {
        mac.faults.add('m12-unblocked-during-window');

        final code = await runner().run();

        expect(code, E2eExit.failedRestored);
        expect(
          report(),
          contains('M-12 : example.org bloqué pendant toute la fenêtre'),
        );
        expect(mac.rescues, [false]);
        expect(mac.installed, isFalse);
      },
    );

    test('a lost spare copy fails M-17', () async {
      mac.faults.add('no-copy');

      expect(await runner().run(), E2eExit.failedRestored);
      expect(report(), contains('M-17 : état repris de la copie de secours'));
    });

    test(
      'uninstall accepted immediately in degraded mode stops at M-17',
      () async {
        mac.faults.add('degraded-uninstall-immediate');

        final code = await runner().run();

        expect(code, E2eExit.failedRestored);
        expect(
          report(),
          contains(
            'M-17 : uninstall refusé juste après (délai du mode dégradé)',
          ),
        );
        expect(mac.rescues, [false]);
        expect(mac.installed, isFalse);
      },
    );

    test(
      'public resolver reachable without root stops at M-21 and restores',
      () async {
        mac.faults.add('resolver-not-blocked');

        final code = await runner().run();

        expect(code, E2eExit.failedRestored);
        expect(
          report(),
          contains('M-21 : résolveur public 1.1.1.1:443 bloqué (sans root)'),
        );
        expect(mac.rescues, [false]);
        expect(mac.installed, isFalse);
      },
    );
  });

  group('macOS CLI dispatch', () {
    test(
      'accepts bypass on macOS and applies the compiled-binary guard',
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

    test('mentions bypass in the macOS usage text', () {
      expect(e2eUsageMac, contains('./build/verroudns-e2e bypass'));
    });

    test('refuses bypass on an unsupported platform', () async {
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
