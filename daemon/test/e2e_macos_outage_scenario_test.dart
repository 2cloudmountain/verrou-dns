import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/dns/doh_endpoint.dart';
import 'package:verroudns_daemon/src/e2e/e2e_cli.dart';
import 'package:verroudns_daemon/src/e2e/macos_outage_scenario.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';

import 'support/e2e_fakes.dart';

// `verroudns-e2e coupure` on a simulated Mac: no root right, nothing real
// touched. The real one runs in the macOS CI.
void main() {
  late Directory dir;
  late FakeMacosBypassMachine mac;
  late List<String> console;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('verrou_e2e_mac_outage_');
    mac = FakeMacosBypassMachine();
    console = [];
  });

  tearDown(() => dir.deleteSync(recursive: true));

  Future<int> run() => E2eRunner(
    host: mac,
    phases: macosOutagePhases(mac, mac.layout),
    reportDir: dir,
    binaryVersion: 'verroudns 0.0.1 (dev)',
    progress: console.add,
  ).run();

  String report() => File('${dir.path}/rapport.md').readAsStringSync();

  /// Stopped at [check], with the DNS servers given back and the Mac
  /// restored.
  Future<void> expectStoppedAt(String check) async {
    expect(await run(), E2eExit.failedRestored);
    expect(console, contains(allOf(contains('ÉCHEC'), contains(check))));
    expect(mac.upstreamsCut, isFalse);
    expect(mac.installed, isFalse);
  }

  test('an engine that gives its sockets back passes, three outages in a '
      'row', () async {
    expect(await run(), E2eExit.ok, reason: console.join('\n'));
    expect(mac.testAnchorLoads, MacosOutageScenario.outages);
    expect(mac.upstreamsCut, isFalse);
    expect(mac.installed, isFalse);
    expect(report(), contains('40 avant, 70 au plus fort, 40 après'));
  });

  test('only the addresses of Cloudflare and Google are silenced', () async {
    await run();
    final expected = [
      ...DohEndpoint.cloudflare().bootstrapIps,
      ...DohEndpoint.google().bootstrapIps,
    ].join(' ');
    expect(
      mac.testAnchorRules,
      startsWith('table <verrou_muet> const { $expected }'),
    );
    for (final rule in mac.testAnchorRules.trim().split('\n').skip(1)) {
      expect(rule, contains('from <verrou_muet> port 443'));
    }
  });

  test('a leak stops it', () async {
    mac.faults.add('descriptor-leak');
    await expectStoppedAt('Fichiers ouverts redescendus (coupure 1)');
  });

  test(
    'an engine restarted on the way stops it (the leak would be hidden)',
    () async {
      mac.faults.add('engine-restarts');
      await expectStoppedAt('Moteur jamais relancé (coupure 2)');
    },
  );

  test('an engine left at 256 open files stops it', () async {
    mac.engineLog = '';
    await expectStoppedAt('4096 fichiers ouverts autorisés');
  });

  test('DNS servers refusing connections would prove nothing: stops', () async {
    mac.faults.add('upstreams-refuse-tcp');
    await expectStoppedAt('Les serveurs DNS acceptent toujours les connexions');
  });

  test('coupure is in the macOS usage text and refused on Windows', () async {
    expect(e2eUsageMac, contains('verroudns-e2e coupure'));
    final out = StringBuffer();
    expect(
      await runE2eCli(['coupure'], out: out, operatingSystem: 'windows'),
      E2eExit.refused,
    );
  });
}
