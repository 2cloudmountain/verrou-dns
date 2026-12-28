import 'package:meta/meta.dart';
import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/model/block.dart';
import 'package:verroudns_core/src/model/block_limits.dart';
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

  factory BlockImportRequest.fromJson(JsonMap json) => BlockImportRequest(
    BlockExportBundle.fromJson(json['bundle']),
    dryRun: readField<bool?>(json, 'dryRun') ?? false,
  );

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
/// the total is refused: then nothing at all must be imported.
///
/// Two blocks of the file may have the same name, as in the engine: they are
/// compared with the existing blocks only, and both added.
BlockImportPlan planBlockImport(
  Iterable<Block> existing,
  BlockExportBundle bundle,
) {
  final current = existing.toList();
  final violations = [
    // First: it bounds the work below.
    ...validateBlockCount(bundle.blocks.length),
    for (final (i, block) in bundle.blocks.indexed)
      for (final v in validateRangeCount(block.schedule))
        RuleViolation(
          v.code,
          'Bloc n° ${i + 1} (« ${block.name} ») : ${v.message}',
        ),
  ];
  if (violations.isNotEmpty) throw RuleViolationException(violations);

  final ids = {for (final b in current) b.id};
  final currentKeys = [for (final b in current) _nameKey(b.name)];
  final usedNames = {
    ...currentKeys,
    for (final b in bundle.blocks) _nameKey(b.name),
  };
  final added = <Block>[];
  final items = <BlockImportItem>[];
  for (final block in bundle.blocks) {
    final key = _nameKey(block.name);
    final same = [
      for (final (i, b) in current.indexed)
        if (_isNameOrVariant(currentKeys[i], block.name) && _covers(b, block))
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
      for (var n = 2; !usedNames.add(_nameKey(name)); n++) {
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

/// Whether [existing] already blocks everything [imported] would, whenever it
/// would.
bool _covers(Block existing, ExportedBlock imported) =>
    (existing.enabled || !imported.enabled) &&
    existing.domains.containsAll(imported.domains) &&
    existing.schedule.isSupersetOf(imported.schedule);

/// Names are compared without case nor control characters.
String _nameKey(String name) => cleanBlockName(name).toLowerCase();

/// Whether [key] is [name], or a name an import gave to it (`name (2)`).
bool _isNameOrVariant(String key, String name) {
  if (key == _nameKey(name)) return true;
  final n = int.tryParse(_suffix.firstMatch(key)?.group(1) ?? '');
  return n != null && key == _nameKey(_variant(name, n));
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
