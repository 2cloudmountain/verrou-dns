// Shortcut for the long robustness runner of the daemon:
//
//   dart run tool/fuzz.dart [options of daemon/tool/fuzz.dart]
//
// Example: dart run tool/fuzz.dart --minutes 30 --keep-going
import 'dart:io';

Future<void> main(List<String> arguments) async {
  final root = File.fromUri(Platform.script).parent.parent.path;
  final process = await Process.start(
    Platform.resolvedExecutable,
    ['run', 'tool/fuzz.dart', ...arguments],
    workingDirectory: '$root${Platform.pathSeparator}daemon',
    mode: ProcessStartMode.inheritStdio,
  );
  exit(await process.exitCode);
}
