import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';

/// Runs a command, returns its exit code and output (injectable for tests).
typedef CommandRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

Future<ProcessResult> _runProcess(String executable, List<String> arguments) =>
    Process.run(executable, arguments);

/// Launches the app at login, hidden (`--hidden`: only the tray icon).
///
/// Only the user's own settings change: `HKCU\…\Run` on Windows, a
/// LaunchAgent in `~/Library/LaunchAgents` on macOS. Nothing needs admin
/// rights, and the engine does not depend on it (it is a system service).
abstract interface class LoginItem {
  /// Where it is stored, for the settings screen (French).
  String get location;

  Future<bool> isEnabled();
  Future<void> enable();
  Future<void> disable();

  /// For the running platform, `null` elsewhere than Windows and macOS.
  static LoginItem? forPlatform({
    String? operatingSystem,
    String? executable,
    Map<String, String>? environment,
  }) {
    final exe = executable ?? Platform.resolvedExecutable;
    switch (operatingSystem ?? Platform.operatingSystem) {
      case 'windows':
        return WindowsLoginItem(executable: exe);
      case 'macos':
        final home = (environment ?? Platform.environment)['HOME'];
        if (home == null || home.isEmpty) return null;
        return MacLoginItem(home: home, executable: exe);
      default:
        return null;
    }
  }
}

/// A login item fails: shown as is in the settings.
final class LoginItemException implements Exception {
  LoginItemException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, through `reg.exe`.
final class WindowsLoginItem implements LoginItem {
  WindowsLoginItem({
    required this.executable,
    this.valueName = kVerrouDev ? 'VerrouDNS-dev-app' : 'VerrouDNS-app',
    CommandRunner? run,
  }) : _run = run ?? _runProcess;

  static const runKey = r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';

  final String executable;
  final String valueName;
  final CommandRunner _run;

  /// What Windows runs at login.
  String get command => '"$executable" --hidden';

  @override
  String get location => '$runKey\\$valueName';

  @override
  Future<bool> isEnabled() async {
    final result = await _run('reg', ['query', runKey, '/v', valueName]);
    return result.exitCode == 0 &&
        '${result.stdout}'.toLowerCase().contains(executable.toLowerCase());
  }

  @override
  Future<void> enable() => _check(
    _run('reg', [
      'add',
      runKey,
      '/v',
      valueName,
      '/t',
      'REG_SZ',
      '/d',
      command,
      '/f',
    ]),
    'd’activer',
  );

  @override
  Future<void> disable() async {
    if (!await isEnabled()) return;
    await _check(
      _run('reg', ['delete', runKey, '/v', valueName, '/f']),
      'de désactiver',
    );
  }

  static Future<void> _check(Future<ProcessResult> run, String verb) async {
    final result = await run;
    if (result.exitCode != 0) {
      throw LoginItemException(
        'Impossible $verb le lancement à l’ouverture de session '
        '(reg, code ${result.exitCode}) : ${'${result.stderr}'.trim()}',
      );
    }
  }
}

/// A LaunchAgent of the user, read by launchd at the next login.
final class MacLoginItem implements LoginItem {
  MacLoginItem({
    required this.home,
    required this.executable,
    this.label = kVerrouDev ? 'com.verroudns.dev.app' : 'com.verroudns.app',
  });

  final String home;

  /// `…/VerrouDNS.app/Contents/MacOS/VerrouDNS`.
  final String executable;
  final String label;

  String get plistPath => '$home/Library/LaunchAgents/$label.plist';

  @override
  String get location => plistPath;

  /// The LaunchAgent. A second launch of the app (Finder, Dock) only shows
  /// the window of the first one (single instance).
  String get plist =>
      '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${_xml(label)}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${_xml(executable)}</string>
    <string>--hidden</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>VERROUDNS_START_HIDDEN</key>
    <string>1</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>ProcessType</key>
  <string>Interactive</string>
</dict>
</plist>
''';

  @override
  Future<bool> isEnabled() async {
    final file = File(plistPath);
    return file.existsSync() &&
        file.readAsStringSync().contains(_xml(executable));
  }

  @override
  Future<void> enable() async {
    try {
      final file = File(plistPath);
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(plist, flush: true);
    } on FileSystemException catch (e) {
      throw LoginItemException('Impossible d’écrire $plistPath : ${e.message}');
    }
  }

  @override
  Future<void> disable() async {
    try {
      final file = File(plistPath);
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException catch (e) {
      throw LoginItemException(
        'Impossible de supprimer $plistPath : ${e.message}',
      );
    }
  }

  static String _xml(String text) => text
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
}
