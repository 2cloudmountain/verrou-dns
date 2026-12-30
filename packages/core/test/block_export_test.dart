import 'dart:convert';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart' show frozenUtc;

void main() {
  Matcher refused(String code, [String text = '']) => throwsA(
    isA<RuleViolationException>()
        .having((e) => e.codes.first, 'code', code)
        .having((e) => e.violations.first.message, 'message', contains(text)),
  );

  JsonMap blockJson([JsonMap changes = const {}]) => {
    'name': 'Réseaux',
    'domains': ['x.com'],
    'schedule': {'type': 'always'},
    'enabled': true,
    ...changes,
  };

  JsonMap bundleJson({List<Object?>? blocks, JsonMap changes = const {}}) => {
    'format': 'verroudns-blocks',
    'schemaVersion': 1,
    'blocks': blocks ?? [blockJson()],
    ...changes,
  };

  group('export', () {
    final secretive = Block(
      id: 'yt',
      name: 'YouTube',
      domains: const ['ytimg.com', 'youtube.com'],
      schedule: WeeklySchedule({
        Weekday.sunday: [TimeRange.parse('22:00', '02:00')],
      }),
      enabled: true,
      lock: Lock(
        until: DateTime.utc(2027),
        exitPolicy: ExitPolicy(
          randomTextLength: 200,
          countdown: const Duration(hours: 1),
          password: ExitPassword.redactedMarker(),
        ),
        timeZone: frozenUtc,
      ),
    );

    test('holds the name, domains, schedule and state, nothing else', () {
      expect(BlockExportBundle.fromBlocks([secretive]).toJson(), {
        'format': 'verroudns-blocks',
        'schemaVersion': 1,
        'blocks': [
          {
            'name': 'YouTube',
            'enabled': true,
            'schedule': {
              'type': 'weekly',
              'days': {
                'sun': [
                  {'start': '22:00', 'end': '02:00'},
                ],
              },
            },
            'domains': ['youtube.com', 'ytimg.com'],
          },
        ],
      });
    });

    test('says nothing of a pending lock nor of a scheduled start', () {
      final block = Block(
        id: 'b',
        name: 'B',
        domains: const ['b.com'],
        schedule: const AlwaysSchedule(),
        enabled: false,
        enableAt: DateTime.utc(2027),
        pendingLock: PendingLock(
          startsAt: DateTime.utc(2027),
          lock: secretive.lock!,
        ),
      );
      final text = BlockExportBundle.fromBlocks([block]).encode();

      expect(text, isNot(contains('ock":')));
      expect(text, isNot(contains('enableAt')));
      expect(text, isNot(contains('2027')));
      expect(BlockExportBundle.parse(text).blocks.single.enabled, isFalse);
    });

    test('round-trips, accents and midnight ranges included', () {
      final bundle = BlockExportBundle.fromBlocks([
        secretive,
        Block(
          id: 'n',
          name: 'Actualités 🗞️ « été »',
          domains: const [],
          schedule: WeeklySchedule(const {}),
          enabled: false,
        ),
      ]);

      expect(BlockExportBundle.parse(bundle.encode()), bundle);
      expect(
        BlockExportBundle.parseBytes(utf8.encode(bundle.encode())),
        bundle,
      );
      expect(
        BlockExportBundle.parse(bundle.encode()).encode(),
        bundle.encode(),
      );
    });

    test('a large export is compact, to stay importable', () {
      final label = 'x' * 62;
      final domains = [
        for (var i = 0; i < 5000; i++) 'd$i.$label.$label.example.com',
      ];
      final bundle = BlockExportBundle([
        for (var i = 0; i < 5; i++)
          ExportedBlock(
            name: 'B$i',
            domains: domains,
            schedule: const AlwaysSchedule(),
            enabled: true,
          ),
      ]);

      expect(
        const JsonEncoder.withIndent('  ').convert(bundle.toJson()).length,
        greaterThan(kMaxImportBytes * 0.9),
      );
      expect(
        BlockExportBundle.parseBytes(utf8.encode(bundle.encode())),
        bundle,
      );
      expect(BlockExportBundle.importRefusal(bundle.encode()), isNull);
    });

    test('a state over the limits of an import can still be exported', () {
      Block block(int i, {int domains = 1, int ranges = 1}) => Block(
        id: 'b$i',
        name: 'B$i',
        domains: [for (var d = 0; d < domains; d++) 'd$d.b$i.com'],
        schedule: WeeklySchedule({
          Weekday.monday: [
            for (var r = 0; r < ranges; r++) TimeRange(r * 10, r * 10 + 5),
          ],
        }),
        enabled: true,
      );

      for (final (blocks, reason) in [
        ([for (var i = 0; i <= kMaxBlocks; i++) block(i)], 'Trop de blocs'),
        ([block(0, domains: kMaxDistinctDomains + 1)], 'Trop de domaines'),
        (
          [block(0, domains: 3000), block(1, domains: 3000)],
          'Trop de domaines',
        ),
        ([block(0, ranges: kMaxRangesPerDay + 1)], 'Trop de plages'),
      ]) {
        final bundle = BlockExportBundle.fromBlocks(blocks);
        final json = jsonDecode(bundle.encode());

        expect(BlockExportBundle.fromEngine(json), bundle);
        expect(
          () => BlockExportBundle.fromJson(json),
          throwsA(
            isA<RuleViolationException>().having(
              (e) => e.violations.first.message,
              'message',
              contains(reason),
            ),
          ),
        );
        expect(
          BlockExportBundle.importRefusal(bundle.encode()),
          contains(reason),
        );
      }
    });

    test('an export too large to be imported is said', () {
      final label = 'x' * 60;
      final bundle = BlockExportBundle([
        for (var i = 0; i < 5; i++)
          ExportedBlock(
            name: 'B$i',
            domains: [
              for (var d = 0; d < 5000; d++)
                'd$d.$label.$label.$label.example.com',
            ],
            schedule: const AlwaysSchedule(),
            enabled: true,
          ),
      ]);

      expect(
        BlockExportBundle.importRefusal(bundle.encode()),
        'Export trop gros : 4 Mo au plus.',
      );
    });

    test('the answer of the engine is read as strictly as a file', () {
      for (final json in [
        null,
        bundleJson(changes: {'format': 'other'}),
        bundleJson(
          blocks: [
            blockJson({'lock': null}),
          ],
        ),
        bundleJson(
          blocks: [
            blockJson({'nouveau': 1}),
          ],
        ),
      ]) {
        expect(
          () => BlockExportBundle.fromEngine(json),
          throwsA(isA<RuleViolationException>()),
        );
      }
    });

    test('a name with invisible characters stays importable', () {
      Block named(String name) => Block(
        id: 'the-id',
        name: name,
        domains: const [],
        schedule: const AlwaysSchedule(),
        enabled: true,
      );
      final bundle = BlockExportBundle.fromBlocks([
        named('a\u001B[2J\nb'),
        named('\u0001'),
      ]);

      expect([for (final b in bundle.blocks) b.name], ['a [2J b', 'the-id']);
      expect(BlockExportBundle.parse(bundle.encode()), bundle);
    });
  });

  group('reading a file', () {
    test('normalizes the domains and drops the duplicates', () {
      final block = ExportedBlock.fromJson(
        blockJson({
          'domains': ['X.com', 'x.com.', ' a.org '],
        }),
      );

      expect(block.domains.toList(), ['a.org', 'x.com']);
    });

    test('accepts UTF-8 with a mark and UTF-16 (PowerShell 5.1)', () {
      final text = jsonEncode(bundleJson());
      final expected = BlockExportBundle.parse(text);
      List<int> utf16({required bool little}) => [
        for (final unit in '\uFEFF$text'.codeUnits)
          ...little ? [unit & 0xFF, unit >> 8] : [unit >> 8, unit & 0xFF],
      ];

      for (final bytes in [
        [0xEF, 0xBB, 0xBF, ...utf8.encode(text)],
        utf16(little: true),
        utf16(little: false),
      ]) {
        expect(BlockExportBundle.parseBytes(bytes), expected);
      }
      expect(BlockExportBundle.parse('\uFEFF$text'), expected);
    });

    test('refuses bytes that are not text, and too many of them', () {
      for (final bytes in [
        [0xC3, 0x28],
        [0xFF, 0xFE, 0x20],
      ]) {
        expect(
          () => BlockExportBundle.parseBytes(bytes),
          refused(ErrorCodes.invalidImportFile, 'texte lisible'),
        );
      }
      expect(
        () =>
            BlockExportBundle.parseBytes(List.filled(kMaxImportBytes + 1, 32)),
        refused(ErrorCodes.invalidImportFile, 'trop gros'),
      );
    });

    test('refuses broken JSON and other documents', () {
      for (final text in [
        '',
        'null',
        '[]',
        '"x"',
        '{}',
        '{"format": "verroudns-blocks"',
        jsonEncode({'schemaVersion': 1, 'blocks': <Object?>[]}),
        jsonEncode(bundleJson(changes: {'format': 'autre'})),
        // The state file of the engine is not an export.
        EngineState.initial().encode(),
      ]) {
        expect(
          () => BlockExportBundle.parse(text),
          refused(ErrorCodes.invalidImportFile),
          reason: text,
        );
      }
    });

    test('refuses a newer format, and says to update', () {
      expect(
        () => BlockExportBundle.fromJson(
          // Its new fields must not hide the real reason.
          bundleJson(changes: {'schemaVersion': 2, 'news': true}),
        ),
        refused(ErrorCodes.invalidImportVersion, 'plus récente'),
      );
      for (final version in [0, -1, 1.5, '1', null]) {
        expect(
          () => BlockExportBundle.fromJson(
            bundleJson(changes: {'schemaVersion': version}),
          ),
          refused(ErrorCodes.invalidImportFile),
          reason: '$version',
        );
      }
    });

    test('refuses every field of a lock, wherever it is', () {
      for (final field in [
        'lock',
        'pendingLock',
        'lockInForce',
        'lockPhaseChangeAt',
        'exitPolicy',
        'exitState',
        'password',
      ]) {
        for (final value in [null, <String, Object?>{}]) {
          expect(
            () => BlockExportBundle.fromJson(
              bundleJson(
                blocks: [
                  blockJson(),
                  blockJson({field: value}),
                ],
              ),
            ),
            refused(ErrorCodes.invalidImportLock, 'Bloc n° 2'),
            reason: field,
          );
        }
        expect(
          () => BlockExportBundle.fromJson(bundleJson(changes: {field: 1})),
          refused(ErrorCodes.invalidImportLock),
        );
      }
    });

    test('refuses a lock or an unknown field inside the schedule too', () {
      const range = {'start': '09:00', 'end': '10:00'};
      for (final (field, code) in [
        ('lock', ErrorCodes.invalidImportLock),
        ('autre', ErrorCodes.invalidImportFile),
      ]) {
        for (final schedule in [
          {'type': 'always', field: 1},
          {'type': 'weekly', 'days': <String, Object?>{}, field: 1},
          {
            'type': 'weekly',
            'days': {field: <Object?>[]},
          },
          {
            'type': 'weekly',
            'days': {
              'mon': [
                {...range, field: 1},
              ],
            },
          },
        ]) {
          expect(
            () => ExportedBlock.fromJson(blockJson({'schedule': schedule})),
            refused(code, field),
            reason: '$schedule',
          );
        }
      }
    });

    test('checks the lengths before reading the items', () {
      // The items are invalid: another code would mean they were read.
      expect(
        () => BlockExportBundle.fromJson(
          bundleJson(blocks: List.filled(kMaxBlocks + 1, null)),
        ),
        refused(ErrorCodes.tooManyBlocks),
      );
      expect(
        () => ExportedBlock.fromJson(
          blockJson({'domains': List.filled(kMaxDistinctDomains + 1, null)}),
        ),
        refused(ErrorCodes.tooManyDomains, 'Bloc n° 1'),
      );
      expect(
        () => ExportedBlock.fromJson(
          blockJson({
            'schedule': {
              'type': 'weekly',
              'days': {'mon': List.filled(kMaxRangesPerDay + 1, null)},
            },
          }),
        ),
        refused(ErrorCodes.tooManyTimeRanges),
      );
    });

    test('counts the domains of each block, those in common included', () {
      // Small enough for the other limits, yet seconds of work: 80 blocks of
      // the same 5000 domains. The items are invalid: another message would
      // mean that they were read.
      List<Object?> blocks(int count) => List.filled(
        count,
        blockJson({'domains': List.filled(kMaxDistinctDomains, null)}),
      );

      expect(
        () => BlockExportBundle.fromJson(bundleJson(blocks: blocks(80))),
        refused(ErrorCodes.tooManyDomains, '400000, 25000 au plus'),
      );
      expect(
        () => BlockExportBundle.fromJson(bundleJson(blocks: blocks(5))),
        refused(ErrorCodes.invalidImportFile, 'Bloc n° 1'),
      );
    });

    test('stops at 5000 distinct domains in the file', () {
      JsonMap block(int from, int count) => blockJson({
        'domains': [for (var i = from; i < from + count; i++) 'd$i.com'],
      });

      expect(
        BlockExportBundle.fromJson(
          bundleJson(blocks: [block(0, 5000), block(0, 5000)]),
        ).blocks,
        hasLength(2),
      );
      expect(
        () => BlockExportBundle.fromJson(
          bundleJson(blocks: [block(0, 5000), block(5000, 1), blockJson()]),
        ),
        refused(ErrorCodes.tooManyDomains),
      );
    });

    test('refuses an unknown or missing field, never dropped in silence', () {
      for (final changes in [
        {'id': 'yt'},
        {'enableAt': '2027-01-01T00:00:00Z'},
        {'nouveau': 1},
      ]) {
        expect(
          () => ExportedBlock.fromJson(blockJson(changes)),
          refused(ErrorCodes.invalidImportFile, changes.keys.single),
        );
      }
      for (final field in ['name', 'domains', 'schedule', 'enabled']) {
        expect(
          () => ExportedBlock.fromJson(blockJson()..remove(field)),
          refused(ErrorCodes.invalidImportFile),
          reason: field,
        );
      }
    });

    test('an invalid value keeps its code and names the block', () {
      for (final (changes, code) in <(JsonMap, String)>[
        ({'name': '  '}, ErrorCodes.invalidBlockName),
        ({'name': '\u0000\u202E'}, ErrorCodes.invalidBlockName),
        ({'name': 'x' * 81}, ErrorCodes.invalidBlockName),
        (
          {
            'domains': ['https://x.com'],
          },
          ErrorCodes.invalidDomain,
        ),
        (
          {
            'domains': ['é.com'],
          },
          ErrorCodes.invalidDomain,
        ),
        (
          {
            'domains': ['x.com', 3],
          },
          ErrorCodes.invalidImportFile,
        ),
        ({'enabled': 'oui'}, ErrorCodes.invalidImportFile),
        (
          {
            'schedule': {'type': 'jamais'},
          },
          ErrorCodes.invalidImportFile,
        ),
        (
          {
            'schedule': {
              'type': 'weekly',
              'days': {'lundi': <Object?>[]},
            },
          },
          ErrorCodes.invalidImportFile,
        ),
        (
          {
            'schedule': {
              'type': 'weekly',
              'days': {
                'mon': [
                  {'start': '25:00', 'end': '02:00'},
                ],
              },
            },
          },
          ErrorCodes.invalidTimeRange,
        ),
      ]) {
        expect(
          () => ExportedBlock.fromJson(blockJson(changes), index: 6),
          refused(code, 'Bloc n° 7'),
          reason: '$changes',
        );
      }
    });

    test('an error quotes the file short, without control characters', () {
      try {
        ExportedBlock.fromJson(
          blockJson({
            'domains': ['\u001B[31m${'x' * 100000}'],
          }),
        );
        fail('accepted');
      } on RuleViolationException catch (e) {
        final message = e.violations.single.message;
        expect(message.length, lessThan(500));
        expect(message, isNot(contains('\u001B')));
      }
    });

    test('a value nested very deep is refused, without a crash', () {
      final deep = '${'[' * 200000}${']' * 200000}';
      const head = '"format": "verroudns-blocks", "schemaVersion": 1';
      const block =
          '"name": "x", "domains": [], "schedule": {"type": "always"}, '
          '"enabled": true';
      final weekly = '{"type": "weekly", "days": {"mon": $deep}}';
      for (final text in [
        deep,
        '[' * 200000,
        '{$head, "blocks": $deep}',
        '{$head, "blocks": [$deep]}',
        '{$head, "schemaVersion": $deep, "blocks": []}',
        '{$head, "blocks": [], "autre": $deep}',
        for (final field in ['name', 'domains', 'schedule', 'enabled'])
          '{$head, "blocks": [{$block, "$field": $deep}]}',
        '{$head, "blocks": [{$block, "schedule": $weekly}]}',
      ]) {
        expect(
          () => BlockExportBundle.parse(text),
          refused(ErrorCodes.invalidImportFile),
        );
      }
    });
  });
}
