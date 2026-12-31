import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart' show Paris2026Zone, frozenUtc;

void main() {
  WeeklySchedule weekly(Weekday day, String start, String end) =>
      WeeklySchedule({
        day: [TimeRange.parse(start, end)],
      });

  final lock = Lock(
    until: DateTime.utc(2027),
    exitPolicy: ExitPolicy(randomTextLength: 200),
    timeZone: frozenUtc,
  );

  Block existing(
    String name, {
    String? id,
    List<String> domains = const ['x.com'],
    Schedule schedule = const AlwaysSchedule(),
    bool enabled = true,
    Lock? lock,
  }) => Block(
    id: id ?? 'e-${name.codeUnits.take(8).join('-')}',
    name: name,
    domains: domains,
    schedule: schedule,
    enabled: enabled,
    lock: lock,
  );

  ExportedBlock imported(
    String name, {
    Iterable<String> domains = const ['x.com'],
    Schedule schedule = const AlwaysSchedule(),
    bool enabled = true,
  }) => ExportedBlock(
    name: name,
    domains: domains,
    schedule: schedule,
    enabled: enabled,
  );

  EvaluationTime at(TimeZoneResolver zone) => EvaluationTime(
    trustedNow: DateTime.utc(2026, 7, 5),
    bestEffortNow: DateTime.utc(2026, 7, 5),
    zone: zone,
  );

  final utcNow = at(const FixedOffsetZone());

  BlockImportPlan plan(
    List<Block> blocks,
    List<ExportedBlock> file, {
    EvaluationTime? time,
  }) => planBlockImport(blocks, BlockExportBundle(file), time ?? utcNow);

  List<BlockImportAction> actions(BlockImportPlan plan) => [
    for (final i in plan.items) i.action,
  ];

  Matcher refused(String code, [String text = '']) => throwsA(
    isA<RuleViolationException>()
        .having((e) => e.codes, 'codes', contains(code))
        .having((e) => e.violations.first.message, 'message', contains(text)),
  );

  group('a name that is free', () {
    test('gives a new block with the same content, without a lock', () {
      final schedule = weekly(Weekday.saturday, '22:00', '02:00');
      final result = plan(
        [existing('Autre')],
        [
          imported('Vidéo', domains: ['a.com', 'b.com'], schedule: schedule),
          imported('Off', enabled: false),
        ],
      );

      expect(actions(result), [
        BlockImportAction.added,
        BlockImportAction.added,
      ]);
      expect(result.added.first.name, 'Vidéo');
      expect(result.added.first.id, 'vid-o');
      expect(result.added.first.domains, {'a.com', 'b.com'});
      expect(result.added.first.schedule, schedule);
      expect(result.added.last.enabled, isFalse);
      for (final block in result.added) {
        expect(block.lock, isNull);
        expect(block.pendingLock, isNull);
        expect(block.enableAt, isNull);
      }
    });

    test('a schedule follows the clock of the computer that imports it', () {
      final file = BlockExportBundle.parse(
        BlockExportBundle([
          imported('N', schedule: weekly(Weekday.sunday, '23:00', '01:00')),
        ]).encode(),
      );
      final block = planBlockImport(const [], file, utcNow).added.single;
      // Sunday 2026-07-05 23:30 in Paris, 21:30 UTC.
      final night = DateTime.utc(2026, 7, 5, 21, 30);

      expect(block.schedule.isActiveAt(night, const Paris2026Zone()), isTrue);
      expect(
        block.schedule.isActiveAt(night, const FixedOffsetZone()),
        isFalse,
      );
    });

    test('never takes an id in use', () {
      final result = plan(
        [existing('Autre', id: 'yt')],
        [imported('YT'), imported('yt!')],
      );

      expect([for (final b in result.added) b.id], ['yt-2', 'yt-3']);
    });

    test('two blocks of the file may share a name, as in the engine', () {
      final result = plan([], [
        imported('YT', domains: ['a.com']),
        imported('YT', domains: ['b.com']),
      ]);

      expect([for (final b in result.added) b.name], ['YT', 'YT']);
      expect([for (final b in result.added) b.id], ['yt', 'yt-2']);
    });
  });

  group('a name already taken', () {
    test('is skipped when the existing block blocks at least as much', () {
      final wide = existing(
        'YT',
        domains: ['x.com', 'y.com'],
        schedule: weekly(Weekday.monday, '08:00', '20:00'),
      );
      final schedule = weekly(Weekday.monday, '09:00', '12:00');
      final result = plan(
        [wide],
        [
          imported('YT', schedule: schedule),
          imported('  yt ', schedule: schedule, enabled: false),
        ],
      );

      expect(result.added, isEmpty);
      expect(result.items, [
        for (final name in ['YT', 'yt'])
          BlockImportItem(
            name: name,
            action: BlockImportAction.skipped,
            blockId: wide.id,
            blockName: 'YT',
          ),
      ]);
    });

    test('a midnight range covers the same hours written on the next day', () {
      final night = existing(
        'N',
        schedule: weekly(Weekday.sunday, '22:00', '02:00'),
      );

      expect(
        actions(
          plan(
            [night],
            [
              imported('N', schedule: weekly(Weekday.monday, '00:00', '02:00')),
              imported('N', schedule: weekly(Weekday.monday, '00:00', '02:01')),
            ],
          ),
        ),
        [BlockImportAction.skipped, BlockImportAction.renamed],
      );
    });

    test('gives a second block when anything more would be blocked', () {
      for (final (what, old, file) in [
        (
          'a domain',
          existing('YT'),
          imported('YT', domains: ['x.com', 'y.com']),
        ),
        (
          'some hours',
          existing('YT', schedule: weekly(Weekday.monday, '09:00', '12:00')),
          imported('YT'),
        ),
        ('while disabled', existing('YT', enabled: false), imported('YT')),
      ]) {
        final result = plan([old], [file]);

        expect(result.items.single.action, BlockImportAction.renamed);
        expect(result.added.single.name, 'YT (2)', reason: what);
        expect(result.added.single.domains, file.domains, reason: what);
        expect(result.added.single.schedule, file.schedule, reason: what);
      }
    });

    test('a locked block is not in the plan, whatever the file says', () {
      final locked = existing('YT', lock: lock);
      final result = plan(
        [locked],
        [
          imported('YT', domains: []),
          imported('YT', schedule: WeeklySchedule(const {})),
          imported('YT', enabled: false),
          imported('YT', domains: ['other.com']),
        ],
      );

      expect(actions(result), [
        BlockImportAction.skipped,
        BlockImportAction.skipped,
        BlockImportAction.skipped,
        BlockImportAction.renamed,
      ]);
      expect(result.added.single.id, isNot(locked.id));
      expect(result.added.single.lock, isNull);
    });

    test('a lock from another time zone does not cover the same hours', () {
      final schedule = weekly(Weekday.monday, '09:00', '10:00');
      final paris = at(const Paris2026Zone());
      final file = [imported('YT', schedule: schedule)];
      BlockImportAction action(Block block, EvaluationTime time) =>
          plan([block], file, time: time).items.single.action;

      final locked = existing('YT', schedule: schedule, lock: lock);
      expect(action(locked, utcNow), BlockImportAction.skipped);
      expect(action(locked, paris), BlockImportAction.renamed);
      // On the computer's time, or at any time: the zone changes nothing.
      expect(
        action(existing('YT', schedule: schedule), paris),
        BlockImportAction.skipped,
      );
      expect(
        action(existing('YT', lock: lock), paris),
        BlockImportAction.skipped,
      );
    });

    test('a name that only looks free is taken', () {
      for (final name in ['YT\u200D', 'Y\u00ADT', 'yt\uFE0F', 'Y\u200CT']) {
        final result = plan(
          [existing('YT')],
          [
            imported(name),
            imported(name, domains: ['more.com']),
          ],
        );
        expect(actions(result), [
          BlockImportAction.skipped,
          BlockImportAction.renamed,
        ]);
      }
      // The joiners of an emoji are kept.
      expect(
        plan([], [imported('👨\u200D👩')]).added.single.name,
        '👨\u200D👩',
      );
    });

    test('the new name avoids the existing ones and those of the file', () {
      final result = plan(
        [
          existing('YT', id: 'a', domains: ['a.com']),
          existing('yt (2)', id: 'b', domains: ['b.com']),
        ],
        [
          imported('YT', domains: ['c.com']),
          imported('YT (3)', domains: ['d.com']),
          imported('YT', domains: ['e.com']),
        ],
      );

      expect(
        [for (final b in result.added) b.name],
        ['YT (4)', 'YT (3)', 'YT (5)'],
      );
    });

    test('a long name is cut to make room, never inside a character', () {
      final result = plan(
        [
          existing('a' * 80, id: 'a', domains: []),
          existing('${'b' * 75}🎮🎮x'.substring(0, 79), id: 'b', domains: []),
        ],
        [imported('a' * 80), imported('${'b' * 75}🎮🎮x'.substring(0, 79))],
      );

      expect(result.added.first.name, '${'a' * 76} (2)');
      expect(result.added.last.name, '${'b' * 75} (2)');
    });
  });

  group('importing the same file again', () {
    test('adds nothing, renamed and long names included', () {
      final long = 'x' * 80;
      final before = [
        existing('YT', id: 'a', domains: ['a.com']),
        existing(long, id: 'b', domains: ['a.com']),
        existing('Off', id: 'c', enabled: false),
      ];
      final file = [
        imported('YT', domains: ['c.com']),
        imported('YT', domains: ['d.com']),
        imported(long, domains: ['e.com']),
        imported('Off'),
        imported('New'),
      ];
      final first = plan(before, file);
      final second = plan([...before, ...first.added], file);

      expect(first.added, hasLength(5));
      expect(second.added, isEmpty);
      expect(second.items.map((i) => i.blockId), [
        for (final b in first.added) b.id,
      ]);
    });

    test('an export of the blocks changes nothing where it was made', () {
      final blocks = [
        existing('YT', id: 'a', lock: lock),
        existing('YT', id: 'b', domains: ['b.com']),
        existing('a\u0007b', id: 'c'),
      ];
      final again = planBlockImport(
        blocks,
        BlockExportBundle.fromBlocks(blocks),
        utcNow,
      );

      expect(again.added, isEmpty);
    });
  });

  group('limits', () {
    List<String> domains(int from, int count) => [
      for (var i = from; i < from + count; i++) 'd$i.example.com',
    ];

    test('5000 distinct domains, those in common counted once', () {
      final before = [existing('Big', domains: domains(0, 4000))];

      expect(
        plan(before, [imported('A', domains: domains(3000, 2000))]).added,
        hasLength(1),
      );
      expect(
        () => plan(before, [
          imported('A', domains: domains(3000, 1500)),
          imported('B', domains: domains(4500, 501)),
        ]),
        refused(ErrorCodes.tooManyDomains, '5001'),
      );
    });

    test('25000 domains in one file, those in common included', () {
      final same = domains(0, kMaxDistinctDomains);
      List<ExportedBlock> blocks(int count) => [
        for (var i = 0; i < count; i++) imported('B$i', domains: same),
      ];

      expect(plan([], blocks(5)).added, hasLength(5));
      expect(
        () => plan([], [...blocks(5), imported('One more')]),
        refused(ErrorCodes.tooManyDomains, '25001'),
      );
    });

    test('200 blocks in all, and in one file', () {
      final before = [
        for (var i = 0; i < kMaxBlocks - 1; i++) existing('B$i', id: 'b$i'),
      ];

      expect(plan(before, [imported('A')]).added, hasLength(1));
      expect(
        () => plan(before, [imported('A'), imported('B')]),
        refused(ErrorCodes.tooManyBlocks),
      );
      expect(
        () => plan([], [for (var i = 0; i <= kMaxBlocks; i++) imported('F$i')]),
        refused(ErrorCodes.tooManyBlocks),
      );
      // Even when none would be added.
      expect(
        () => plan(
          [existing('A')],
          [for (var i = 0; i <= kMaxBlocks; i++) imported('A')],
        ),
        refused(ErrorCodes.tooManyBlocks),
      );
    });

    test('a state already over the limits still accepts a useless import', () {
      final before = [
        for (var i = 0; i <= kMaxBlocks; i++)
          existing('B$i', id: 'b$i', domains: domains(i * 30, 30)),
      ];

      expect(plan(before, [imported('B7', domains: [])]).added, isEmpty);
    });

    test('48 time ranges a day, with the block at fault', () {
      Schedule ranges(int count) => WeeklySchedule({
        Weekday.monday: [
          for (var i = 0; i < count; i++) TimeRange(i * 10, i * 10 + 5),
        ],
      });

      expect(
        plan([], [imported('A', schedule: ranges(kMaxRangesPerDay))]).added,
        hasLength(1),
      );
      expect(
        () => plan([], [
          imported('A'),
          imported('B', schedule: ranges(kMaxRangesPerDay + 1)),
        ]),
        refused(ErrorCodes.tooManyTimeRanges, 'Bloc n° 2 (« B »)'),
      );
    });
  });

  group('DTOs', () {
    test('the request round-trips and is a real import by default', () {
      final bundle = BlockExportBundle([imported('A')]);
      final request = BlockImportRequest.fromJson(
        BlockImportRequest(bundle, dryRun: true).toJson(),
      );

      expect(request.bundle, bundle);
      expect(request.dryRun, isTrue);
      expect(
        BlockImportRequest.fromJson({'bundle': bundle.toJson()}).dryRun,
        isFalse,
      );
      expect(
        () => BlockImportRequest.fromJson(const <String, Object?>{}),
        refused(ErrorCodes.invalidImportFile),
      );
      for (final (field, code) in [
        ('dry_run', ErrorCodes.invalidImportFile),
        ('lock', ErrorCodes.invalidImportLock),
      ]) {
        expect(
          () => BlockImportRequest.fromJson({
            'bundle': bundle.toJson(),
            field: true,
          }),
          refused(code, field),
        );
      }
    });

    test('the result round-trips and counts', () {
      BlockImportItem item(BlockImportAction action) => BlockImportItem(
        name: 'A',
        action: action,
        blockId: 'a',
        blockName: 'A',
      );
      final result = BlockImportResult([
        item(BlockImportAction.added),
        item(BlockImportAction.renamed),
        item(BlockImportAction.skipped),
      ], dryRun: true);
      final read = BlockImportResult.fromJson(result.toJson());

      expect(read.items, result.items);
      expect(read.dryRun, isTrue);
      expect((read.addedCount, read.skippedCount), (2, 1));
    });

    test('an action of a newer engine is read as unknown', () {
      final read = BlockImportItem.fromJson(const {
        'name': 'A',
        'action': 'merged',
        'blockId': 'a',
        'blockName': 'A',
        'more': 1,
      });

      expect(read.action, BlockImportAction.unknown);
    });
  });
}
