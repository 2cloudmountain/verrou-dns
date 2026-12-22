import 'dart:io';

import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/local_filter_scenario.dart';
import 'package:verroudns_daemon/src/e2e/macos_e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/windows_e2e_host.dart';

Future<CommandOutcome> _run(String executable, List<String> arguments) async {
  final r = await Process.run(executable, arguments);
  return CommandOutcome(r.exitCode, '${r.stdout}'.trim(), '${r.stderr}'.trim());
}

/// Runs every command, and fails with the first that failed.
Future<CommandOutcome> _runAll(
  String executable,
  Iterable<List<String>> commands,
) async {
  var result = const CommandOutcome(0, '', '');
  for (final arguments in commands) {
    final r = await _run(executable, arguments);
    if (result.ok) result = r;
  }
  return result;
}

const _garbage = '{"schemaVersion":1,"domains":[';

/// Cuts by routes, not `pf`: it also works before VerrouDNS is installed,
/// and leaves `pf` as it was.
final class MacLocalFilterOps implements LocalFilterOps {
  MacLocalFilterOps(this.host) : _ops = MacosBypassOps(host);

  final MacE2eHost host;
  final MacosBypassOps _ops;

  static const _route = '/sbin/route';

  File get _list => host.layout.dataPaths.bypassList;

  @override
  Future<CommandOutcome> cutServers(List<String> addresses) => _runAll(_route, [
    for (final ip in addresses)
      ['-n', 'add', '-host', ip, '127.0.0.1', '-reject'],
  ]);

  @override
  Future<CommandOutcome> restoreServers(List<String> addresses) =>
      _runAll(_route, [
        for (final ip in addresses) ['-n', 'delete', '-host', ip],
      ]);

  @override
  Future<String?> readBypassList() async {
    try {
      return await _list.readAsString();
    } on FileSystemException {
      return null;
    }
  }

  @override
  Future<CommandOutcome> deleteBypassList() => _run('/bin/rm', [_list.path]);

  @override
  Future<CommandOutcome> damageBypassList() async {
    await _list.writeAsString(_garbage, flush: true);
    return const CommandOutcome(0, '', '');
  }

  @override
  Future<String?> bypassListWeakness() async {
    final mode = await _ops.fileMode(_list.path);
    if (mode == null) return 'fichier absent';
    // `-rw-r--r-- root:wheel`: no write for the group nor the others.
    if (!mode.contains(' root:') || mode[5] == 'w' || mode[8] == 'w') {
      return mode;
    }
    return await _ops.tryWriteFileAsUser(_list.path, 'x')
        ? 'écriture acceptée sans root ($mode)'
        : null;
  }
}

/// The data folder belongs to SYSTEM: everything goes through a SYSTEM task.
final class WindowsLocalFilterOps implements LocalFilterOps {
  WindowsLocalFilterOps(this.host);

  final WindowsE2eHost host;

  /// Not a `VerrouDNS*` name: the engine must not take it for its own.
  static const _rule = 'verrou-essai-coupure';

  String get _list => host.layout.dataPaths.bypassList.path;
  String get _copy => '${host.workDir.path}\\liste.txt';

  @override
  Future<CommandOutcome> cutServers(List<String> addresses) =>
      _run('netsh.exe', [
        'advfirewall',
        'firewall',
        'add',
        'rule',
        'name=$_rule',
        'dir=out',
        'action=block',
        'remoteip=${addresses.join(',')}',
      ]);

  @override
  Future<CommandOutcome> restoreServers(List<String> addresses) => _run(
    'netsh.exe',
    ['advfirewall', 'firewall', 'delete', 'rule', 'name=$_rule'],
  );

  @override
  Future<String?> readBypassList() async {
    final copy = File(_copy);
    if (copy.existsSync()) copy.deleteSync();
    await host.runAsSystem('cmd.exe /c copy /y "$_list" "$_copy"');
    return copy.existsSync() ? await copy.readAsString() : null;
  }

  @override
  Future<CommandOutcome> deleteBypassList() =>
      host.runAsSystem('cmd.exe /c del /f /q "$_list"');

  @override
  Future<CommandOutcome> damageBypassList() =>
      host.runAsSystem('cmd.exe /c echo abime> "$_list"');

  /// The SDDL of the file (`icacls /save`): an entry for anyone else than
  /// SYSTEM is a weakness.
  @override
  Future<String?> bypassListWeakness() async {
    final saved = File('${host.workDir.path}\\acl.txt');
    if (saved.existsSync()) saved.deleteSync();
    await host.runAsSystem('icacls "$_list" /save "${saved.path}"');
    if (!saved.existsSync()) return 'droits illisibles';
    // UTF-16: the SDDL is ASCII.
    final text = String.fromCharCodes(
      (await saved.readAsBytes()).where((b) => b >= 0x20 && b < 0x7F),
    );
    return sddlWeakness(text);
  }

  /// `null` when the DACL in [text] allows SYSTEM only.
  static String? sddlWeakness(String text) {
    final allowed = RegExp(r'\(A;[^;]*;[^;]*;[^;]*;[^;]*;([^)]*)\)')
        .allMatches(text)
        .map((m) => m[1]!)
        .toSet();
    return allowed.length == 1 && allowed.single == 'SY' ? null : text;
  }
}
