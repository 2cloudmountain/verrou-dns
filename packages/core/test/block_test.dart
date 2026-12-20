import 'dart:convert';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  group('Domains.normalize', () {
    test('lowercases, trims and removes the trailing dot', () {
      expect(Domains.normalize('  YouTube.COM. '), 'youtube.com');
    });

    test('accepts subdomains, punycode, digits, hyphens and underscores', () {
      for (final domain in [
        'm.youtube.com',
        'xn--bcher-kva.example',
        'a-b.c-d.io',
        '_dmarc.example.com',
        '9gag.com',
      ]) {
        expect(Domains.normalize(domain), domain);
      }
    });

    for (final invalid in [
      '',
      '   ',
      'youtube',
      'https://youtube.com',
      'youtube.com/watch',
      '*.youtube.com',
      '1.2.3.4',
      'you tube.com',
      '-abc.com',
      'abc-.com',
      'a..com',
      'bücher.de',
      '${'a' * 64}.com',
    ]) {
      test('rejects "$invalid"', () {
        expect(
          () => Domains.normalize(invalid),
          throwsViolation(ErrorCodes.invalidDomain),
        );
      });
    }

    test('rejects names longer than 253 characters', () {
      final long = '${List.filled(5, 'a' * 60).join('.')}.com';
      expect(long.length, greaterThan(253));
      expect(
        () => Domains.normalize(long),
        throwsViolation(ErrorCodes.invalidDomain),
      );
    });
  });

  group('Domains.covers', () {
    test('a domain covers itself and its subdomains only', () {
      expect(Domains.covers('youtube.com', 'youtube.com'), isTrue);
      expect(Domains.covers('youtube.com', 'www.youtube.com'), isTrue);
      expect(Domains.covers('youtube.com', 'a.b.youtube.com'), isTrue);
      expect(Domains.covers('youtube.com', 'notyoutube.com'), isFalse);
      expect(Domains.covers('youtube.com', 'youtube.com.evil.io'), isFalse);
      expect(Domains.covers('www.youtube.com', 'youtube.com'), isFalse);
    });
  });

  group('Block', () {
    Block make({
      String id = 'b1',
      String name = 'Vidéos',
      List<String> domains = const ['youtube.com'],
      Lock? lock,
    }) => Block(
      id: id,
      name: name,
      domains: domains,
      schedule: const AlwaysSchedule(),
      enabled: true,
      lock: lock,
    );

    test('normalizes, deduplicates and sorts domains', () {
      final block = make(
        domains: ['YouTube.com', 'youtu.be', 'youtube.com.', 'googlevideo.com'],
      );
      expect(block.domains.toList(), [
        'googlevideo.com',
        'youtu.be',
        'youtube.com',
      ]);
    });

    test('domains cannot be modified', () {
      expect(() => make().domains.add('x.com'), throwsUnsupportedError);
    });

    test('trims the name and rejects empty or too long names', () {
      expect(make(name: '  YouTube  ').name, 'YouTube');
      expect(
        () => make(name: '   '),
        throwsViolation(ErrorCodes.invalidBlockName),
      );
      expect(
        () => make(name: 'x' * (Block.maxNameLength + 1)),
        throwsViolation(ErrorCodes.invalidBlockName),
      );
    });

    test('rejects invalid ids', () {
      for (final id in ['', 'a b', 'é', 'x' * 65]) {
        expect(() => make(id: id), throwsViolation(ErrorCodes.invalidBlockId));
      }
    });

    test('rejects invalid domains', () {
      expect(
        () => make(domains: ['https://youtube.com']),
        throwsViolation(ErrorCodes.invalidDomain),
      );
    });

    test('copyWith keeps the lock, withLock replaces it', () {
      final lock = Lock(
        timeZone: frozenUtc,
        until: monday(12),
        exitPolicy: ExitPolicy(randomTextLength: 200),
      );
      final block = make(lock: lock);
      expect(block.copyWith(name: 'Autre').lock, lock);
      expect(block.withLock(null).lock, isNull);
      expect(block.withLock(null).isLocked, isFalse);
    });

    test('round-trips through JSON, with and without lock', () {
      final locked = make(
        domains: ['youtube.com', 'youtu.be'],
        lock: Lock(
          timeZone: frozenUtc,
          until: monday(12),
          exitPolicy: ExitPolicy(
            randomTextLength: 200,
            countdown: const Duration(minutes: 60),
          ),
          exitState: CountdownRunning(monday(11)),
        ),
      );
      for (final block in [make(), locked]) {
        final decoded = Block.fromJson(
          jsonDecode(jsonEncode(block.toJson())) as JsonMap,
        );
        expect(decoded, block);
        expect(decoded.hashCode, block.hashCode);
      }
      expect(locked.toJson()['lock'], {
        'until': '2026-12-07T12:00:00.000Z',
        'mode': 'until',
        'freezeBeforeSeconds': 0,
        'exitPolicy': {'randomTextLength': 200, 'countdownSeconds': 3600},
        'timeZone': {
          'validFrom': '2026-01-01T00:00:00.000Z',
          'validUntil': '2036-01-02T00:00:00.000Z',
          'offsetSeconds': 0,
          'transitions': <Object?>[],
        },
        'exitState': {
          'type': 'countdownRunning',
          'endsAt': '2026-12-07T11:00:00.000Z',
        },
        'passwordFailures': 0,
        'passwordRetryAt': null,
      });
    });

    test('rejects malformed JSON with a FormatException', () {
      final json = make().toJson();
      expect(
        () => Block.fromJson({...json, 'enabled': 'yes'}),
        throwsFormatException,
      );
      expect(
        () => Block.fromJson({...json}..remove('domains')),
        throwsFormatException,
      );
      expect(
        () => Block.fromJson({
          ...json,
          'domains': const ['a.com', 3],
        }),
        throwsFormatException,
      );
    });

    test('rejects lock instants without an explicit UTC offset', () {
      final json = make(
        lock: Lock(
          timeZone: frozenUtc,
          until: monday(12),
          exitPolicy: ExitPolicy.none(),
        ),
      ).toJson();
      final lock = Map<String, Object?>.of(json['lock']! as JsonMap)
        ..['until'] = '2026-12-07T12:00:00';
      expect(
        () => Block.fromJson({...json, 'lock': lock}),
        throwsFormatException,
      );
    });
  });

  group('ExitPolicy', () {
    test('allowsExit when at least one step is set', () {
      expect(ExitPolicy.none().allowsExit, isFalse);
      expect(ExitPolicy(randomTextLength: 20).allowsExit, isTrue);
      expect(
        ExitPolicy(countdown: const Duration(minutes: 15)).allowsExit,
        isTrue,
      );
    });

    test('rejects non-positive values', () {
      expect(
        () => ExitPolicy(randomTextLength: 0),
        throwsViolation(ErrorCodes.invalidExitPolicy),
      );
      expect(
        () => ExitPolicy(countdown: Duration.zero),
        throwsViolation(ErrorCodes.invalidExitPolicy),
      );
    });
  });
}
