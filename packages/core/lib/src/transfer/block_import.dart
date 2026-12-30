import 'dart:collection';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/model/block.dart';
import 'package:verroudns_core/src/model/block_activity.dart';
import 'package:verroudns_core/src/model/block_limits.dart';
import 'package:verroudns_core/src/schedule/schedule.dart';
import 'package:verroudns_core/src/transfer/block_export.dart';

// Import of an export of the blocks. One rule, which makes the import unable
// to weaken anything: IT NEVER CHANGES AN EXISTING BLOCK. It only adds new
// blocks, without a lock. A block of the file is:
//
// - skipped when an existing block of that name already blocks at least as
//   much (so importing the same file twice adds nothing);
// - added under its own name when that name is free;
// - added under « Name (2) » otherwise, next to the existing block.
//
// Merging into the existing block was rejected: on a locked block, the added
// domains and hours could not be taken back before the end of the lock. A
// new block can always be edited or deleted.

/// `POST /v1/import/blocks`. With [dryRun], the engine answers what it would
/// do and changes nothing.
@immutable
final class BlockImportRequest {
  const BlockImportRequest(this.bundle, {this.dryRun = false});

  /// Strict: with a misspelled `dryRun` ignored, a preview would import.
  factory BlockImportRequest.fromJson(JsonMap json) {
    checkImportFields(json, const {'bundle', 'dryRun'});
    return BlockImportRequest(
      BlockExportBundle.fromJson(json['bundle']),
      dryRun: readField<bool?>(json, 'dryRun') ?? false,
    );
  }

  final BlockExportBundle bundle;
  final bool dryRun;

  JsonMap toJson() => {'bundle': bundle.toJson(), 'dryRun': dryRun};
}

/// What the import does with one block of the file.
enum BlockImportAction {
  /// Added under its own name.
  added,

  /// Added under another name: a different block has its name.
  renamed,

  /// Not added: an existing block already blocks at least as much.
  skipped,

  /// Sent by another version of the engine and unknown to this client. Never
  /// sent by the engine itself.
  unknown;

  static BlockImportAction fromJson(String name) =>
      values.firstWhere((a) => a.name == name, orElse: () => unknown);
}

/// The outcome for one block of the file.
@immutable
final class BlockImportItem {
  const BlockImportItem({
    required this.name,
    required this.action,
    required this.blockId,
    required this.blockName,
  });

  factory BlockImportItem.fromJson(JsonMap json) => BlockImportItem(
    name: readField<String>(json, 'name'),
    action: BlockImportAction.fromJson(readField<String>(json, 'action')),
    blockId: readField<String>(json, 'blockId'),
    blockName: readField<String>(json, 'blockName'),
  );

  /// Name in the file.
  final String name;
  final BlockImportAction action;

  /// The block added, or the existing one that made this one useless.
  final String blockId;
  final String blockName;

  JsonMap toJson() => {
    'name': name,
    'action': action.name,
    'blockId': blockId,
    'blockName': blockName,
  };

  @override
  bool operator ==(Object other) =>
      other is BlockImportItem &&
      other.name == name &&
      other.action == action &&
      other.blockId == blockId &&
      other.blockName == blockName;

  @override
  int get hashCode => Object.hash(name, action, blockId, blockName);

  @override
  String toString() => '${action.name} "$name" -> $blockId "$blockName"';
}

/// Answer of `POST /v1/import/blocks`: one item per block of the file, in
/// the same order.
@immutable
final class BlockImportResult {
  BlockImportResult(Iterable<BlockImportItem> items, {this.dryRun = false})
    : items = List.unmodifiable(items);

  factory BlockImportResult.fromJson(JsonMap json) => BlockImportResult([
    for (final (i, raw) in readList<Object?>(json, 'blocks').indexed)
      BlockImportItem.fromJson(asJsonMap(raw, 'blocks[$i]')),
  ], dryRun: readField<bool?>(json, 'dryRun') ?? false);

  final List<BlockImportItem> items;

  /// Nothing was changed: only what an import would do.
  final bool dryRun;

  /// Blocks added, under their name or another one.
  int get addedCount => items
      .where(
        (i) =>
            i.action == BlockImportAction.added ||
            i.action == BlockImportAction.renamed,
      )
      .length;

  int get skippedCount =>
      items.where((i) => i.action == BlockImportAction.skipped).length;

  JsonMap toJson() => {
    'dryRun': dryRun,
    'blocks': [for (final i in items) i.toJson()],
  };
}

/// What an import adds: `added` goes after the existing blocks, which stay
/// as they are.
typedef BlockImportPlan = ({List<Block> added, List<BlockImportItem> items});

/// Plans the import of [bundle] next to the [existing] blocks (the rule is at
/// the top of this file). Throws a [RuleViolationException] when any block or
/// the total is refused: then nothing at all must be imported. [time] is the
/// engine's, for the hours of the locked blocks.
///
/// Two blocks of the file may have the same name, as in the engine: they are
/// compared with the existing blocks only, and both added.
BlockImportPlan planBlockImport(
  Iterable<Block> existing,
  BlockExportBundle bundle,
  EvaluationTime time,
) {
  final current = existing.toList();
  final violations = [
    // First: it bounds the work below.
    ...validateBlockCount(bundle.blocks.length),
    ...validateImportedDomainCount(
      bundle.blocks.fold(0, (sum, b) => sum + b.domains.length),
    ),
    for (final (i, block) in bundle.blocks.indexed)
      for (final v in validateRangeCount(block.schedule))
        RuleViolation(
          v.code,
          'Bloc n° ${i + 1} (« ${block.name} ») : ${v.message}',
        ),
  ];
  if (violations.isNotEmpty) throw RuleViolationException(violations);

  final ids = {for (final b in current) b.id};
  final coverage = _Coverage(bundle, time);
  final currentKeys = [for (final b in current) blockNameKey(b.name)];
  final usedNames = {
    ...currentKeys,
    for (final b in bundle.blocks) blockNameKey(b.name),
  };
  final added = <Block>[];
  final items = <BlockImportItem>[];
  for (final block in bundle.blocks) {
    final key = blockNameKey(block.name);
    final same = [
      for (final (i, b) in current.indexed)
        if (_isNameOrVariant(currentKeys[i], block.name) &&
            coverage.covers(b, block))
          b,
    ].firstOrNull;
    if (same != null) {
      items.add(
        BlockImportItem(
          name: block.name,
          action: BlockImportAction.skipped,
          blockId: same.id,
          blockName: same.name,
        ),
      );
      continue;
    }
    var name = block.name;
    final renamed = currentKeys.contains(key);
    if (renamed) {
      for (var n = 2; !usedNames.add(blockNameKey(name)); n++) {
        name = _variant(block.name, n);
      }
    }
    final id = freeBlockId(name, ids);
    ids.add(id);
    added.add(
      Block(
        id: id,
        name: name,
        domains: block.domains,
        schedule: block.schedule,
        enabled: block.enabled,
      ),
    );
    items.add(
      BlockImportItem(
        name: block.name,
        action: renamed ? BlockImportAction.renamed : BlockImportAction.added,
        blockId: id,
        blockName: name,
      ),
    );
  }
  if (added.isNotEmpty) {
    final all = [...current, ...added];
    final refused = [
      ...validateBlockCount(all.length),
      ...validateDomainCount(all),
    ];
    if (refused.isNotEmpty) throw RuleViolationException(refused);
  }
  return (added: List.unmodifiable(added), items: List.unmodifiable(items));
}

/// Compares the existing blocks with those of the file. Up to 200 x 200
/// comparisons of 5,000 domains: they are done on bits, one per domain of the
/// file, computed once per block.
final class _Coverage {
  _Coverage(BlockExportBundle bundle, this._time) {
    for (final block in bundle.blocks) {
      for (final domain in block.domains) {
        _places.putIfAbsent(domain, () => _places.length);
      }
    }
  }

  final EvaluationTime _time;

  /// Ordered, not hashed: see the top of block_export.dart.
  final _places = SplayTreeMap<String, int>();
  final _bits = Map<Object, Uint32List>.identity();
  final _sameHours = Map<Block, bool>.identity();

  /// Whether [existing] already blocks everything [imported] would, whenever
  /// it would.
  bool covers(Block existing, ExportedBlock imported) =>
      (existing.enabled || !imported.enabled) &&
      existing.schedule.isSupersetOf(imported.schedule) &&
      _hasDomains(existing, imported) &&
      (_sameHours[existing] ??= _isOnLocalTime(existing));

  bool _hasDomains(Block existing, ExportedBlock imported) {
    final has = _bitsOf(existing, existing.domains);
    final wanted = _bitsOf(imported, imported.domains);
    for (var i = 0; i < wanted.length; i++) {
      if (wanted[i] & ~has[i] != 0) return false;
    }
    return true;
  }

  Uint32List _bitsOf(Object block, Set<String> domains) =>
      _bits.putIfAbsent(block, () {
        final bits = Uint32List((_places.length + 31) ~/ 32);
        for (final domain in domains) {
          final place = _places[domain];
          if (place != null) bits[place ~/ 32] |= 1 << (place % 32);
        }
        return bits;
      });

  /// Whether the hours of [block] are those of the clock of this computer,
  /// as those of an imported block will be. A lock keeps the time zone it
  /// was created in. A year has all the daylight saving changes.
  bool _isOnLocalTime(Block block) {
    final lock = block.lock;
    if (lock == null || block.schedule.isSupersetOf(const AlwaysSchedule())) {
      return true;
    }
    final now = _time.bestEffortNow;
    for (var day = 0; day <= 366; day++) {
      final at = now.add(Duration(days: day));
      if (lock.timeZone.offsetAt(at) != _time.zone.offsetAt(at)) return false;
    }
    return true;
  }
}

/// Whether [key] is [name], or a name an import gave to it (`name (2)`).
bool _isNameOrVariant(String key, String name) {
  if (key == blockNameKey(name)) return true;
  final n = int.tryParse(_suffix.firstMatch(key)?.group(1) ?? '');
  return n != null && key == blockNameKey(_variant(name, n));
}

final _suffix = RegExp(r' \((\d{1,6})\)$');

/// `name (n)`, cut to fit in the length of a name.
String _variant(String name, int n) {
  final suffix = ' ($n)';
  final max = Block.maxNameLength - suffix.length;
  if (name.length <= max) return '$name$suffix';
  final head = name.substring(0, max);
  // Never half of a character outside the basic plane.
  final last = head.codeUnitAt(max - 1);
  final whole = last >= 0xD800 && last < 0xDC00
      ? head.substring(0, max - 1)
      : head;
  return '${whole.trimRight()}$suffix';
}
