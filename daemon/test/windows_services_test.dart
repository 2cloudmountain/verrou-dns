@TestOn('windows')
library;

import 'dart:io';
import 'dart:math';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_source.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_store.dart';
import 'package:verroudns_daemon/src/storage/state_store.dart';
import 'package:verroudns_daemon/src/system/protected_domains.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';
import 'package:verroudns_daemon/src/system/windows/service_guard.dart';
import 'package:verroudns_daemon/src/system/windows/windows_api.dart';
import 'package:verroudns_daemon/src/system/windows/windows_cli.dart';
import 'package:verroudns_daemon/src/system/windows/windows_installer.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';
import 'package:verroudns_daemon/src/system/windows/windows_system_adapter.dart';
import 'package:verroudns_daemon/src/system/windows/windows_uninstaller.dart';
import 'package:verroudns_daemon/src/system/windows/winsw.dart';
import 'package:verroudns_daemon/src/update/update_manager.dart';

import 'support/windows_fakes.dart';

/// Guardian, uninstaller and installer on fakes and temporary folders that
/// stand for `Program Files` and `ProgramData`: no service, no ACL and no
/// network setting of the machine is touched.
void main() {
  test('the emergency task suspends the cross guardian before stopping both '
      'services (each restarts the other within 5 s), as in the checklist', () {
    final dev = WindowsLayout(
      programFiles: r'C:\Program Files',
      programData: r'C:\ProgramData',
      dev: true,
    );
    final command = emergencyStopCommand(dev);
    expect(
      command,
      r'cmd.exe /c type nul > C:\ProgramData\VerrouDNS-dev\uninstalling '
      '& sc.exe stop VerrouDNS-dev-Guardian & sc.exe stop VerrouDNS-dev',
    );
  });

  late Directory root;
  late WindowsLayout layout;
  late FakeServices services;
  late FakeCommands commands;

  String engine() => layout.engineService;
  String guardian() => layout.guardianService;

  /// Answers like WinSW: `<service>.exe install` registers the service.
  void winswRegisters() {
    commands.onRun = (executable, arguments) {
      for (final name in [engine(), guardian()]) {
        if (executable == layout.wrapperExe(name)) {
          if (arguments.first == 'install') {
            services.states[name] = ServiceState.stopped;
          } else if (arguments.first == 'uninstall') {
            services.states.remove(name);
          }
        }
      }
      return const CommandResult(0, '', '');
    };
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('verroudns_winsvc_');
    final pf = Directory('${root.path}\\Program Files')..createSync();
    final pd = Directory('${root.path}\\ProgramData')..createSync();
    layout = WindowsLayout(
      programFiles: pf.path,
      programData: pd.path,
      dev: true,
    );
    services = FakeServices();
    commands = FakeCommands();
  });

  tearDown(() async {
    if (root.existsSync()) await root.delete(recursive: true);
  });

  group('winswXml', () {
    test('runs the installed binary as an automatic service', () {
      final xml = winswXml(VerrouService.engine, layout);
      expect(xml, contains('<id>VerrouDNS-dev</id>'));
      expect(xml, contains(layout.installedExecutable));
      expect(xml, contains('run --service'));
      expect(xml, contains('<startmode>Automatic</startmode>'));
      expect(xml, contains(layout.dataPaths.logs.path));
    });

    test('the guardian runs the guardian command', () {
      final xml = winswXml(VerrouService.guardian, layout);
      expect(xml, contains('<id>VerrouDNS-dev-Guardian</id>'));
      expect(xml, contains('<arguments>guardian</arguments>'));
    });
  });

  group('ServiceGuard', () {
    late List<String> logs;
    late ServiceGuard guard;
    late FakeRegistry registry;
    var trusted = true;

    setUp(() {
      logs = [];
      trusted = true;
      registry = FakeRegistry();
      guard = ServiceGuard(
        services: services,
        commands: commands,
        layout: layout,
        registry: registry,
        verifyWinsw: (file) async =>
            trusted && file.existsSync() && file.readAsStringSync() == 'winsw',
        hashFile: (file) async =>
            file.existsSync() ? file.readAsStringSync() : null,
        log: logs.add,
      );
    });

    /// The registry values WinSW writes for a healthy service.
    void healthyKey(String name) {
      final key = ServiceGuard.serviceKey(name);
      registry
        ..set(key, 'Start', ServiceGuard.autoStart)
        ..set(key, 'ImagePath', '"${layout.wrapperExe(name)}"')
        ..set(key, 'ObjectName', 'LocalSystem');
    }

    /// Spare copies and installed files, all as `install` leaves them.
    void installedFiles(VerrouService service) {
      final bin = layout.dataPaths.bin..createSync(recursive: true);
      File('${bin.path}\\${layout.executableName}').writeAsStringSync('exe');
      File('${bin.path}\\${WindowsLayout.winswFileName}')
          .writeAsStringSync('winsw');
      final name = service.nameIn(layout);
      File(layout.installedExecutable)
        ..createSync(recursive: true)
        ..writeAsStringSync('exe');
      File(layout.wrapperExe(name)).writeAsStringSync('winsw');
      File(layout.wrapperXml(name))
          .writeAsStringSync(winswXml(service, layout));
    }

    group('configuration and files (decision 015, F7, F14)', () {
      test('a healthy running service is left alone', () async {
        services.states[engine()] = ServiceState.running;
        healthyKey(engine());
        installedFiles(VerrouService.engine);

        await guard.check(VerrouService.engine);

        expect(registry.writes, isEmpty);
        expect(logs, isEmpty);
        expect(services.calls, isEmpty);
      });

      test('puts back a disabled start, another program or account', () async {
        services.states[engine()] = ServiceState.running;
        installedFiles(VerrouService.engine);
        final key = ServiceGuard.serviceKey(engine());
        registry
          ..set(key, 'Start', 4)
          ..set(key, 'ImagePath', r'C:\evil.exe')
          ..set(key, 'ObjectName', r'NT AUTHORITY\LocalService');

        await guard.check(VerrouService.engine);

        expect(registry.read(key, 'Start'), ServiceGuard.autoStart);
        expect(
          registry.read(key, 'ImagePath'),
          '"${layout.wrapperExe(engine())}"',
        );
        expect(registry.read(key, 'ObjectName'), 'LocalSystem');
        expect(logs.single, contains('configuration du service'));
      });

      test('accepts the program path without quotes or in another case', () {
        healthyKey(engine());
        registry.set(
          ServiceGuard.serviceKey(engine()),
          'ImagePath',
          layout.wrapperExe(engine()).toUpperCase(),
        );

        guard.repairConfiguration(VerrouService.engine);

        expect(registry.writes, isEmpty);
      });

      test('puts back a replaced binary, WinSW or XML, keeping the replaced '
          'file aside', () async {
        services.states[engine()] = ServiceState.running;
        healthyKey(engine());
        installedFiles(VerrouService.engine);
        File(layout.installedExecutable).writeAsStringSync('patched');
        File(layout.wrapperExe(engine())).writeAsStringSync('other');
        File(layout.wrapperXml(engine())).writeAsStringSync('<service/>');

        await guard.check(VerrouService.engine);

        expect(File(layout.installedExecutable).readAsStringSync(), 'exe');
        expect(File(layout.wrapperExe(engine())).readAsStringSync(), 'winsw');
        expect(
          File(layout.wrapperXml(engine())).readAsStringSync(),
          winswXml(VerrouService.engine, layout),
        );
        final aside = Directory(layout.installDir)
            .listSync()
            .where((f) => f.path.contains('.replaced-'))
            .map((f) => File(f.path).readAsStringSync());
        expect(aside, unorderedEquals(['patched', 'other']));
      });

      test('leaves a binary that differs from its spare copy alone while an '
          'update is in progress', () async {
        services.states[engine()] = ServiceState.running;
        healthyKey(engine());
        installedFiles(VerrouService.engine);
        UpdatePaths(layout.dataPaths).pending
          ..createSync(recursive: true)
          ..writeAsStringSync('{}');
        File(layout.installedExecutable).writeAsStringSync('new release');

        await guard.check(VerrouService.engine);

        expect(
          File(layout.installedExecutable).readAsStringSync(),
          'new release',
        );
      });

      test('puts back a WinSW XML corrupted with non-UTF-8 bytes and still '
          'restarts the stopped service', () async {
        services.states[engine()] = ServiceState.stopped;
        healthyKey(engine());
        installedFiles(VerrouService.engine);
        File(layout.wrapperXml(engine())).writeAsBytesSync([0xFF, 0xFE, 0x00]);

        await guard.check(VerrouService.engine);

        expect(
          File(layout.wrapperXml(engine())).readAsStringSync(),
          winswXml(VerrouService.engine, layout),
        );
        expect(services.states[engine()], ServiceState.running);
      });

      test('compares the files once a minute only', () async {
        services.states[engine()] = ServiceState.running;
        healthyKey(engine());
        installedFiles(VerrouService.engine);
        await guard.check(VerrouService.engine);
        File(layout.installedExecutable).writeAsStringSync('patched');

        for (var i = 1; i < ServiceGuard.filesEvery; i++) {
          await guard.check(VerrouService.engine);
        }
        expect(File(layout.installedExecutable).readAsStringSync(), 'patched');

        await guard.check(VerrouService.engine);
        expect(File(layout.installedExecutable).readAsStringSync(), 'exe');
      });
    });

    void spareCopies() {
      final bin = layout.dataPaths.bin..createSync(recursive: true);
      File('${bin.path}\\${layout.executableName}').writeAsStringSync('exe');
      File('${bin.path}\\${WindowsLayout.winswFileName}')
          .writeAsStringSync('winsw');
    }

    test('leaves a running service alone', () async {
      services.states[engine()] = ServiceState.running;
      await guard.check(VerrouService.engine);
      expect(services.calls, isEmpty);
      expect(commands.calls, isEmpty);
    });

    test('starts a stopped service', () async {
      services.states[engine()] = ServiceState.stopped;
      await guard.check(VerrouService.engine);
      expect(services.calls, ['start ${engine()}']);
      expect(services.states[engine()], ServiceState.running);
    });

    test('does nothing while the uninstalling file exists', () async {
      services.states[engine()] = ServiceState.stopped;
      layout.dataPaths.uninstalling
        ..createSync(recursive: true)
        ..writeAsStringSync('');
      await guard.check(VerrouService.engine);
      expect(services.calls, isEmpty);
    });

    test('an `uninstalling` file left behind is deleted and the guard works '
        'again (2026-12-22)', () async {
      services.states[engine()] = ServiceState.stopped;
      layout.dataPaths.uninstalling
        ..createSync(recursive: true)
        ..writeAsStringSync('')
        ..setLastModifiedSync(
          DateTime.now().subtract(const Duration(minutes: 16)),
        );
      await guard.check(VerrouService.engine);
      expect(layout.dataPaths.uninstalling.existsSync(), isFalse);
      expect(services.states[engine()], ServiceState.running);
    });

    test('reinstalls a missing service from the spare copies', () async {
      spareCopies();
      winswRegisters();
      await guard.check(VerrouService.engine);

      expect(File(layout.installedExecutable).readAsStringSync(), 'exe');
      expect(File(layout.wrapperExe(engine())).readAsStringSync(), 'winsw');
      expect(
        File(layout.wrapperXml(engine())).readAsStringSync(),
        winswXml(VerrouService.engine, layout),
      );
      expect(commands.calls, [
        [layout.wrapperExe(engine()), 'install'],
        ['powershell.exe', ...serviceKeyAclArguments(engine())],
        ['sc.exe', 'sdset', engine(), kServiceSddl],
      ]);
      expect(services.states[engine()], ServiceState.running);
    });

    test('refuses a modified WinSW spare copy and never throws', () async {
      spareCopies();
      trusted = false;
      await guard.check(VerrouService.engine);
      expect(commands.calls, isEmpty);
      expect(services.states, isEmpty);
      expect(logs.last, contains('WinSW'));
    });

    test('logs a missing spare copy and retries later', () async {
      await guard.check(VerrouService.guardian);
      expect(commands.calls, isEmpty);
      expect(logs.last, contains('copie de secours absente'));
    });
  });

  group('WindowsUninstaller', () {
    late DryRunSystemAdapter system;
    late List<String> logs;
    final now = DateTime(2026, 12, 3, 14, 5, 9);

    setUp(() {
      system = DryRunSystemAdapter();
      logs = [];
      final data = layout.dataPaths;
      data.directory.createSync(recursive: true);
      data.state.writeAsStringSync('{"state":1}');
      File('${data.directory.path}\\api_key.dpapi').writeAsStringSync('k');
      data.bin.createSync();
      File('${data.bin.path}\\verroudns.exe').writeAsStringSync('exe');
      data.logs.createSync();
      File('${data.logs.path}\\engine.log').writeAsStringSync('log');
      services.states[engine()] = ServiceState.running;
      services.states[guardian()] = ServiceState.running;
    });

    WindowsUninstaller uninstaller(SystemAdapter adapter) => WindowsUninstaller(
      system: adapter,
      services: services,
      commands: commands,
      layout: layout,
      now: () => now,
      stopTimeout: const Duration(seconds: 2),
    );

    Directory archive() => Directory(layout.archiveDir('20261203-140509'));

    test(
      'restores the system, removes the services, archives the data',
      () async {
        await uninstaller(system)(logs.add);

        expect(system.actions.single, contains('restaurerait'));
        expect(services.calls, [
          'stop ${guardian()}',
          'delete ${guardian()}',
          'delete ${engine()}',
        ]);
        expect(services.states, isEmpty);
        final kept = archive();
        expect(
          File('${kept.path}\\state.json').readAsStringSync(),
          '{"state":1}',
        );
        expect(File('${kept.path}\\logs\\engine.log').existsSync(), isTrue);
        expect(File('${kept.path}\\api_key.dpapi').existsSync(), isFalse);
        expect(Directory('${kept.path}\\bin').existsSync(), isFalse);
        expect(
          File('${kept.path}\\$kUninstallReportName').readAsStringSync(),
          contains('Aucun problème.'),
        );
        expect(commands.calls.map((c) => [c[0], c[1]]), [
          ['icacls.exe', kept.path],
          ['icacls.exe', layout.dataDir],
        ]);
        expect(layout.dataPaths.directory.listSync(), isEmpty);
      },
    );

    test('a failed restore is reported and the uninstall goes on', () async {
      final failing = _FailingRestore();
      await uninstaller(failing)(logs.add);

      expect(services.states, isEmpty);
      expect(
        File('${archive().path}\\$kUninstallReportName').readAsStringSync(),
        allOf(contains('restauration incomplète'), contains('pare-feu')),
      );
    });

    test(
      'marks the engine for deletion even when the guardian is gone',
      () async {
        services.states.remove(guardian());
        await uninstaller(system)(logs.add);
        expect(services.calls, ['delete ${engine()}']);
      },
    );
  });

  group('WindowsInstaller', () {
    late File source;
    late FakeRegistry registry;
    late StringBuffer out;
    var admin = true;
    String? occupant;
    var winswTrusted = true;
    File? killSwitch;

    setUp(() {
      final build = Directory('${root.path}\\build')..createSync();
      source = File('${build.path}\\verroudns-dev.exe')
        ..writeAsStringSync('exe');
      File('${build.path}\\${WindowsLayout.winswFileName}')
          .writeAsStringSync('winsw');
      registry = FakeRegistry();
      out = StringBuffer();
      admin = true;
      occupant = null;
      winswTrusted = true;
      killSwitch = File('${root.path}\\killswitch');
    });

    WindowsInstaller installer({Exception? listError}) => WindowsInstaller(
      layout: layout,
      environment: InstallEnvironment(
        isAdmin: () => admin,
        sourceExecutable: source,
        port53Occupant: () async => occupant,
        downloadBypassList: () async {
          if (listError case final error?) throw error;
          return BypassList(
            domains: {for (var i = 0; i < 10000; i++) 'd$i.example.com'},
            updatedAt: DateTime.utc(2026, 12, 22),
          );
        },
        verifyWinsw: (_) async => winswTrusted,
      ),
      services: services,
      commands: commands,
      adapter: WindowsSystemAdapter(
        network: FakeNetwork(registry),
        registry: registry,
        commands: commands,
        dnsBackup: layout.dataPaths.dnsBackup,
        hosts: HostsFile(
          file: File('${layout.dataPaths.directory.path}/hosts'),
          backup: layout.dataPaths.hostsBackup,
        ),
        rulePrefixName: layout.baseName,
      ),
      out: out,
      random: Random(1),
      killSwitch: killSwitch,
    );

    test('refuses with every reason and changes nothing', () async {
      admin = false;
      occupant = '127.0.0.1 (busy)';
      winswTrusted = false;
      killSwitch!.writeAsStringSync('');
      services.states['NextDNSService'] = ServiceState.running;
      Directory(layout.installDir).createSync();

      await expectLater(
        installer().install(),
        throwsA(
          isA<InstallRefused>().having((e) => e.reasons, 'reasons', [
            contains('administrateur'),
            contains('NextDNSService'),
            contains(layout.installDir),
            contains('coupe-circuit'),
            contains('WinSW'),
            contains('port 53'),
          ]),
        ),
      );
      expect(commands.calls, isEmpty);
      expect(Directory(layout.dataDir).existsSync(), isFalse);
    });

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
      expect(commands.calls, isEmpty);
      expect(Directory(layout.dataDir).existsSync(), isFalse);
    });

    test('refuses dart run (the binary must be compiled)', () async {
      source = File('${root.path}\\dart.exe')..writeAsStringSync('');
      await expectLater(
        installer().checkPrerequisites(),
        throwsA(
          isA<InstallRefused>().having(
            (e) => e.reasons.single,
            'reason',
            contains('dart run'),
          ),
        ),
      );
    });

    test('installs both services, then protects them', () async {
      winswRegisters();
      await installer().install();

      final paths = layout.dataPaths;
      expect(File(layout.installedExecutable).readAsStringSync(), 'exe');
      expect(File('${paths.bin.path}\\verroudns.exe').existsSync(), isTrue);
      expect(
        File('${paths.bin.path}\\${WindowsLayout.winswFileName}').existsSync(),
        isTrue,
      );
      expect(paths.clientToken.existsSync(), isTrue);
      expect(paths.bypassList.existsSync(), isTrue);
      expect(paths.dnsBackup.existsSync(), isTrue);
      // The first state comes from install (decision 015, F3).
      expect(StateStore(paths).load().blocks, isEmpty);
      expect(paths.state.existsSync(), isTrue);
      expect(services.states, {
        engine(): ServiceState.running,
        guardian(): ServiceState.running,
      });

      final programs = commands.calls.map((c) => c.first).toList();
      expect(programs, [
        'icacls.exe',
        'icacls.exe',
        'icacls.exe',
        'icacls.exe',
        'icacls.exe',
        layout.wrapperExe(engine()),
        layout.wrapperExe(guardian()),
        'powershell.exe',
        'powershell.exe',
        'sc.exe',
        'sc.exe',
      ]);
      expect(commands.calls.last, [
        'sc.exe',
        'sdset',
        guardian(),
        kServiceSddl,
      ]);
    });

    test('grants the Users their files before handing the folder to SYSTEM '
        '(the Administrators lose the right to change its ACLs)', () async {
      winswRegisters();
      await installer().install();

      final paths = layout.dataPaths;
      final acls = commands.calls
          .where((c) => c.first == 'icacls.exe')
          .map((c) => c.take(3).join(' '))
          .toList();
      expect(acls, [
        'icacls.exe ${paths.clientToken.path} /grant',
        'icacls.exe ${paths.adminToken.path} /grant',
        'icacls.exe ${paths.logs.path} /grant',
        'icacls.exe ${layout.dataDir} /inheritance:r',
        'icacls.exe ${layout.dataDir} /setowner',
      ]);
      // admin.token: the Administrators, never the Users (decision 015, F5).
      expect(
        commands.calls.firstWhere((c) => c.contains(paths.adminToken.path)),
        [
          'icacls.exe',
          paths.adminToken.path,
          '/grant',
          '*S-1-5-32-544:R',
          '/Q',
        ],
      );
      expect(paths.adminToken.readAsStringSync(), hasLength(64));
    });

    /// `schtasks /run` stands for SYSTEM: it deletes the data folder when
    /// [deletes] is true. Other commands go to the previous handler.
    void systemTask({bool deletes = true}) {
      final previous = commands.onRun!;
      commands.onRun = (executable, arguments) {
        if (executable == 'schtasks.exe') {
          if (deletes && arguments.first == '/run') {
            Directory(layout.dataDir).deleteSync(recursive: true);
          }
          return const CommandResult(0, '', '');
        }
        return previous(executable, arguments);
      };
    }

    /// Fails the `icacls` call whose arguments start with [prefix].
    void icaclsFails(List<String> prefix) {
      final previous = commands.onRun!;
      commands.onRun = (executable, arguments) {
        if (executable == 'icacls.exe' &&
            arguments.take(prefix.length).join(' ') == prefix.join(' ')) {
          return const CommandResult(5, '', 'Accès refusé.');
        }
        return previous(executable, arguments);
      };
    }

    List<String> schtasks() => commands.calls
        .where((c) => c.first == 'schtasks.exe')
        .map((c) => c.skip(1).join(' '))
        .toList();

    test('has SYSTEM delete the data folder through a one-shot task when '
        'its lock-down fails halfway (an administrator cannot take it '
        'back)', () async {
      winswRegisters();
      systemTask();
      icaclsFails([layout.dataDir, '/setowner']);

      await expectLater(installer().install(), throwsStateError);

      final task = '${layout.baseName}-cleanup';
      final rmdir = 'cmd.exe /c rmdir /s /q ${layout.dataDir}';
      expect(schtasks(), [
        '/create /ru SYSTEM /sc once /st 00:00 /f /tn $task /tr $rmdir',
        '/run /tn $task',
        '/delete /tn $task /f',
      ]);
      expect(
        commands.calls.where(
          (c) => c.first == 'icacls.exe' && c.contains(kAdministratorsSid),
        ),
        isEmpty,
      );
      expect(Directory(layout.installDir).existsSync(), isFalse);
      expect(Directory(layout.dataDir).existsSync(), isFalse);
      expect(out.toString(), contains('défait : dossier de données'));
      expect(out.toString(), isNot(contains('IMPOSSIBLE')));
    });

    test('deletes the data folder itself when a step fails before its '
        'lock-down', () async {
      winswRegisters();
      systemTask();
      icaclsFails([layout.dataPaths.logs.path]);

      await expectLater(installer().install(), throwsStateError);

      expect(schtasks(), isEmpty);
      expect(Directory(layout.dataDir).existsSync(), isFalse);
      expect(out.toString(), isNot(contains('IMPOSSIBLE')));
    });

    test('says the data folder could not be undone when SYSTEM leaves it, '
        'and still deletes the task', () async {
      winswRegisters();
      systemTask(deletes: false);
      icaclsFails([layout.dataDir, '/setowner']);

      await expectLater(
        WindowsInstaller(
          layout: layout,
          environment: installer().environment,
          services: services,
          commands: commands,
          adapter: installer().adapter,
          out: out,
          random: Random(1),
          killSwitch: killSwitch,
          systemDeleteTimeout: const Duration(milliseconds: 300),
        ).install(),
        throwsStateError,
      );

      expect(schtasks().last, startsWith('/delete'));
      expect(Directory(layout.dataDir).existsSync(), isTrue);
      expect(
        out.toString(),
        contains('IMPOSSIBLE de défaire « dossier de données »'),
      );
    });

    test('undoes every step in reverse order when a step fails', () async {
      winswRegisters();
      systemTask();
      final register = commands.onRun!;
      commands.onRun = (executable, arguments) {
        if (executable == layout.wrapperExe(guardian()) &&
            arguments.first == 'install') {
          return const CommandResult(1, '', 'refused');
        }
        return register(executable, arguments);
      };

      await expectLater(installer().install(), throwsStateError);

      // The adapter's own commands (firewall) are left out.
      final after = commands.calls
          .skipWhile((c) => c.first != layout.wrapperExe(guardian()))
          .where((c) => !c.first.toLowerCase().startsWith('powershell'))
          .map((c) => c.take(3).join(' '))
          .toList();
      expect(after, [
        '${layout.wrapperExe(guardian())} install',
        '${layout.wrapperExe(engine())} stop',
        '${layout.wrapperExe(engine())} uninstall',
        'schtasks.exe /create /ru',
        'schtasks.exe /run /tn',
        'schtasks.exe /delete /tn',
      ]);
      expect(services.states, isEmpty);
      expect(Directory(layout.installDir).existsSync(), isFalse);
      expect(Directory(layout.dataDir).existsSync(), isFalse);
      expect(out.toString(), contains('défait : réglages du système'));
    });
  });
}

/// A restore that leaves a firewall rule behind.
final class _FailingRestore implements SystemAdapter {
  @override
  String get label => 'failing';

  @override
  Set<String> protectedDomains = const {};

  @override
  String? get warning => null;

  @override
  Future<List<String>> enforce() async => const [];

  @override
  Future<void> restore() async =>
      throw SystemAdapterException(['pare-feu : règle restée']);
}
