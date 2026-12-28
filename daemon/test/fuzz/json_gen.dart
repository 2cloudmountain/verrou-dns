/// Random JSON for the robustness tests: valid API bodies, random values,
/// structural mutations and broken texts.
library;

// Huge integers on purpose; these tests never run on the web.
// ignore_for_file: avoid_js_rounded_ints

import 'dart:convert';
import 'dart:math';

import 'fuzz_harness.dart';

/// Odd numbers that often break parsers and duration arithmetic.
const fuzzOddNumbers = <num>[
  0,
  -1,
  1,
  19,
  20,
  499,
  500,
  501,
  59,
  60,
  600,
  601,
  86400,
  1 << 31,
  -(1 << 31),
  1 << 53,
  9007199254740993,
  9223372036854775807,
  -9223372036854775808,
  9223372036854,
  9223372036855,
  8640000000000,
  8640000000001,
  1.5,
  -0.0,
  1e308,
  -1e308,
  1e-300,
];

/// Strings that often break validation.
const fuzzOddStrings = <String>[
  '',
  ' ',
  'youtube.com',
  'YOUTUBE.COM.',
  'https://youtube.com/watch',
  '*.youtube.com',
  '127.0.0.1',
  'a..b',
  'xn--e1afmkfd.xn--p1ai',
  '../../etc/passwd',
  '%2e%2e%2f',
  'b1',
  'youtube',
  '24:00',
  '00:00',
  '23:59',
  '25:00',
  '12:60',
  '2026-12-07T10:00:00.000Z',
  '2026-12-07T10:00:00',
  '+275760-09-13T00:00:00.000Z',
  '-271821-04-20T00:00:00.000Z',
  '9999-12-31T23:59:59Z',
  'always',
  'weekly',
  'mon',
  'challenge.key',
  'challenge.submit',
  'null',
  'true',
];

extension JsonRandom on Random {
  /// A random JSON value, at most [depth] levels deep.
  Object? jsonValue({int depth = 3}) {
    switch (nextInt(depth <= 0 ? 6 : 8)) {
      case 0:
        return null;
      case 1:
        return nextBool();
      case 2:
        return pick(fuzzOddNumbers);
      case 3:
        return nextInt(1 << 32) - (1 << 31);
      case 4:
        return pick(fuzzOddStrings);
      case 5:
        return text(range(0, 30));
      case 6:
        return [
          for (var i = 0, n = range(0, 4); i < n; i++)
            jsonValue(depth: depth - 1),
        ];
      default:
        return {
          for (var i = 0, n = range(0, 4); i < n; i++)
            chance(0.5) ? pick(_keys) : text(range(0, 8)): jsonValue(
              depth: depth - 1,
            ),
        };
    }
  }

  /// A random `HH:MM` string, valid most of the time.
  String clock({bool end = false}) {
    if (chance(0.05)) return pick(fuzzOddStrings);
    final h = end && chance(0.1) ? 24 : nextInt(24);
    final m = h == 24 ? 0 : pick(const [0, 0, 15, 30, 45, 59]);
    return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}';
  }

  /// A schedule as JSON, valid most of the time.
  Map<String, Object?> scheduleJson() {
    if (chance(0.3)) return {'type': 'always'};
    const days = ['mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun'];
    return {
      'type': 'weekly',
      'days': {
        for (final day in days)
          if (chance(0.4))
            day: [
              for (var i = 0, n = range(1, 3); i < n; i++)
                {'start': clock(), 'end': clock(end: true)},
            ],
      },
    };
  }

  /// A domain, valid most of the time.
  String domain() => chance(0.1)
      ? pick(fuzzOddStrings)
      : pick(const [
          'youtube.com',
          'ytimg.com',
          'googlevideo.com',
          'reddit.com',
          'x.com',
          'a.b.example.org',
          'example.net',
          'tiktok.com',
        ]);

  /// An export of blocks as JSON, valid most of the time.
  Map<String, Object?> exportJson() => {
    'format': 'verroudns-blocks',
    'schemaVersion': chance(0.95) ? 1 : pick(fuzzOddNumbers),
    'blocks': [
      for (var i = 0, n = range(0, 5); i < n; i++)
        {
          'name': pick([
            'A',
            'a ',
            'A (2)',
            'B',
            'Réseaux 🎮',
            'x' * 80,
            '${'x' * 76} (2)',
            '\u001Bz',
            if (chance(0.1)) text(range(0, 100)),
          ]),
          'domains': [for (var j = 0, n = range(0, 4); j < n; j++) domain()],
          'schedule': scheduleJson(),
          'enabled': chance(0.8),
          if (chance(0.03)) pick(const ['lock', 'pendingLock', 'id']): null,
        },
    ],
  };

  /// Applies 1 to 3 structural mutations to [value] (a decoded JSON value):
  /// removed or added keys, values of another type, wrapped values.
  Object? mutateJson(Object? value) {
    var out = value;
    for (var i = 0, n = range(1, 3); i < n; i++) {
      out = _mutateOnce(out);
    }
    return out;
  }

  Object? _mutateOnce(Object? value) {
    if (value is Map<String, Object?> && value.isNotEmpty && chance(0.7)) {
      final copy = Map<String, Object?>.of(value);
      final key = pick(copy.keys.toList());
      switch (nextInt(4)) {
        case 0:
          copy.remove(key);
        case 1:
          copy[key] = jsonValue(depth: 1);
        case 2:
          copy[key] = _mutateOnce(copy[key]);
        default:
          copy[pick(_keys)] = jsonValue(depth: 1);
      }
      return copy;
    }
    if (value is List<Object?> && value.isNotEmpty && chance(0.7)) {
      final copy = List<Object?>.of(value);
      final i = nextInt(copy.length);
      if (chance(0.5)) {
        copy[i] = _mutateOnce(copy[i]);
      } else {
        copy.removeAt(i);
      }
      return copy;
    }
    return switch (nextInt(3)) {
      0 => jsonValue(depth: 1),
      1 => [value],
      _ => {'value': value},
    };
  }

  /// [json] encoded, then sometimes damaged as text.
  String jsonText(Object? json) {
    final text = jsonEncode(json);
    return switch (nextInt(10)) {
      0 when text.isNotEmpty => text.substring(0, nextInt(text.length)),
      1 => '$text${this.text(range(1, 5))}',
      2 => '${'[' * range(1, 5000)}${']' * range(0, 5000)}',
      3 => '{"a":' * range(1, 3000),
      4 => this.text(range(0, 50)),
      _ => text,
    };
  }
}

const _keys = [
  'id',
  'name',
  'domains',
  'addDomains',
  'removeDomains',
  'schedule',
  'enabled',
  'templateId',
  'durationSeconds',
  'until',
  'extendBySeconds',
  'exitPolicy',
  'randomTextLength',
  'countdownSeconds',
  'apiKey',
  'force',
  'type',
  'days',
  'start',
  'end',
  'sessionId',
  'char',
  'schemaVersion',
  'blocks',
  'lock',
  'exitState',
  'timeZone',
  'endsAt',
  'format',
  'bundle',
  'dryRun',
  'pendingLock',
];
