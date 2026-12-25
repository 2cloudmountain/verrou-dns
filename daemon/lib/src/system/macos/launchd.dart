import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/system/binary_files.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/file_hash.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/open_file_limit.dart';
import 'package:verroudns_daemon/src/system/uninstall_marker.dart';
import 'package:verroudns_daemon/src/update/update_manager.dart';

// The two LaunchDaemons and the cross guardian on macOS (decision 011 §2
// and §5).

const String kLaunchctl = '/bin/launchctl';

/// Exit code of `launchctl print` for a service that is not loaded.
const int kLaunchctlNotFound = 113;

/// Open files allowed to each job. launchd's default (256) was reached by
/// a descriptor leak (2026-12-21); a leak is fixed in the code, this only
/// gives room to bursts. Takes effect when launchd loads the plist again
/// (install, reboot); [raiseOpenFileLimit] does not wait for that.
const int kLaunchdNumberOfFiles = kOpenFileLimit;

/// The plist of [job] (root:wheel 644 in `/Library/LaunchDaemons`).
String launchdPlist(LaunchdJob job, MacLayout layout) {
  String esc(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
  final arguments = [layout.installedExecutable, ...job.arguments];
  return '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${esc(layout.label(job))}</string>
  <key>ProgramArguments</key>
  <array>
${[for (final a in arguments) '    <string>${esc(a)}</string>'].join('\n')}
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>5</integer>
  <key>SoftResourceLimits</key>
  <dict>
    <key>NumberOfFiles</key>
    <integer>$kLaunchdNumberOfFiles</integer>
  </dict>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>${esc(layout.jobLog(job))}</string>
  <key>StandardErrorPath</key>
  <string>${esc(layout.jobLog(job))}</string>
</dict>
</plist>
''';
}

/// State of a launchd job.
enum JobState {
  /// Not loaded (`launchctl print` answers 113).
  absent,

  /// Loaded, not running.
  stopped,
  running,
}

/// `state = running` in `launchctl print system/<label>`.
JobState parseJobState(CommandResult result) {
  if (result.exitCode == kLaunchctlNotFound) return JobState.absent;
  if (!result.ok) {
    throw StateError('launchctl print : $result');
  }
  return RegExp(
        r'^\s*state = running\s*$',
        multiLine: true,
      ).hasMatch(result.stdout)
      ? JobState.running
      : JobState.stopped;
}

/// Labels shown as disabled by `launchctl print-disabled system`
/// (`"label" => disabled`, or `=> true` on older systems).
Set<String> parseDisabledLabels(String output) => {
  for (final m in RegExp(r'"([^"]+)" => (disabled|true)\b').allMatches(output))
    m[1]!,
};

/// launchd in the system domain, through `launchctl`.
final class LaunchdControl {
  LaunchdControl(this.commands);

  final CommandRunner commands;

  Future<JobState> state(String label) async =>
      parseJobState(await commands.run(kLaunchctl, ['print', 'system/$label']));

  Future<bool> isDisabled(String label) async {
    final result = await commands.run(kLaunchctl, ['print-disabled', 'system']);
    if (!result.ok) throw StateError('launchctl print-disabled : $result');
    return parseDisabledLabels(result.stdout).contains(label);
  }

  Future<void> enable(String label) => _run(['enable', 'system/$label']);

  Future<void> bootstrap(String plist) => _run(['bootstrap', 'system', plist]);

  /// Unloads the job (launchd stops it with SIGTERM).
  Future<void> bootout(String label) => _run(['bootout', 'system/$label']);

  Future<void> kickstart(String label) => _run(['kickstart', 'system/$label']);

  Future<void> _run(List<String> arguments) async {
    final result = await commands.run(kLaunchctl, arguments);
    if (!result.ok) {
      throw StateError(
        '${formatCommandLine('launchctl', arguments)} : $result',
      );
    }
  }
}

/// Cross guardian (PLAN §5.4, decision 011 §5): the guardian watches the
/// engine job and the engine watches the guardian, every 5 s. A disabled job
/// is enabled again; a missing plist or binary is put back (the binary from
/// the spare copy in the data folder) and the job loaded; a stopped job is
/// started.
///
/// Nothing is done during an uninstallation ([uninstallInProgress]).
final class LaunchdGuard {
  LaunchdGuard({
    required this.launchd,
    required this.commands,
    required this.layout,
    this.hashFile = sha256Of,
    this.now = _systemNow,
    void Function(String message)? log,
  }) : _log = log ?? ((_) {});

  final LaunchdControl launchd;
  final CommandRunner commands;
  final MacLayout layout;

  /// SHA-256 of a file, `null` when unreadable (replaceable in tests).
  final Future<String?> Function(File file) hashFile;

  /// System time, compared with the date of the `uninstalling` file.
  final DateTime Function() now;
  static DateTime _systemNow() => const RealSystemClock().now();
  final void Function(String message) _log;

  static const interval = Duration(seconds: 5);

  /// The binary is compared with its spare copy once every this many
  /// checks (about one minute).
  static const filesEvery = 12;

  int _checks = 0;

  /// One check of [target]. Never throws: failures are logged and retried
  /// at the next check.
  Future<void> check(LaunchdJob target) async {
    if (uninstallInProgress(layout.dataPaths, now: now(), log: _log)) return;
    final label = layout.label(target);
    try {
      if (await launchd.isDisabled(label)) {
        await launchd.enable(label);
        _log('Gardien : $label était désactivé, réactivé.');
      }
      final repaired = await _restoreFiles(target);
      var state = await launchd.state(label);
      if (state == JobState.absent) {
        await launchd.bootstrap(layout.plistPath(target));
        _log('Gardien : $label absent, rechargé.');
        state = await launchd.state(label);
      }
      if (state == JobState.stopped) {
        await launchd.kickstart(label);
        _log('Gardien : $label arrêté, redémarré.');
      } else if (repaired && state == JobState.running) {
        _log('Gardien : fichiers de $label remis en place.');
      }
    } on Object catch (e) {
      _log('Gardien : $label : $e');
    }
  }

  /// Puts back the binary (from the spare copy) and the plist. Returns
  /// whether something was missing or different.
  Future<bool> _restoreFiles(LaunchdJob target) async {
    var repaired = false;
    final exe = File(layout.installedExecutable);
    final spare = File(layout.spareExecutable);
    // A replaced binary is put back too, not only a missing one (decision
    // 015, F14); compared once a minute, hashing costs. Not during an
    // update: it rewrites the spare copy then the binary, and the update
    // watch puts the previous version back if the new one fails.
    if (exe.existsSync() &&
        _checks++ % filesEvery == 0 &&
        !UpdatePaths(layout.dataPaths).pending.existsSync()) {
      final wanted = await hashFile(spare);
      if (wanted != null && await hashFile(exe) != wanted) {
        await replaceBinary(spare, exe, finish: _finishBinary, keepAside: true);
        _log('Gardien : binaire remplacé, remis en place : ${exe.path}');
        repaired = true;
      }
    }
    if (!exe.existsSync()) {
      if (!spare.existsSync()) {
        throw StateError('copie de secours absente : ${spare.path}');
      }
      if (!exe.parent.existsSync()) {
        // 1755, as macOS makes it; this process's umask would give 700.
        await exe.parent.create(recursive: true);
        await _chmod('1755', exe.parent.path);
      }
      await replaceBinary(spare, exe, finish: _finishBinary);
      _log('Gardien : binaire remis en place : ${exe.path}');
      repaired = true;
    }
    final logs = layout.dataPaths.logs;
    if (!logs.existsSync()) {
      // launchd opens the log of a job before it starts it.
      await logs.create(recursive: true);
      await _chmod('755', logs.path);
    }
    final plist = File(layout.plistPath(target));
    final expected = launchdPlist(target, layout);
    if (!fileMatchesUtf8(plist, expected)) {
      await plist.parent.create(recursive: true);
      await plist.writeAsString(expected, flush: true);
      await _chmod('644', plist.path);
      _log('Gardien : plist remis en place : ${plist.path}');
      repaired = true;
    }
    return repaired;
  }

  Future<void> _finishBinary(File fresh) async {
    await _run(['/usr/sbin/chown', 'root:wheel', fresh.path]);
    await _chmod('755', fresh.path);
  }

  Future<void> _chmod(String mode, String path) =>
      _run(['/bin/chmod', mode, path]);

  Future<void> _run(List<String> command) async {
    final result = await commands.run(command.first, command.sublist(1));
    if (!result.ok) {
      throw StateError(
        '${formatCommandLine(command.first, command.sublist(1))} : $result',
      );
    }
  }
}
