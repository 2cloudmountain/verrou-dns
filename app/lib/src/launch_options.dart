import 'package:meta/meta.dart';

/// Command line of the app (all optional, unknown arguments ignored):
/// `--hidden` (launched at login: only the tray icon shows), `--data-dir`
/// and `--port` (like the CLI, e.g. for an engine started elsewhere).
@immutable
final class LaunchOptions {
  const LaunchOptions({this.startHidden = false, this.dataDir, this.port});

  /// [environment]: `VERROUDNS_START_HIDDEN=1` also starts hidden (set by
  /// the macOS login item).
  factory LaunchOptions.parse(
    List<String> arguments, {
    Map<String, String> environment = const {},
  }) {
    String? valueOf(String name) {
      for (var i = 0; i < arguments.length; i++) {
        final argument = arguments[i];
        if (argument.startsWith('$name=')) {
          return argument.substring(name.length + 1);
        }
        if (argument == name && i + 1 < arguments.length) {
          return arguments[i + 1];
        }
      }
      return null;
    }

    final dataDir = valueOf('--data-dir');
    return LaunchOptions(
      startHidden:
          arguments.contains('--hidden') ||
          environment['VERROUDNS_START_HIDDEN'] == '1',
      dataDir: dataDir == null || dataDir.isEmpty ? null : dataDir,
      port: int.tryParse(valueOf('--port') ?? ''),
    );
  }

  final bool startHidden;
  final String? dataDir;
  final int? port;
}
