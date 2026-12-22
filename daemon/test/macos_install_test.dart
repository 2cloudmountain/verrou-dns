@TestOn('mac-os || linux')
library;

import 'dart:io';
import 'dart:math';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_source.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_store.dart';
import 'package:verroudns_daemon/src/storage/state_store.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/install_refused.dart';
import 'package:verroudns_daemon/src/system/macos/launchd.dart';
import 'package:verroudns_daemon/src/system/macos/macos_installer.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/macos/macos_system_adapter.dart';
import 'package:verroudns_daemon/src/system/macos/macos_tools.dart';
import 'package:verroudns_daemon/src/system/macos/macos_uninstaller.dart';
import 'package:verroudns_daemon/src/system/protected_domains.dart';

import 'support/mac_fakes.dart';

/// `install` and the uninstallation on macOS (decision 011 §6–§7), in a
/// temporary folder standing for `/`, with a pretend Mac.
void main() {
  late Directory root;
  late MacLayout layout;
  late FakeMac mac;
  late MacSystemAdapter adapter;
  late File source;

  setUp(() {
    root = Directory.systemTemp.createTempSync('verroudns_macinstall_');
    layout = MacLayout(root: root.path, dev: true);
    mac = FakeMac()..services['Wi-Fi'] = ['192.168.1.1'];
    final paths = layout.dataPaths;
    adapter = MacSystemAdapter(
      network: NetworkSetup(mac),
      store: DynamicStore(mac),
      filter: PacketFilter(mac, anchor: layout.pfAnchor),
      firefox: FirefoxPolicy(mac),
      dnsBackup: paths.dnsBackup,
      scutilBackup: paths.scutilBackup,
      pfToken: paths.pfToken,
      hosts: HostsFile(file: layout.hostsFile, backup: paths.hostsBackup),
      resolverDirectory: layout.resolverDirectory,
    );
    source = File('${root.path}/build/verroudns-dev')
      ..createSync(recursive: true)
      ..writeAsStringSync('binaire');
  });

  tearDown(() => root.deleteSync(recursive: true));

  MacInstaller installer({
    bool root = true,
    String? occupant,
    List<String> leftovers = const [],
    StringBuffer? out,
    File? killSwitch,
    Exception? listError,
  }) => MacInstaller(
    layout: layout,
    environment: MacInstallEnvironment(
      isRoot: () => root,
      sourceExecutable: source,
      port53Occupant: () async => occupant,
      nextDnsLeftovers: () async => leftovers,
      downloadBypassList: () async {
        if (listError case final error?) throw error;
        return BypassList(
          domains: {for (var i = 0; i < 10000; i++) 'd$i.example.com'},
          updatedAt: DateTime.utc(2026, 12, 22),
        );
      },
    ),
    launchd: LaunchdControl(mac),
    commands: mac,
    adapter: adapter,
    out: out ?? StringBuffer(),
    random: Random(1),
    killSwitch: killSwitch,
  );

  group('install', () {
    test('is refused without the anti-bypass list, nothing changed '
        '(decision 024, D12)', () async {
      await expectLater(
        installer(listError: BypassListDownloadException('hôte injoignable'))
            .install(),
        throwsA(
          isA<InstallRefused>().having(
            (e) => e.reasons.single,
            'reason',
            contains('hôte injoignable'),
          ),
        ),
      );
      expect(Directory(layout.dataDir).existsSync(), isFalse);
      expect(File(layout.installedExecutable).existsSync(), isFalse);
    });

    test('replaces a command link that leads nowhere', () async {
      final link = Link(layout.commandLink)
        ..createSync('${root.path}/nowhere', recursive: true);
      await installer().install();
      expect(link.targetSync(), layout.installedExecutable);
    });

    test('refuses with every reason and changes nothing', () async {
      final ks = File('${root.path}/killswitch')..writeAsStringSync('');
      final refused = installer(
        root: false,
        occupant: 'nextdns 12761 UDP 127.0.0.1:53',
        leftovers: ['`nextdns run` est installé'],
        killSwitch: ks,
      ).install();

      await expectLater(
        refused,
        throwsA(
          isA<InstallRefused>().having((e) => e.reasons, 'reasons', [
            contains('sudo'),
            contains('nextdns run'),
            contains('coupe-circuit'),
            contains('port 53'),
          ]),
        ),
      );
      expect(mac.writes, isEmpty);
      expect(Directory(layout.dataDir).existsSync(), isFalse);
    });

    test('refuses when already installed', () async {
      mac.jobs[layout.label(LaunchdJob.engine)] = JobState.running;
      await expectLater(
        installer().install(),
        throwsA(
          isA<InstallRefused>().having(
            (e) => e.reasons.single,
            'reason',
            contains('existe déjà'),
          ),
        ),
      );
    });

    test('installs files, backup and both jobs', () async {
      final out = StringBuffer();
      // Left by an older installation.
      Directory(layout.stateCopyDir).createSync(recursive: true);
      await installer(out: out).install();

      expect(Directory(layout.stateCopyDir).existsSync(), isFalse);
      final paths = layout.dataPaths;
      expect(File(layout.installedExecutable).readAsStringSync(), 'binaire');
      expect(File(layout.spareExecutable).readAsStringSync(), 'binaire');
      expect(Link(layout.commandLink).targetSync(), layout.installedExecutable);
      expect(paths.clientToken.existsSync(), isTrue);
      // The first state comes from install (decision 015, F3).
      expect(paths.state.existsSync(), isTrue);
      expect(StateStore(paths).load().blocks, isEmpty);
      expect(
        BypassListStore(paths.bypassList).load()!.domains,
        hasLength(10000),
      );
      expect(adapter.readBackup().services['Wi-Fi'], ['192.168.1.1']);
      for (final job in LaunchdJob.values) {
        expect(
          File(layout.plistPath(job)).readAsStringSync(),
          launchdPlist(job, layout),
        );
        expect(mac.jobs[layout.label(job)], JobState.running);
      }
      expect(
        mac.calls,
        containsAllInOrder([
          for (final (exe, args) in [
            ('chmod', ['600', paths.state.path]),
            ('chmod', ['711', layout.dataDir]),
            ('chmod', ['644', paths.clientToken.path]),
            ('chmod', ['600', paths.adminToken.path]),
            ('chmod', ['755', paths.logs.path]),
            ('chmod', ['1755', File(layout.installedExecutable).parent.path]),
            ('chown', ['root:wheel', layout.installedExecutable]),
            ('chmod', ['755', layout.installedExecutable]),
            ('chown', ['root:wheel', layout.spareExecutable]),
            ('chmod', ['755', layout.spareExecutable]),
            ('chmod', ['-h', '755', layout.commandLink]),
            (
              'launchctl',
              ['bootstrap', 'system', layout.plistPath(LaunchdJob.guardian)],
            ),
            (
              'launchctl',
              ['bootstrap', 'system', layout.plistPath(LaunchdJob.engine)],
            ),
          ])
            formatCommandLine(exe, args),
        ]),
      );
      // The engine applies the system itself: install changes no DNS.
      expect(mac.services['Wi-Fi'], ['192.168.1.1']);
      expect(out.toString(), contains('5/5'));
    });

    test('a failing step undoes the others, in reverse order', () async {
      mac.failing.add(
        'launchctl bootstrap system ${layout.plistPath(LaunchdJob.engine)}',
      );
      final out = StringBuffer();

      await expectLater(installer(out: out).install(), throwsStateError);

      expect(mac.jobs, isEmpty);
      for (final job in LaunchdJob.values) {
        expect(File(layout.plistPath(job)).existsSync(), isFalse);
      }
      expect(File(layout.installedExecutable).existsSync(), isFalse);
      expect(
        FileSystemEntity.typeSync(layout.commandLink, followLinks: false),
        FileSystemEntityType.notFound,
      );
      expect(Directory(layout.dataDir).existsSync(), isFalse);
      expect(out.toString(), contains('Retour en arrière'));
      expect(out.toString(), isNot(contains('IMPOSSIBLE')));
    });
  });

  group('uninstall (run by the engine)', () {
    late List<String> detached;
    late List<String> logs;

    setUp(() async {
      await installer().install();
      mac.store[FakeMac.key('VPN')] = ['162.252.172.57'];
      await adapter.enforce();
      File('${layout.dataDir}/api_key').writeAsStringSync('clé-secrète');
      detached = [];
      logs = [];
    });

    MacUninstaller uninstaller() => MacUninstaller(
      system: adapter,
      launchd: LaunchdControl(mac),
      layout: layout,
      now: () => DateTime(2026, 12, 5, 21, 30),
      startDetached: (exe, args) async =>
          detached.add([exe, ...args].join(' ')),
    );

    test(
      'restores the system, removes the jobs, archives without the key',
      () async {
        Directory(layout.stateCopyDir).createSync(recursive: true);
        await uninstaller().call(logs.add);

        expect(Directory(layout.stateCopyDir).existsSync(), isFalse);
        expect(mac.services['Wi-Fi'], ['192.168.1.1']);
        expect(mac.store[FakeMac.key('VPN')], ['162.252.172.57']);
        expect(mac.anchorRules, isEmpty);
        expect(mac.firefox, isEmpty);
        expect(
          mac.jobs.containsKey(layout.label(LaunchdJob.guardian)),
          isFalse,
        );
        for (final job in LaunchdJob.values) {
          expect(File(layout.plistPath(job)).existsSync(), isFalse);
        }

        final archive = Directory(layout.archiveDir('20261205-213000'));
        expect(File('${archive.path}/client.token').existsSync(), isTrue);
        expect(File('${archive.path}/api_key').existsSync(), isFalse);
        expect(
          File('${archive.path}/$kMacUninstallReportName').readAsStringSync(),
          contains('Aucun problème.'),
        );
        expect(Directory(layout.dataDir).existsSync(), isFalse);
        // The engine job goes last, without waiting for our own end.
        expect(detached, [
          '$kLaunchctl bootout system/${layout.label(LaunchdJob.engine)}',
        ]);
      },
    );

    test('a failing restoration is reported, the rest still runs', () async {
      mac.failing.add('pfctl -a');
      await uninstaller().call(logs.add);

      final report = File(
        '${layout.archiveDir('20261205-213000')}/$kMacUninstallReportName',
      ).readAsStringSync();
      expect(report, contains('restauration incomplète : pf'));
      expect(mac.services['Wi-Fi'], ['192.168.1.1']);
      expect(detached, hasLength(1));
    });
  });
}
