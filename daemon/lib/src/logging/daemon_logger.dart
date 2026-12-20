import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/cli/cli_format.dart';

/// Log verbosity levels, ordered from least to most verbose.
///
/// A logger at level `L` emits every message whose [index] is less than or
/// equal to `L.index`.
enum LogLevel {
  error,
  warn,
  info,
  debug;

  /// Parses a lowercase level name (`error`, `warn`, `info`, `debug`), or
  /// returns `null` when unrecognized.
  static LogLevel? parse(String value) => switch (value) {
    'error' => LogLevel.error,
    'warn' => LogLevel.warn,
    'info' => LogLevel.info,
    'debug' => LogLevel.debug,
    _ => null,
  };
}

/// Leveled, per-component logger for the VerrouDNS daemon.
final class DaemonLogger {
  /// Creates a logger writing formatted lines to its sink, with timestamps
  /// from the given clock.
  DaemonLogger({
    required this._sink,
    required this._clock,
    this.level = LogLevel.info,
  });

  final void Function(String line) _sink;
  final SystemClock _clock;

  /// Maximum verbosity level emitted by this logger.
  final LogLevel level;

  /// Whether messages at [level] will be emitted.
  bool enabled(LogLevel level) => level.index <= this.level.index;

  /// Emits one formatted line for [component] if [level] is enabled.
  ///
  /// Multi-line messages (such as stack traces) are passed as-is in the same
  /// sink call.
  void log(LogLevel level, String component, String message) {
    if (!enabled(level)) return;
    final tag = level.name.toUpperCase().padRight(5);
    _sink('${formatInstant(_clock.now())}  $tag  [$component] $message');
  }

  /// Logs an error message for [component].
  void error(String component, String message) =>
      log(LogLevel.error, component, message);

  /// Logs a warning message for [component].
  void warn(String component, String message) =>
      log(LogLevel.warn, component, message);

  /// Logs an informational message for [component].
  void info(String component, String message) =>
      log(LogLevel.info, component, message);

  /// Logs a debug message for [component].
  void debug(String component, String message) =>
      log(LogLevel.debug, component, message);

  /// Returns a `void Function(String)` adapter logging under [component] at
  /// [level] (defaults to [LogLevel.info]).
  void Function(String) forComponent(
    String component, {
    LogLevel level = LogLevel.info,
  }) =>
      (message) => log(level, component, message);

  /// Returns a debug-level adapter for [component], or `null` when debug
  /// logging is disabled so callers pay nothing.
  void Function(String)? debugSink(String component) => enabled(LogLevel.debug)
      ? forComponent(component, level: LogLevel.debug)
      : null;
}
