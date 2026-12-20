// End-of-step checks: format, analyze (zero issue), all package tests.
//
//   dart run tool/check.dart
//
// From M7 the workspace holds the Flutter app: the Flutter SDK is needed
// (its own `dart`, or `flutter` in the PATH).
import 'dart:io';

import 'src/flutter_sdk.dart';

/// Workspace packages tested with `dart test`.
const _dartPackages = ['packages/core', 'daemon'];

/// Workspace packages tested with `flutter test`.
const _flutterPackages = ['app'];

Future<void> main() async {
  final root = File.fromUri(Platform.script).parent.parent.path;
  final dart = Platform.resolvedExecutable;
  final flutter = flutterExecutable();
  String dir(String package) =>
      [root, ...package.split('/')].join(Platform.pathSeparator);

  final steps = <(String, String, List<String>, String)>[
    (
      'format',
      dart,
      ['format', '--output=none', '--set-exit-if-changed', '.'],
      root,
    ),
    // --suppress-analytics: the SDK telemetry endpoint may be blocked by the
    // owner's own DNS filtering, which prints a harmless stack trace.
    (
      'analyze',
      dart,
      ['--suppress-analytics', 'analyze', '--fatal-infos'],
      root,
    ),
    for (final package in _dartPackages)
      ('test $package', dart, ['test'], dir(package)),
    for (final package in _flutterPackages)
      (
        'test $package (flutter)',
        flutter,
        ['--suppress-analytics', 'test'],
        dir(package),
      ),
  ];

  for (final (name, executable, args, workingDirectory) in steps) {
    stdout.writeln('\n=== $name ===');
    final process = await Process.start(
      executable,
      args,
      workingDirectory: workingDirectory,
      mode: ProcessStartMode.inheritStdio,
      // flutter.bat needs a shell on Windows.
      runInShell: Platform.isWindows && executable == flutter,
    );
    final code = await process.exitCode;
    if (code != 0) {
      stderr.writeln('\nÉCHEC : $name (code $code)');
      exitCode = code;
      return;
    }
  }
  stdout.writeln('\nTout est vert.');
}
