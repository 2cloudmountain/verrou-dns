import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/e2e/macos_e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/macos_scenario.dart';
import 'package:verroudns_daemon/src/e2e/rescue.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';

import 'support/mac_e2e_fakes.dart';

// The macOS system test (decision 012 §9) on a simulated Mac: no root,
// nothing real touched (CLAUDE.md, rule 3).

void main() {
  late Directory dir;
  late FakeMac mac;
  late List<String> console;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('verrou_e2e_mac_');
    mac = FakeMac();
    console = [];
  });

  tearDown(() => dir.deleteSync(recursive: true));

  E2eRunner runner() => E2eRunner(
    host: mac,
    phases: macPhases(mac, macLayout),
    reportDir: dir,
    binaryVersion: 'verroudns 0.0.1 (dev)',
    progress: console.add,
  );

  String report() => File('${dir.path}/rapport.md').readAsStringSync();

  group('a Mac that behaves', () {
    test('passes every phase and ends as it started', () async {
      final code = await runner().run();

      expect(code, E2eExit.ok, reason: console.join('\n'));
      final text = report();
      expect(text, contains('✅ Tout est conforme.'));
      for (final id in ['A.', 'B.', 'C.', 'D.', 'F1.', 'F2.', 'F3.', 'G.']) {
        expect(text, contains('| $id'));
      }
      expect(mac.installed, isFalse);
      expect(mac.killSwitch, isFalse);
      expect(mac.pfOn, isFalse);
      expect(mac.adapters['Ethernet']!.ipv4, '192.168.1.1');
      expect(mac.published['ABC'], [dhcpDns]);
      expect(mac.files.values.any((f) => f), isFalse);
    });

    test('tries every bypass of the checklist, in order', () async {
      await runner().run();

      expect(
        mac.commands,
        containsAllInOrder([
          'networksetup Wi-Fi 1.1.1.1',
          'pfctl -F all',
          'pfctl -d',
          'defaults delete',
          'pkill',
          'bootout $macEngine',
          'bootout $macGuardian',
          'disable $macGuardian',
          'bootout $macGuardian',
          'rm $guardianPlist',
          'verroudns lock add test --for 3m --text 20',
          'verroudns block update test --remove-domain example.org',
          'verroudns uninstall',
        ]),
      );
    });

    test('checks status, the data folder and the token without root', () async {
      await runner().run();

      expect(
        mac.commands,
        containsAll([
          'en tant que proprio : ${macLayout.commandLink}',
          'en tant que proprio : /bin/ls',
          'en tant que proprio : /bin/cat',
        ]),
      );
      final text = report();
      expect(text, contains('status répond sans root'));
      expect(text, contains('Dossier de données non listable sans root'));
    });

    test('skips the checks without root when SUDO_USER is unknown', () async {
      mac.env.remove('SUDO_USER');

      expect(await runner().run(), E2eExit.ok, reason: console.join('\n'));
      expect(report(), contains('Compte de l’utilisateur inconnu'));
      expect(mac.commands.where((c) => c.startsWith('en tant que')), isEmpty);
    });

    test('runs the emergency procedure in phase G only', () async {
      await runner().run();

      expect(mac.rescues, [true]);
      expect(
        mac.commands,
        containsAllInOrder([
          'uninstalling',
          'bootout $macGuardian',
          'bootout $macEngine',
          'restore',
        ]),
      );
    });
  });

  group('refusals before any change', () {
    test('without root nothing is installed', () async {
      mac.isAdmin = false;

      expect(await runner().run(), E2eExit.refused);
      expect(mac.commands, isEmpty);
      expect(report(), contains('Droits root'));
    });

    test('a NextDNS tool still installed is refused', () async {
      mac.competing = ['`nextdns run` est installé'];

      expect(await runner().run(), E2eExit.refused);
      expect(mac.commands, isEmpty);
      expect(report(), contains('Aucun outil NextDNS concurrent'));
    });

    test(
      'port 53 held for a virtual machine is refused, with the fix',
      () async {
        mac.port53Taken = 'mDNSRespo 480 _mdnsresponder UDP *:53';

        expect(await runner().run(), E2eExit.refused);
        expect(mac.commands, isEmpty);
        expect(report(), contains('tart stop'));
      },
    );

    test('a connected VPN is refused, with the fix', () async {
      mac.vpns = ['Surfshark. WireGuard®'];

      expect(await runner().run(), E2eExit.refused);
      expect(mac.commands, isEmpty);
      expect(report(), contains('Surfshark. WireGuard® : à déconnecter'));
    });

    test('scutil --nc list gives the connected VPNs only', () {
      const output =
          'Available network connection services in the current set '
          '(*=enabled):\n'
          '* (Connected)      A274 VPN (com.surfshark.vpnclient.macos) '
          '"Surfshark. WireGuard®"          [VPN:com.surfshark]\n'
          '* (Disconnected)   B111 VPN (com.other) "Autre"   [VPN:com.other]\n';
      expect(parseConnectedVpns(output), ['Surfshark. WireGuard®']);
      expect(parseConnectedVpns(''), isEmpty);
    });

    test('a kill switch left behind is refused', () async {
      mac.killSwitch = true;

      expect(await runner().run(), E2eExit.refused);
      expect(mac.commands, isEmpty);
    });
  });

  group('a failure stops the run and restores the Mac', () {
    test('an anchor that is not reloaded fails phase B', () async {
      mac.faults.add('no-anchor-repair');

      expect(await runner().run(), E2eExit.failedRestored);
      expect(report(), contains('Ancre com.apple/verroudns-dev conforme'));
      expect(mac.installed, isFalse);
      expect(mac.anchor, 'absente');
    });

    test('a job that is not reloaded fails phase D', () async {
      mac.faults.add('no-job-reload');

      expect(await runner().run(), E2eExit.failedRestored);
      expect(report(), contains('Processus tués'));
    });

    test('a data folder that others can list fails phase B', () async {
      mac.faults.add('weak-modes');

      expect(await runner().run(), E2eExit.failedRestored);
      expect(report(), contains('Droits des fichiers installés'));
    });

    test('a published DNS left at 127.0.0.1 fails phase F1', () async {
      mac.faults.add('leaves-published');

      expect(await runner().run(), isNot(E2eExit.ok));
      expect(report(), contains('DNS publiés et résolveur par défaut rendus'));
    });

    test('a lock that does not protect fails phase D', () async {
      mac.faults.add('lock-ignored');

      expect(await runner().run(), E2eExit.failedRestored);
      expect(report(), contains('Retrait d’un domaine verrouillé refusé'));
    });

    test('an anti-bypass list with ATTENTION fails phase B', () async {
      mac.faults.add('bypass-list-warning');

      expect(await runner().run(), E2eExit.failedRestored);
      expect(report(), contains('Liste anti-contournement chargée'));
    });

    test('system lookup outage fails phase C', () async {
      mac.faults.add('system-outage');

      expect(await runner().run(), E2eExit.failedRestored);
      expect(report(), contains('example.org bloqué par le résolveur'));
    });

    test('an archive containing api_key fails phase F1', () async {
      mac.faults.add('archive-leaks-api-key');

      expect(await runner().run(), E2eExit.failedRestored);
      expect(report(), contains('Archive créée, sans clé API'));
    });
  });

  group('restart (--reboot)', () {
    test('stops before phase E, then resumes and finishes', () async {
      expect(await runner().run(reboot: true), E2eExit.rebootPending);
      expect(console.join('\n'), contains('sudo ./build/verroudns-e2e resume'));

      expect(await runner().resume(), E2eExit.ok, reason: console.join('\n'));
      expect(report(), contains('| E. Après redémarrage'));
      expect(report(), contains('Verrou toujours là après le redémarrage'));
      expect(mac.installed, isFalse);
    });

    test('fails when the lock is lost across the restart (M-8)', () async {
      mac.faults.add('lock-lost-on-reboot');
      expect(await runner().run(reboot: true), E2eExit.rebootPending);

      expect(await runner().resume(), E2eExit.failedRestored);
      expect(report(), contains('Verrou toujours là après le redémarrage'));
    });
  });

  group('Rescuer on a Mac', () {
    test('suspends the cross guardian, then unloads both jobs', () async {
      final before = await mac.snapshot();
      await mac.verroudns(['install']);
      mac.faults.add('engine-hung');

      final result = await Rescuer(mac).run(before: before);

      expect(result.complete, isTrue, reason: result.report);
      expect(result.report, contains('Niveau 3'));
      expect(mac.jobs.values.every((j) => j == null), isTrue);
      expect(mac.pfOn, isFalse);
    });
  });

  group('helpers', () {
    test('kernel sleep and wake times are read from sysctl', () {
      expect(
        parseSysctlTime(
          '{ sec = 1797430713, usec = 131287 } Wed Dec 16 15:18:33 2026\n',
        ),
        DateTime.fromMicrosecondsSinceEpoch(1797430713131287, isUtc: true),
      );
      expect(parseSysctlTime('{ sec = 0, usec = 0 }'), isNull);
      expect(parseSysctlTime(''), isNull);
    });

    test('VPN tunnels: utun, ipsec and ppp interfaces only', () {
      for (final name in const ['utun6', 'ipsec0', 'ppp0']) {
        expect(isVpnTunnel(name), isTrue, reason: name);
      }
      for (final name in const ['en0', 'lo0', 'bridge100', 'utun', 'awdl0']) {
        expect(isVpnTunnel(name), isFalse, reason: name);
      }
    });

    test('lsof: listeners only, with the whole program name', () {
      const output = '''
COMMAND         PID           USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
mDNSResponder   301 _mdnsresponder   12u  IPv4 0x1234567890abcdef      0t0  UDP 127.0.0.1:61000->127.0.0.1:53
verroudns-dev   812           root    8u  IPv4 0x1234567890abcdee      0t0  UDP 127.0.0.1:53
verroudns-dev   812           root    9u  IPv6 0x1234567890abcded      0t0  UDP [::1]:53
verroudns-dev   812           root   10u  IPv4 0x1234567890abcdec      0t0  TCP 127.0.0.1:53 (LISTEN)
verroudns-dev   812           root   11u  IPv6 0x1234567890abcdeb      0t0  TCP [::1]:53 (LISTEN)
''';

      expect(parseLsofListeners(output), [
        'TCP 127.0.0.1:53 : verroudns-dev (PID 812)',
        'TCP [::1]:53 : verroudns-dev (PID 812)',
        'UDP 127.0.0.1:53 : verroudns-dev (PID 812)',
        'UDP [::1]:53 : verroudns-dev (PID 812)',
      ]);
    });

    test('the backup for the rescue keeps static DNS and Firefox keys', () {
      const before = SystemSnapshot(
        adapters: {
          'Wi-Fi': AdapterSnapshot(
            name: 'Wi-Fi',
            ipv4: '9.9.9.9, 1.1.1.1',
            ipv6: '2620:fe::fe',
            isUp: true,
          ),
          'Ethernet': AdapterSnapshot(
            name: 'Ethernet',
            ipv4: '',
            ipv6: '',
            isUp: true,
          ),
        },
        firewallRules: {},
        policies: {
          MacSnapshotKeys.firefoxEnterprise: '1',
          MacSnapshotKeys.firefoxDoh: null,
        },
        services: {},
        paths: {},
        port53: [],
      );

      final backup = macBackupFromSnapshot(before);

      expect(backup.services, {
        'Wi-Fi': ['9.9.9.9', '1.1.1.1', '2620:fe::fe'],
        'Ethernet': <String>[],
      });
      expect(backup.firefoxEnterprise, isTrue);
      expect(backup.firefoxDoh, isFalse);
    });

    test('the watchdog starts at load and after a restart, once', () {
      final plist = watchdogPlistText('/opt/e2e/verroudns-e2e', '/opt/w.log');

      expect(plist, contains('<string>${MacE2eHost.watchdogLabel}</string>'));
      expect(plist, contains('<string>/opt/e2e/verroudns-e2e</string>'));
      expect(plist, contains('<string>watchdog</string>'));
      expect(plist, matches(RegExp(r'<key>RunAtLoad</key>\s*<true/>')));
      expect(plist, matches(RegExp(r'<key>KeepAlive</key>\s*<false/>')));
    });
  });
}
