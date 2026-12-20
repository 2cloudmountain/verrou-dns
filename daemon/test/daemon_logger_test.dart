import 'package:test/test.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/engine_fakes.dart';

void main() {
  // Local DateTime so formatInstant produces the same wall time in every zone.
  final fixedClock = FakeSystemClock(DateTime(2026, 12, 7, 10, 15, 30));

  group('LogLevel.parse', () {
    test('parses lowercase level names', () {
      expect(LogLevel.parse('error'), LogLevel.error);
      expect(LogLevel.parse('warn'), LogLevel.warn);
      expect(LogLevel.parse('info'), LogLevel.info);
      expect(LogLevel.parse('debug'), LogLevel.debug);
    });

    test('returns null for unknown, uppercase or empty values', () {
      expect(LogLevel.parse(''), isNull);
      expect(LogLevel.parse('INFO'), isNull);
      expect(LogLevel.parse('warning'), isNull);
      expect(LogLevel.parse('verbose'), isNull);
      expect(LogLevel.parse(' debug'), isNull);
    });
  });

  group('DaemonLogger', () {
    test('formats timestamp, padded level and component on one line', () {
      final lines = <String>[];
      DaemonLogger(sink: lines.add, clock: fixedClock, level: LogLevel.debug)
        ..error('run', 'fatal')
        ..warn('dns', 'slow')
        ..info('engine', 'ready')
        ..debug('doh', 'tried 192.0.2.1');

      expect(lines, [
        '07/12/2026 10:15:30  ERROR  [run] fatal',
        '07/12/2026 10:15:30  WARN   [dns] slow',
        '07/12/2026 10:15:30  INFO   [engine] ready',
        '07/12/2026 10:15:30  DEBUG  [doh] tried 192.0.2.1',
      ]);
    });

    test('passes multi-line messages as-is in one sink call', () {
      final lines = <String>[];
      DaemonLogger(
        sink: lines.add,
        clock: fixedClock,
      ).error('api', 'boom\n#0 stack line');

      expect(lines, ['07/12/2026 10:15:30  ERROR  [api] boom\n#0 stack line']);
    });

    test('filters messages above the configured level', () {
      final errorLines = <String>[];
      final errorLogger = DaemonLogger(
        sink: errorLines.add,
        clock: fixedClock,
        level: LogLevel.error,
      );
      expect(errorLogger.enabled(LogLevel.error), isTrue);
      expect(errorLogger.enabled(LogLevel.warn), isFalse);
      expect(errorLogger.enabled(LogLevel.info), isFalse);
      expect(errorLogger.enabled(LogLevel.debug), isFalse);
      errorLogger
        ..error('run', 'e')
        ..warn('run', 'w')
        ..info('run', 'i')
        ..debug('run', 'd');
      expect(errorLines, ['07/12/2026 10:15:30  ERROR  [run] e']);

      final warnLines = <String>[];
      final warnLogger = DaemonLogger(
        sink: warnLines.add,
        clock: fixedClock,
        level: LogLevel.warn,
      );
      expect(warnLogger.enabled(LogLevel.warn), isTrue);
      expect(warnLogger.enabled(LogLevel.info), isFalse);
      warnLogger
        ..error('run', 'e')
        ..warn('run', 'w')
        ..info('run', 'i')
        ..debug('run', 'd');
      expect(warnLines, [
        '07/12/2026 10:15:30  ERROR  [run] e',
        '07/12/2026 10:15:30  WARN   [run] w',
      ]);

      final infoLines = <String>[];
      final infoLogger = DaemonLogger(sink: infoLines.add, clock: fixedClock);
      expect(infoLogger.level, LogLevel.info);
      expect(infoLogger.enabled(LogLevel.info), isTrue);
      expect(infoLogger.enabled(LogLevel.debug), isFalse);
      infoLogger
        ..error('run', 'e')
        ..warn('run', 'w')
        ..info('run', 'i')
        ..debug('run', 'd');
      expect(infoLines, [
        '07/12/2026 10:15:30  ERROR  [run] e',
        '07/12/2026 10:15:30  WARN   [run] w',
        '07/12/2026 10:15:30  INFO   [run] i',
      ]);
    });

    test('forComponent adapts to void Function(String) with component and '
        'level', () {
      final lines = <String>[];
      final logger = DaemonLogger(
        sink: lines.add,
        clock: fixedClock,
        level: LogLevel.warn,
      );
      final engineInfo = logger.forComponent('engine');
      final dnsWarn = logger.forComponent('dns', level: LogLevel.warn);

      engineInfo('ignored at warn');
      dnsWarn('upstream failed');

      expect(lines, ['07/12/2026 10:15:30  WARN   [dns] upstream failed']);
    });

    test('debugSink returns null below debug and logs at debug otherwise', () {
      for (final level in [LogLevel.error, LogLevel.warn, LogLevel.info]) {
        final logger = DaemonLogger(
          sink: (_) {},
          clock: fixedClock,
          level: level,
        );
        expect(logger.debugSink('doh'), isNull, reason: level.name);
      }

      final lines = <String>[];
      final debugLogger = DaemonLogger(
        sink: lines.add,
        clock: fixedClock,
        level: LogLevel.debug,
      );
      final sink = debugLogger.debugSink('nextdns');
      expect(sink, isNotNull);
      sink!('GET /profiles -> 200 (12 ms)');
      expect(lines, [
        '07/12/2026 10:15:30  DEBUG  [nextdns] GET /profiles -> 200 (12 ms)',
      ]);
    });
  });
}
