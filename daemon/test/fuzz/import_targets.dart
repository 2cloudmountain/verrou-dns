/// The import of blocks, on a real engine with fakes: whatever the file, a
/// refusal changes nothing, and a success only adds unlocked blocks after the
/// existing ones, which stay the same to the last byte.
library;

import 'dart:convert';
import 'dart:math';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import '../support/engine_fakes.dart';
import 'engine_model_targets.dart' show coversMinute, randomSchedule;
import 'fuzz_harness.dart';
import 'json_gen.dart';

final importTargets = <FuzzTarget>[
  const FuzzTarget(
    'block-import',
    'an import never changes an existing block nor adds a locked one, and a '
        'refused one changes nothing',
    _import,
  ),
];

/// Names close to those of `JsonRandom.exportJson`, so that they collide.
const _names = ['A', 'a', 'A (2)', 'B', 'Réseaux 🎮', 'z', 'z\u0007'];

EngineState _state(Random r) => EngineState(
  blocks: [
    for (var i = 0, n = r.range(0, 5); i < n; i++)
      () {
        final lock = Lock(
          until: r.chance(0.7) ? monday(11) : null,
          mode: LockMode.duringSlots,
          exitPolicy: ExitPolicy(randomTextLength: 20),
          timeZone: frozenUtc,
        );
        final kind = r.nextInt(3);
        final block = Block(
          id: r.chance(0.5) ? 'a-$i' : 'a${i == 0 ? '' : '-$i'}',
          name: r.chance(0.1) ? 'x' * 80 : r.pick(_names),
          domains: r.chance(0.5) ? const ['youtube.com'] : const ['x.com'],
          schedule: randomSchedule(r),
          enabled: kind == 1 || r.chance(0.7),
        );
        return switch (kind) {
          0 => block,
          1 => block.withLock(lock),
          _ => block.withPendingLock(
            PendingLock(startsAt: monday(12), lock: lock),
          ),
        };
      }(),
  ],
);

/// The bytes of a file: an export, valid or damaged, or anything.
List<int> _file(Random r, Engine engine) {
  if (r.chance(0.05)) return r.bytes(r.range(0, 200));
  final json = r.chance(0.15)
      ? engine.exportBlocks().toJson()
      : r.chance(0.05)
      ? engine.state.toJson()
      : r.exportJson();
  final text = r.chance(0.3)
      ? r.jsonText(r.chance(0.6) ? r.mutateJson(json) : json)
      : jsonEncode(json);
  return switch (r.nextInt(10)) {
    0 => [0xEF, 0xBB, 0xBF, ...utf8.encode(text)],
    1 => [
      0xFF,
      0xFE,
      for (final unit in text.codeUnits) ...[unit & 0xFF, unit >> 8],
    ],
    _ => utf8.encode(text),
  };
}

Object? _decoded(List<int> bytes) => jsonDecode(
  bytes.first == 0xFF
      ? String.fromCharCodes([
          for (var i = 2; i < bytes.length; i += 2)
            bytes[i] | bytes[i + 1] << 8,
        ])
      : utf8.decode(bytes),
);

bool _speaksOfLock(Object? json) => switch (json) {
  Map<String, Object?>() =>
    json.keys.any(const {'lock', 'pendingLock'}.contains) ||
        json.values.any(_speaksOfLock),
  List<Object?>() => json.any(_speaksOfLock),
  _ => false,
};

Future<void> _import(Random r) async {
  final h = await EngineHarness.create(
    state: _state(r),
    trustedTime: r.chance(0.8),
  );
  try {
    final engine = h.engine;
    await h.store.save(engine.state);
    for (var i = 0; i < 3; i++) {
      await _importOnce(r, h);
      if (r.chance(0.3)) h.advance(const Duration(minutes: 45));
    }
  } finally {
    await h.dispose();
  }
}

Future<void> _importOnce(Random r, EngineHarness h) async {
  final engine = h.engine;
  final bytes = _file(r, engine);
  final before = engine.state;
  final text = before.encode();
  final BlockExportBundle bundle;
  final BlockImportResult result;
  try {
    bundle = BlockExportBundle.parseBytes(bytes);
    if (_speaksOfLock(_decoded(bytes))) {
      fuzzFail('a file with a lock was accepted');
    }
    final preview = await engine.importBlocks(
      BlockImportRequest(bundle, dryRun: true),
    );
    if (engine.state.encode() != text) fuzzFail('a dry run changed the state');
    result = await engine.importBlocks(BlockImportRequest(bundle));
    if (jsonEncode(preview.toJson()['blocks']) !=
        jsonEncode(result.toJson()['blocks'])) {
      fuzzFail('the import is not what the dry run said');
    }
  } on RuleViolationException {
    if (engine.state.encode() != text) fuzzFail('a refusal changed the state');
    return;
  }

  final after = engine.state;
  if (StateStore(h.paths).load().encode() != after.encode()) {
    fuzzFail('the import was not saved');
  }
  final old = before.blocks.length;
  if (after.blocks.length != old + result.addedCount) {
    fuzzFail('${result.addedCount} added, ${after.blocks.length - old} found');
  }
  for (final (i, block) in after.blocks.indexed) {
    if (i < old) {
      if (jsonEncode(block.toJson()) != jsonEncode(before.blocks[i].toJson())) {
        fuzzFail('the import changed the existing block ${block.id}');
      }
    } else if (block.lock != null ||
        block.pendingLock != null ||
        block.enableAt != null) {
      fuzzFail('the imported block ${block.id} has a lock or a start');
    }
  }
  // What the file asked for is there, block by block (independent oracle for
  // the hours).
  for (final (i, item) in result.items.indexed) {
    final asked = bundle.blocks[i];
    final block = after.blockById(item.blockId);
    if (block == null ||
        block.name != item.blockName ||
        !block.domains.containsAll(asked.domains) ||
        (asked.enabled && !block.enabled)) {
      fuzzFail('$item does not block what the file asked for');
    }
    if (item.action != BlockImportAction.skipped &&
        (block.enabled != asked.enabled ||
            block.domains.length != asked.domains.length)) {
      fuzzFail('$item is not what the file asked for');
    }
    for (var n = 0; n < 200; n++) {
      final minute = r.nextInt(minutesPerWeek);
      if (coversMinute(asked.schedule, minute) &&
          !coversMinute(block.schedule, minute)) {
        fuzzFail('$item misses the minute $minute');
      }
    }
  }
  final again = await engine.importBlocks(BlockImportRequest(bundle));
  if (again.addedCount != 0) fuzzFail('the same file added blocks twice');

  final exported = engine.exportBlocks().encode();
  if (RegExp('ock"|exit|enableAt|until').hasMatch(exported)) {
    fuzzFail('the export speaks of a lock');
  }
  if (engine.exportBlocks() != BlockExportBundle.parse(exported)) {
    fuzzFail('the export does not round-trip');
  }
}
