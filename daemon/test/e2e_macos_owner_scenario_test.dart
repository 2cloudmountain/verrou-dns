import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/e2e/e2e_cli.dart';
import 'package:verroudns_daemon/src/e2e/macos_owner_scenario.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';

import 'support/e2e_fakes.dart';

// The guided run on a real Mac (`verroudns-e2e proprio`) on a simulated
// Mac and a simulated owner: no root right, nothing real touched (CLAUDE.md,
// rule 3).

void main() {
  late Directory dir;
  late FakeMacosBypassMachine mac;
  late List<String> console;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('verrou_e2e_mac_owner_');
    mac = FakeMacosBypassMachine();
    console = [];
  });

  tearDown(() => dir.deleteSync(recursive: true));

  E2eRunner runner() => E2eRunner(
    host: mac,
    phases: macosOwnerPhases(mac, mac.layout),
    reportDir: dir,
    binaryVersion: 'verroudns 0.0.1 (dev)',
    progress: console.add,
  );

  String report() => File('${dir.path}/rapport.md').readAsStringSync();

  /// Does what the questions ask, like the owner would. Surfshark's IKEv2
  /// shows only as a tunnel, never in `scutil --nc list` (2026-12-16).
  void actLikeTheOwner() {
    mac.onAsk = (question) {
      if (question.startsWith('Surfshark en WireGuard')) {
        mac
          ..vpns = ['Surfshark. WireGuard®']
          ..tunnels = ['utun6 (10.14.0.2)']
          ..published['SURFSHARK'] = const ['162.252.172.57'];
      } else if (question.startsWith('Surfshark en IKEv2')) {
        mac
          ..tunnels = ['ipsec0 (10.8.0.2)']
          ..published['SURFSHARK'] = const ['162.252.172.57'];
      } else if (question.startsWith('Déconnecte Surfshark')) {
        mac
          ..vpns = []
          ..tunnels = []
          ..published.remove('SURFSHARK');
      }
    };
  }

  test('guides the owner through Surfshark, sleep and Cold Turkey, then '
      'leaves the Mac as before', () async {
    actLikeTheOwner();
    mac.answers.addAll(['', '', '', '', 'o']);

    final code = await runner().run();

    expect(code, E2eExit.ok, reason: console.join('\n'));
    final text = report();
    for (final id in const ['A.', 'B.', 'C.', 'P-1.', 'P-3.', 'P-4.']) {
      expect(text, contains('| $id'));
    }
    expect(text, contains('P-1 : Surfshark connecté en WireGuard'));
    expect(text, contains('P-1 : Surfshark connecté en IKEv2'));
    expect(text, contains('ipsec0 (10.8.0.2)'));
    expect(text, contains('P-1 : DNS publiés par le VPN (IKEv2) réécrits'));
    expect(text, isNot(contains('P-2')));
    expect(mac.questions.any((q) => q.contains('iPhone')), isFalse);
    expect(text, contains('P-3 : veille de 61 s puis réveil'));
    expect(text, contains('P-4 : Cold Turkey bloque toujours ses sites'));
    expect(text, contains('Points de référence du mode secours joignables'));
    expect(text, contains('Ancres pf des autres outils toujours chargées'));
    expect(mac.questions, hasLength(5));
    expect(mac.installed, isFalse);
    expect(mac.watchdogLead.any((d) => d >= const Duration(hours: 1)), isTrue);
  });

  test('lets the owner skip what he cannot do', () async {
    mac.answers.addAll(['passer', 'passer', 'passer']);

    final code = await runner().run();

    expect(code, E2eExit.ok, reason: console.join('\n'));
    final text = report();
    expect(text, contains('P-1 : Surfshark en WireGuard'));
    expect(text, contains('P-4 : Cold Turkey'));
    expect(text, contains('passé par le propriétaire'));
    expect(mac.questions, hasLength(3));
  });

  test('fails and restores when Surfshark cannot connect', () async {
    mac.answers.add('');

    final code = await runner().run();

    expect(code, E2eExit.failedRestored);
    expect(report(), contains('P-1 : Surfshark connecté en WireGuard'));
    expect(mac.installed, isFalse);
  });

  test('fails when Cold Turkey stopped blocking', () async {
    actLikeTheOwner();
    mac.answers.addAll(['', '', '', '', 'n']);

    final code = await runner().run();

    expect(code, E2eExit.failedRestored);
    expect(report(), contains('P-4 : Cold Turkey bloque toujours'));
  });

  test('tells at once when a local pf rule makes the fallback impossible '
      '(another tool’s pf anchor)', () async {
    mac.faults.add('reference-points-blocked');
    mac.answers.addAll(['passer', 'passer', 'passer']);

    final code = await runner().run();

    expect(code, E2eExit.ok, reason: console.join('\n'));
    expect(report(), contains('IMPOSSIBLE sur cette machine'));
  });

  test('refuses to start while a VPN is connected', () async {
    mac.vpns = ['Surfshark. WireGuard®'];

    final code = await runner().run();

    expect(code, E2eExit.refused);
    expect(mac.installed, isFalse);
  });

  group('CLI', () {
    test('proprio is in the macOS usage text', () {
      expect(e2eUsageMac, contains('verroudns-e2e proprio'));
    });

    test('proprio is refused on Windows', () async {
      final out = StringBuffer();
      final code = await runE2eCli(
        ['proprio'],
        out: out,
        operatingSystem: 'windows',
      );
      expect(code, E2eExit.refused);
      expect(out.toString(), contains('Utilisation'));
    });
  });
}
