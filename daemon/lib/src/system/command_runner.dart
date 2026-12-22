import 'dart:async';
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
///
/// A command still running after [timeout] is killed and counts as failed:
/// waiting for it forever would stop the enforcement and the guardians.
final class ProcessCommandRunner implements CommandRunner {
  ProcessCommandRunner({this.echo, this.timeout = const Duration(minutes: 1)});

  final void Function(String commandLine)? echo;

  /// Longer than the slowest normal command (a first PowerShell start).
  final Duration timeout;

  /// Exit code of a killed command.
  static const timedOut = -1;

  @override
  Future<CommandResult> run(
    String executable,
    List<String> arguments, {
    String? stdin,
  }) async {
    echo?.call(formatCommandLine(executable, arguments));
    final process = await Process.start(executable, arguments);
    final finished = _collect(process);
    if (stdin != null) {
      // A command that ends without reading its input is judged by its exit
      // code, not by the broken pipe.
      process.stdin.write(stdin);
      unawaited(process.stdin.close().catchError((Object _) {}));
    }
    return await finished.timeout(
      timeout,
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return CommandResult(
          timedOut,
          '',
          'interrompue après ${timeout.inSeconds} s sans réponse',
        );
      },
    );
  }

  static Future<CommandResult> _collect(Process process) async {
    final (out, err, code) = await (
      process.stdout.transform(systemEncoding.decoder).join(),
      process.stderr.transform(systemEncoding.decoder).join(),
      process.exitCode,
    ).wait;
    return CommandResult(code, out.trim(), err.trim());
  }
}

/// A command line for display (arguments with spaces are quoted).
String formatCommandLine(String executable, List<String> arguments) => [
  executable,
  for (final a in arguments)
    if (a.contains(' ') || a.isEmpty) '"${a.replaceAll('"', r'\"')}"' else a,
].join(' ');
