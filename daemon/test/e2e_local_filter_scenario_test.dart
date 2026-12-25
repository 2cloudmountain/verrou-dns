import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/e2e/dns_probe.dart';
import 'package:verroudns_daemon/src/e2e/e2e_cli.dart';
import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/local_filter_ops.dart';
import 'package:verroudns_daemon/src/e2e/local_filter_scenario.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';
import 'package:verroudns_daemon/src/e2e/windows_scenario.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';

import 'support/e2e_fakes.dart';

// `verroudns-e2e filtrage` on a simulated machine: nothing real touched.

/// The local filter of the engine, on top of [FakeMachine].
final class FakeLocalFilter implements LocalFilterOps {
  FakeLocalFilter(this.machine) {
    machine
      ..onCommand = _command
      ..onQuery = _query;
  }

  final FakeMachine machine;
  final Set<String> faults = {};
  Set<String> get cut => machine.unreachable;
  String vpn = kDefaultVpnId;
  ({String id, DateTime at})? pending;
  bool listDamaged = false;

  static final String _goodList = jsonEncode({
    'domains': [for (var i = 0; i < kMinBypassListDomains; i++) 'd$i.example'],
  });

  void _tick() {
    final change = pending;
    if (change == null) return;
    if (machine.clock.difference(change.at) < kLockedVpnChangeDelay) return;
    vpn = change.id;
    pending = null;
  }

  CommandOutcome? _command(List<String> a) {
    _tick();
    if (a.first == 'install' && cut.isNotEmpty) {
      return faults.contains('install-offline')
          ? null
          : const CommandOutcome(
              1,
              '',
              'Liste anti-contournement impossible à télécharger',
            );
    }
    if (a.first == 'status' && cut.contains('1.1.1.1')) {
      return const CommandOutcome(0, 'Serveur DNS : Google joignable', '');
    }
    if (a.first != 'vpn') return null;
    if (a[1] == 'cancel') {
      if (!faults.contains('cancel-ignored')) pending = null;
      return CommandOutcome(0, 'VPN autorisé : $vpn', '');
    }
    final locked =
        machine.lockUntil != null && !faults.contains('vpn-lock-ignored');
    if (locked && a[2] != kNoVpnId) {
      pending = (id: a[2], at: machine.clock);
      return const CommandOutcome(0, 'Changement en attente', '');
    }
    vpn = a[2];
    pending = null;
    return CommandOutcome(0, 'VPN autorisé : $vpn', '');
  }

  DnsProbe? _query(String name) {
    _tick();
    final listed =
        LocalFilterScenario.listedNames.contains(name) ||
        kKnownVpns.any((v) => v.domains.contains(name));
    final allowed = vpnById(vpn)?.domains.contains(name) ?? false;
    return listed && !allowed
        ? const DnsProbe(rcode: DnsRcode.nxDomain, addresses: [])
        : null;
  }

  @override
  Future<CommandOutcome> cutServers(List<String> addresses) async {
    cut.addAll(addresses);
    return const CommandOutcome(0, '', '');
  }

  @override
  Future<CommandOutcome> restoreServers(List<String> addresses) async {
    cut.clear();
    return const CommandOutcome(0, '', '');
  }

  int _reads = 0;

  @override
  Future<String?> readBypassList() async {
    if (listDamaged &&
        (_reads++ == 0 || faults.contains('list-not-repaired'))) {
      return '{';
    }
    return _goodList;
  }

  @override
  Future<CommandOutcome> deleteBypassList() async =>
      const CommandOutcome(0, '', '');

  @override
  Future<CommandOutcome> damageBypassList() async {
    listDamaged = true;
    return const CommandOutcome(0, '', '');
  }

  @override
  Future<String?> bypassListWeakness() async =>
      faults.contains('weak-rights') ? '(A;ID;FA;;;BU)' : null;
}

void main() {
  late Directory dir;
  late FakeMachine machine;
  late FakeLocalFilter filter;
  late List<String> console;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('verrou_e2e_filter_');
    machine = FakeMachine();
    filter = FakeLocalFilter(machine);
    console = [];
  });

  tearDown(() => dir.deleteSync(recursive: true));

  Future<int> run() => E2eRunner(
    host: machine,
    phases: LocalFilterScenario(
      WindowsScenario(
        machine,
        WindowsLayout(
          programFiles: r'C:\Program Files',
          programData: r'C:\ProgramData',
          dev: true,
        ),
      ),
      filter,
    ).phases(),
    reportDir: dir,
    binaryVersion: 'verroudns 0.0.1 (dev)',
    progress: console.add,
  ).run();

  test('passes every phase and ends as it started', () async {
    expect(await run(), E2eExit.ok, reason: console.join('\n'));
    final text = File('${dir.path}/rapport.md').readAsStringSync();
    for (final id in ['N-1', 'N-2', 'N-3', 'N-4', 'N-5', 'N-6', 'Z']) {
      expect(text, contains('| $id.'));
    }
    expect(machine.installed, isFalse);
    expect(filter.cut, isEmpty);
  });

  for (final (fault, message) in [
    ('install-offline', 'install refusé'),
    ('vpn-lock-ignored', 'en attente'),
    ('cancel-ignored', 'nordvpn.com bloqué'),
    ('weak-rights', 'root ou SYSTEM seulement'),
    ('list-not-repaired', 'Liste abîmée : fichier rétabli'),
  ]) {
    test('fails on "$fault" and leaves no server cut', () async {
      filter.faults.add(fault);

      expect(await run(), isNot(E2eExit.ok));
      expect(
        console.where((l) => l.contains('ÉCHEC')).first,
        contains(message),
      );
      expect(filter.cut, isEmpty);
    });
  }

  test('the rights of the list must name SYSTEM alone', () {
    const good = 'bypass-list.jsonD:AI(A;ID;FA;;;SY)';
    expect(WindowsLocalFilterOps.sddlWeakness(good), isNull);
    expect(
      WindowsLocalFilterOps.sddlWeakness('$good(A;ID;0x1200a9;;;BU)'),
      isNotNull,
    );
    expect(WindowsLocalFilterOps.sddlWeakness(''), isNotNull);
  });

  test('is refused outside GitHub Actions', () async {
    for (final os in ['windows', 'macos']) {
      final out = StringBuffer();
      expect(
        await runE2eCli(['filtrage'], out: out, operatingSystem: os),
        E2eExit.refused,
      );
      expect('$out', contains('GitHub Actions'));
    }
  }, skip: Platform.environment.containsKey('GITHUB_ACTIONS'));
}
