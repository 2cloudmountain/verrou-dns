@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/macos/launchd.dart';
import 'package:verroudns_daemon/src/system/macos/macos_files.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/macos/network_watcher.dart';
import 'package:verroudns_daemon/src/update/update_manager.dart';

import 'support/mac_fakes.dart';

/// launchd jobs, the cross guardian and the network watcher on macOS
/// (decision 011 §2, §4, §5). Files live in a temporary folder; launchctl
/// is a fake.
void main() {
  group('layout', () {
    test('dev and final builds share no name', () {
      final dev = MacLayout(dev: true);
      // Explicit: the default follows the build mode (-DVERROU_DEV).
      // ignore: avoid_redundant_argument_values
      final release = MacLayout(dev: false);
      expect(dev.label(LaunchdJob.engine), 'com.verroudns.dev.daemon');
      expect(release.label(LaunchdJob.engine), 'com.verroudns.daemon');
      expect(dev.label(LaunchdJob.guardian), 'com.verroudns.dev.guardian');
      expect(dev.pfAnchor, 'com.apple/verroudns-dev');
      expect(release.pfAnchor, 'com.apple/verroudns');
      expect(
        dev.installedExecutable,
        '/Library/PrivilegedHelperTools/verroudns-dev',
      );
      expect(dev.dataDir, '/Library/Application Support/VerrouDNS-dev');
      expect(dev.commandLink, '/usr/local/bin/verroudns-dev');
      expect(
        dev.spareExecutable,
        '/Library/Application Support/VerrouDNS-dev/bin/verroudns-dev',
      );
    });
  });

  group('plist', () {
    test('runs the installed binary at load, kept alive, logs in logs/', () {
      final layout = MacLayout(dev: true);
      final plist = launchdPlist(LaunchdJob.engine, layout);
      expect(plist, contains('<string>com.verroudns.dev.daemon</string>'));
      expect(
        plist,
        contains(
          '<string>/Library/PrivilegedHelperTools/verroudns-dev</string>\n'
          '    <string>run</string>\n'
          '    <string>--service</string>',
        ),
      );
      expect(plist, contains('<key>RunAtLoad</key>\n  <true/>'));
      expect(plist, contains('<key>KeepAlive</key>\n  <true/>'));
      expect(plist, contains('VerrouDNS-dev/logs/engine.log'));
      expect(plist, isNot(contains('UserName')));
    });

    test("raises the open files limit of both jobs above launchd's 256 "
        '(descriptor leak, 2026-12-21), in a valid plist', () async {
      final layout = MacLayout(dev: true);
      for (final job in LaunchdJob.values) {
        final plist = launchdPlist(job, layout);
        expect(
          plist,
          contains(
            '<key>SoftResourceLimits</key>\n'
            '  <dict>\n'
            '    <key>NumberOfFiles</key>\n'
            '    <integer>4096</integer>\n'
            '  </dict>',
          ),
        );
        if (!Platform.isMacOS) continue;
        final dir = Directory.systemTemp.createTempSync('plist');
        addTearDown(() => dir.deleteSync(recursive: true));
        final file = File('${dir.path}/job.plist')..writeAsStringSync(plist);
        final lint = await Process.run('/usr/bin/plutil', ['-lint', file.path]);
        expect(lint.exitCode, 0, reason: '${lint.stdout}${lint.stderr}');
      }
    });
  });

  group('launchctl output', () {
    test('job state', () {
      expect(
        parseJobState(const CommandResult(113, '', 'Could not find')),
        JobState.absent,
      );
      expect(
        parseJobState(
          const CommandResult(0, 'system/x = {\n\tstate = running\n}', ''),
        ),
        JobState.running,
      );
      expect(
        parseJobState(
          const CommandResult(0, 'system/x = {\n\tstate = not running\n}', ''),
        ),
        JobState.stopped,
      );
    });

    test('disabled labels, both spellings', () {
      expect(
        parseDisabledLabels(
          'disabled services = {\n'
          '\t"com.example.other.daemon" => enabled\n'
          '\t"com.verroudns.dev.daemon" => disabled\n'
          '\t"com.old.style" => true\n'
          '}',
        ),
        {'com.verroudns.dev.daemon', 'com.old.style'},
      );
    });
  });

  group('LaunchdGuard', () {
    late Directory root;
    late MacLayout layout;
    late FakeMac mac;
    late List<String> logs;
    late LaunchdGuard guard;
    const engineLabel = 'com.verroudns.dev.daemon';

    setUp(() {
      root = Directory.systemTemp.createTempSync('verroudns_launchd_');
      layout = MacLayout(root: root.path, dev: true);
      mac = FakeMac()..jobs[engineLabel] = JobState.running;
      logs = [];
      guard = LaunchdGuard(
        launchd: LaunchdControl(mac),
        commands: mac,
        layout: layout,
        log: logs.add,
      );
      File(layout.installedExecutable)
        ..createSync(recursive: true)
        ..writeAsStringSync('binaire');
      File(layout.spareExecutable)
        ..createSync(recursive: true)
        ..writeAsStringSync('binaire');
      File(layout.plistPath(LaunchdJob.engine))
        ..createSync(recursive: true)
        ..writeAsStringSync(launchdPlist(LaunchdJob.engine, layout));
    });

    tearDown(() => root.deleteSync(recursive: true));

    test('a running job with its files: nothing to do', () async {
      await guard.check(LaunchdJob.engine);
      expect(mac.writes, isEmpty);
      expect(logs, isEmpty);
    });

    test('a stopped job is started', () async {
      mac.jobs[engineLabel] = JobState.stopped;
      await guard.check(LaunchdJob.engine);
      expect(mac.calls, contains('launchctl kickstart system/$engineLabel'));
      expect(mac.jobs[engineLabel], JobState.running);
    });

    test('a job booted out is loaded again', () async {
      mac.jobs.remove(engineLabel);
      await guard.check(LaunchdJob.engine);
      expect(mac.jobs[engineLabel], JobState.running);
      expect(
        mac.calls,
        contains(
          'launchctl bootstrap system '
          '${layout.plistPath(LaunchdJob.engine)}',
        ),
      );
    });

    test('a disabled job is enabled, then loaded', () async {
      mac
        ..jobs.remove(engineLabel)
        ..disabledJobs.add(engineLabel);
      await guard.check(LaunchdJob.engine);
      expect(mac.disabledJobs, isEmpty);
      expect(mac.jobs[engineLabel], JobState.running);
    });

    test('a deleted plist and binary are put back', () async {
      File(layout.plistPath(LaunchdJob.engine)).deleteSync();
      File(layout.installedExecutable).deleteSync();
      mac.jobs.remove(engineLabel);

      await guard.check(LaunchdJob.engine);

      expect(
        File(layout.plistPath(LaunchdJob.engine)).readAsStringSync(),
        launchdPlist(LaunchdJob.engine, layout),
      );
      expect(File(layout.installedExecutable).readAsStringSync(), 'binaire');
      expect(
        mac.calls,
        containsAllInOrder([
          'chown root:wheel ${layout.installedExecutable}.new',
          'chmod 755 ${layout.installedExecutable}.new',
        ]),
      );
      expect(mac.calls, contains(startsWith('chmod 644')));
      expect(mac.jobs[engineLabel], JobState.running);
    });

    test('a replaced binary is set aside and put back, once a minute '
        '(decision 015, F14)', () async {
      await guard.check(LaunchdJob.engine);
      File(layout.installedExecutable).writeAsStringSync('patched');
      for (var i = 1; i < LaunchdGuard.filesEvery; i++) {
        await guard.check(LaunchdJob.engine);
      }
      expect(File(layout.installedExecutable).readAsStringSync(), 'patched');

      await guard.check(LaunchdJob.engine);

      expect(File(layout.installedExecutable).readAsStringSync(), 'binaire');
      final aside = File(layout.installedExecutable).parent
          .listSync()
          .where((f) => f.path.contains('.replaced-'))
          .map((f) => File(f.path).readAsStringSync());
      expect(aside, ['patched']);
      expect(logs, contains(contains('binaire remplacé')));
    });

    test('a binary that differs from its spare copy is left alone while an '
        'update is in progress, then put back once it is over', () async {
      final pending = UpdatePaths(layout.dataPaths).pending
        ..createSync(recursive: true)
        ..writeAsStringSync('{}');
      File(layout.installedExecutable).writeAsStringSync('new release');

      await guard.check(LaunchdJob.engine);

      expect(
        File(layout.installedExecutable).readAsStringSync(),
        'new release',
      );
      expect(logs, isNot(contains(contains('binaire remplacé'))));

      pending.deleteSync();
      for (var i = 1; i <= LaunchdGuard.filesEvery; i++) {
        await guard.check(LaunchdJob.engine);
      }
      expect(File(layout.installedExecutable).readAsStringSync(), 'binaire');
    });

    test('an edited plist is rewritten', () async {
      File(layout.plistPath(LaunchdJob.engine))
          .writeAsStringSync('<plist>KeepAlive false</plist>');
      await guard.check(LaunchdJob.engine);
      expect(
        File(layout.plistPath(LaunchdJob.engine)).readAsStringSync(),
        launchdPlist(LaunchdJob.engine, layout),
      );
    });

    test('a plist corrupted with non-UTF-8 bytes is rewritten and the job '
        'is reloaded', () async {
      File(layout.plistPath(LaunchdJob.engine))
          .writeAsBytesSync([0xFF, 0xFE, 0x00]);
      mac.jobs.remove(engineLabel);

      await guard.check(LaunchdJob.engine);

      expect(
        File(layout.plistPath(LaunchdJob.engine)).readAsStringSync(),
        launchdPlist(LaunchdJob.engine, layout),
      );
      expect(mac.jobs[engineLabel], JobState.running);
    });

    test('nothing is done while uninstalling', () async {
      mac.jobs.remove(engineLabel);
      layout.dataPaths.uninstalling
        ..createSync(recursive: true)
        ..writeAsStringSync('');
      await guard.check(LaunchdJob.engine);
      expect(mac.calls, isEmpty);
    });

    test('an `uninstalling` file left behind is deleted and the guard works '
        'again (2026-12-22)', () async {
      // As on the owner's Mac: a plist written by an older version.
      File(layout.plistPath(LaunchdJob.engine)).writeAsStringSync('<old/>');
      layout.dataPaths.uninstalling
        ..createSync(recursive: true)
        ..writeAsStringSync('')
        ..setLastModifiedSync(
          DateTime.now().subtract(const Duration(minutes: 16)),
        );
      await guard.check(LaunchdJob.engine);
      expect(layout.dataPaths.uninstalling.existsSync(), isFalse);
      expect(logs, contains(contains('oublié')));
      expect(
        File(layout.plistPath(LaunchdJob.engine)).readAsStringSync(),
        launchdPlist(LaunchdJob.engine, layout),
      );
    });
    test('a missing spare copy is logged, never thrown', () async {
      File(layout.installedExecutable).deleteSync();
      File(layout.spareExecutable).deleteSync();
      await guard.check(LaunchdJob.engine);
      expect(logs.single, contains('copie de secours absente'));
    });
  });

  group('NetworkWatcher (with /bin/sh in place of scutil)', () {
    test('notifications close together give one call', () async {
      var calls = 0;
      final watcher = NetworkWatcher(
        onChange: () => calls++,
        executable: '/bin/sh',
        arguments: const ['-c', _twoNotifications],
        script: 'go\n',
        debounce: const Duration(milliseconds: 100),
      );
      await watcher.start();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await watcher.stop();
      expect(calls, 1);
    });

    test('the watching process is started again when it ends', () async {
      var calls = 0;
      final logs = <String>[];
      final watcher = NetworkWatcher(
        onChange: () => calls++,
        executable: '/bin/sh',
        arguments: const ['-c', 'echo "notification callback"'],
        debounce: const Duration(milliseconds: 20),
        restartDelay: const Duration(milliseconds: 100),
        log: logs.add,
      );
      await watcher.start();
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await watcher.stop();
      expect(calls, greaterThanOrEqualTo(2));
      expect(logs, contains(contains('relance')));
    });

    test('nothing is called after stop', () async {
      var calls = 0;
      final watcher = NetworkWatcher(
        onChange: () => calls++,
        executable: '/bin/sh',
        arguments: const ['-c', 'sleep 0.2; echo "changed"; sleep 30'],
        debounce: const Duration(milliseconds: 20),
      );
      await watcher.start();
      await watcher.stop();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(calls, 0);
    });
  });

  group('files of the data folder at each start', () {
    late Directory root;
    late MacLayout layout;
    late FakeMac mac;
    late List<String> logs;

    setUp(() {
      root = Directory.systemTemp.createTempSync('verroudns_files_');
      layout = MacLayout(dev: true, root: root.path);
      mac = FakeMac();
      logs = [];
      File(layout.installedExecutable)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('binary');
      Directory(layout.dataDir).createSync(recursive: true);
    });
    tearDown(() => root.deleteSync(recursive: true));

    test('a folder made again gets the rights of the installation and its '
        'spare binary', () async {
      await repairMacFiles(layout, mac, logs.add);

      expect(mac.calls, contains(contains('chmod 711 "${layout.dataDir}"')));
      expect(
        mac.calls,
        contains(contains('chmod 644 "${layout.dataPaths.clientToken.path}"')),
      );
      expect(
        mac.calls,
        contains(contains('chmod 600 "${layout.dataPaths.adminToken.path}"')),
      );
      expect(layout.dataPaths.logs.existsSync(), isTrue);
      expect(File(layout.spareExecutable).readAsStringSync(), 'binary');
      expect(logs, [contains('Copie de secours du binaire')]);
    });

    test('a spare binary in place is left alone', () async {
      final spare = File(layout.spareExecutable)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('spare');

      await repairMacFiles(layout, mac, logs.add);

      expect(spare.readAsStringSync(), 'spare');
      expect(logs, isEmpty);
    });
  });
}

/// Waits for the script on stdin, then prints two notification lines.
const _twoNotifications =
    'read x; echo "notification callback"; echo "changed key [0]"; sleep 30';
