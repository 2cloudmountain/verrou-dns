import 'dart:io';

import 'package:meta/meta.dart';

// External commands, shared by Windows (`powershell.exe`, `sc.exe`,
// `icacls.exe`, WinSW) and macOS (`networksetup`, `scutil`, `pfctl`,
// `launchctl`…). Automated tests use fakes that record the calls.

/// Result of an external command.
@immutable
final class CommandResult {
  const CommandResult(this.exitCode, this.stdout, this.stderr);

  final int exitCode;
  final String stdout;
  final String stderr;

  bool get ok => exitCode == 0;

  @override
  String toString() => 'exit $exitCode: ${stderr.isEmpty ? stdout : stderr}';
}

/// Runs external commands.
abstract interface class CommandRunner {
  /// Runs [executable] with [arguments]; [stdin], when given, is written to
  /// its standard input (`scutil` reads its commands there).
  Future<CommandResult> run(
    String executable,
    List<String> arguments, {
    String? stdin,
  });
}

/// [CommandRunner] with `Process` (output decoded with the system code
/// page). [echo] receives each command before it runs (`install` prints
/// every command, decisions 009 §5 and 011 §6).
final class ProcessCommandRunner implements CommandRunner {
  ProcessCommandRunner({this.echo});

  final void Function(String commandLine)? echo;

  @override
  Future<CommandResult> run(
    String executable,
    List<String> arguments, {
    String? stdin,
  }) async {
    echo?.call(formatCommandLine(executable, arguments));
    if (stdin == null) {
      final result = await Process.run(executable, arguments);
      return CommandResult(
        result.exitCode,
        '${result.stdout}'.trim(),
        '${result.stderr}'.trim(),
      );
    }
    final process = await Process.start(executable, arguments);
    final out = process.stdout.transform(systemEncoding.decoder).join();
    final err = process.stderr.transform(systemEncoding.decoder).join();
    process.stdin.write(stdin);
    await process.stdin.close();
    final code = await process.exitCode;
    return CommandResult(code, (await out).trim(), (await err).trim());
  }
}

/// A command line for display (arguments with spaces are quoted).
String formatCommandLine(String executable, List<String> arguments) => [
  executable,
  for (final a in arguments)
    if (a.contains(' ') || a.isEmpty) '"${a.replaceAll('"', r'\"')}"' else a,
].join(' ');
