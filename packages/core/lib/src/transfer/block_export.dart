import 'dart:collection';
import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/model/block.dart';
import 'package:verroudns_core/src/model/block_limits.dart';
import 'package:verroudns_core/src/model/domain.dart';
import 'package:verroudns_core/src/schedule/schedule.dart';

// The file of an export of the blocks: a backup, or a transfer to another
// computer. It never holds a lock nor anything tied to one.
//
// Reading is strict, and every failure is a [RuleViolationException] with a
// French message: the file comes from outside, and the user reads the
// message. An unknown field is refused, never dropped in silence: any change
// of the format bumps [BlockExportBundle.schemaVersion].
//
// The engine reads it on the thread that answers the DNS: the lengths are
// checked on the raw lists, before anything is built or sorted, and the
// domains go in ordered sets, which no choice of names can slow down (a hash
// set can be made quadratic).

/// Largest export file read, and largest body of an import request.
const int kMaxImportBytes = 4 * 1024 * 1024;

/// A block of an export: its name, domains, schedule and whether it is
/// enabled. Nothing else (see [ExportedBlock.fromBlock]).
@immutable
final class ExportedBlock {
  /// Validates and normalizes like [Block]. The name also loses its control
  /// characters: a file from elsewhere must not drive the terminal of the
  /// CLI.
  ExportedBlock({
    required String name,
    required Iterable<String> domains,
    required this.schedule,
    required this.enabled,
  }) : name = _checkedName(name),
       domains = UnmodifiableSetView(
         SplayTreeSet<String>.of(domains.map(Domains.normalize)),
       );

  /// What is exported of [block]. Left out on purpose:
  ///
  /// - the lock and the pending lock, with their exit policy;
  /// - the id: it only means something in its own engine;
  /// - `enableAt`: a date already past when the file is read would be
  ///   refused, or would enable the block by surprise. Such a block is
  ///   exported as it is now: disabled.
  factory ExportedBlock.fromBlock(Block block) => ExportedBlock(
    // A name made of control characters only has nothing left.
    name: cleanBlockName(block.name).isEmpty ? block.id : block.name,
    domains: block.domains,
    schedule: block.schedule,
    enabled: block.enabled,
  );

  /// Reads a block of the file. [index] is its place, for the messages.
  /// Without [limited], the limits of an import are not checked (see
  /// [BlockExportBundle.fromEngine]).
  factory ExportedBlock.fromJson(
    Object? json, {
    int index = 0,
    bool limited = true,
  }) {
    final place = 'Bloc n° ${index + 1}';
    final (map, name) = _located(place, () {
      final map = asJsonMap(json, 'block');
      checkImportFields(map, const {'name', 'domains', 'schedule', 'enabled'});
      return (map, _checkedName(readField<String>(map, 'name')));
    });
    return _located('$place (« $name »)', () {
      final domains = readField<List<Object?>>(map, 'domains');
      if (limited && domains.length > kMaxDistinctDomains) {
        throw _tooManyDomains();
      }
      return ExportedBlock(
        name: name,
        domains: readList<String>(map, 'domains'),
        schedule: _readSchedule(map['schedule'], limited: limited),
        enabled: readField<bool>(map, 'enabled'),
      );
    });
  }

  final String name;

  /// Normalized domains, sorted alphabetically.
  final Set<String> domains;

  /// In wall-clock time: each computer applies it in its own time zone.
  final Schedule schedule;
  final bool enabled;

  JsonMap toJson() => {
    'name': name,
    'enabled': enabled,
    'schedule': schedule.toJson(),
    'domains': domains.toList(),
  };

  @override
  bool operator ==(Object other) =>
      other is ExportedBlock &&
      other.name == name &&
      other.enabled == enabled &&
      other.schedule == schedule &&
      other.domains.length == domains.length &&
      other.domains.containsAll(domains);

  @override
  int get hashCode =>
      Object.hash(name, enabled, schedule, Object.hashAll(domains));

  @override
  String toString() => 'ExportedBlock("$name", ${domains.length} domains)';

  static String _checkedName(String raw) {
    final name = cleanBlockName(raw);
    if (name.isEmpty || name.length > Block.maxNameLength) {
      throw RuleViolationException.single(
        ErrorCodes.invalidBlockName,
        'Le nom du bloc doit faire entre 1 et ${Block.maxNameLength} '
        'caractères.',
      );
    }
    return name;
  }

  static Schedule _readSchedule(Object? json, {required bool limited}) {
    final map = asJsonMap(json, 'schedule');
    checkImportFields(map, {'type', if (map['type'] == 'weekly') 'days'});
    if (map['days'] case final Map<String, Object?> days) {
      // The names of the days are checked by [Schedule.fromJson], except for
      // the fields of a lock, which have their own message.
      checkImportFields(days, days.keys.toSet());
      for (final ranges in days.values.whereType<List<Object?>>()) {
        if (limited) _refuseAny(validateDayRangeCount(ranges.length));
        for (final range in ranges.whereType<Map<String, Object?>>()) {
          checkImportFields(range, const {'start', 'end'});
        }
      }
    }
    return Schedule.fromJson(map);
  }
}

/// `GET /v1/export/blocks`, and the content of an export file.
@immutable
final class BlockExportBundle {
  BlockExportBundle(Iterable<ExportedBlock> blocks)
    : blocks = List.unmodifiable(blocks);

  factory BlockExportBundle.fromBlocks(Iterable<Block> blocks) =>
      BlockExportBundle(blocks.map(ExportedBlock.fromBlock));

  /// Reads the bundle of a file or of an import request, within the limits
  /// of an import.
  factory BlockExportBundle.fromJson(Object? json) =>
      BlockExportBundle._read(json, limited: true);

  /// Reads the answer of the engine to `GET /v1/export/blocks`: as strict,
  /// but without the limits of an import. A state made before them must stay
  /// possible to save; [importRefusal] tells what to say about it.
  factory BlockExportBundle.fromEngine(Object? json) =>
      BlockExportBundle._read(json, limited: false);

  factory BlockExportBundle._read(Object? json, {required bool limited}) {
    final rawBlocks = _located(null, () {
      final map = asJsonMap(json, 'export');
      if (map['format'] != format) {
        throw RuleViolationException.single(
          ErrorCodes.invalidImportFile,
          'Ce contenu n’est pas un export de blocs VerrouDNS (champ '
          '« format » absent ou différent de « $format »).',
        );
      }
      final version = readField<int>(map, 'schemaVersion');
      if (version > schemaVersion) {
        throw RuleViolationException.single(
          ErrorCodes.invalidImportVersion,
          'Cet export vient d’une version plus récente de VerrouDNS (format '
          '$version, $schemaVersion au plus ici) : mettez VerrouDNS à jour.',
        );
      }
      if (version < 1) {
        throw FormatException('schemaVersion $version');
      }
      checkImportFields(map, const {'format', 'schemaVersion', 'blocks'});
      final blocks = readField<List<Object?>>(map, 'blocks');
      if (limited) {
        _refuseAny(validateBlockCount(blocks.length));
        // On the raw lists, duplicates included: they cost as much to read.
        _refuseAny(
          validateImportedDomainCount(
            blocks.fold(0, (sum, block) => sum + _rawDomainCount(block)),
          ),
        );
      }
      return blocks;
    });
    final blocks = <ExportedBlock>[];
    final distinct = SplayTreeSet<String>();
    for (final (i, raw) in rawBlocks.indexed) {
      final block = ExportedBlock.fromJson(raw, index: i, limited: limited);
      if (limited) {
        distinct.addAll(block.domains);
        if (distinct.length > kMaxDistinctDomains) throw _tooManyDomains();
      }
      blocks.add(block);
    }
    return BlockExportBundle(blocks);
  }

  /// Reads the text of an export file (a leading byte order mark is
  /// accepted).
  factory BlockExportBundle.parse(String source) {
    final text = source.startsWith('\uFEFF') ? source.substring(1) : source;
    final Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException {
      throw RuleViolationException.single(
        ErrorCodes.invalidImportFile,
        'Ce contenu n’est pas du JSON lisible (fichier abîmé ou incomplet ?).',
      );
    }
    return BlockExportBundle.fromJson(json);
  }

  /// Reads the bytes of an export file: UTF-8, or UTF-16 with its byte order
  /// mark (what `>` writes in Windows PowerShell 5.1).
  factory BlockExportBundle.parseBytes(List<int> bytes) {
    if (bytes.length > kMaxImportBytes) throw importTooLarge();
    return BlockExportBundle.parse(_decodeText(bytes));
  }

  /// Tells an export from any other JSON file, `state.json` included.
  static const format = 'verroudns-blocks';
  static const schemaVersion = 1;

  final List<ExportedBlock> blocks;

  JsonMap toJson() => {
    'format': format,
    'schemaVersion': schemaVersion,
    'blocks': [for (final b in blocks) b.toJson()],
  };

  /// The text of the file, stable across runs: indented, unless it would then
  /// be too large to be imported.
  String encode() {
    final json = toJson();
    final text = const JsonEncoder.withIndent('  ').convert(json);
    // Only the names are not ASCII: a rough limit is enough.
    return text.length < kMaxImportBytes * 0.9
        ? '$text\n'
        : '${jsonEncode(json)}\n';
  }

  /// Why the import would refuse the [text] of an export, in French, `null`
  /// when it would read it. To warn when the file is made, not on the day it
  /// is needed.
  static String? importRefusal(String text) {
    try {
      BlockExportBundle.parseBytes(utf8.encode(text));
      return null;
    } on RuleViolationException catch (e) {
      return e.violations.map((v) => v.message).join(' ');
    }
  }

  @override
  bool operator ==(Object other) {
    if (other is! BlockExportBundle || other.blocks.length != blocks.length) {
      return false;
    }
    for (var i = 0; i < blocks.length; i++) {
      if (other.blocks[i] != blocks[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(blocks);

  @override
  String toString() => 'BlockExportBundle(${blocks.length} blocks)';

  /// Domains listed in a raw block; an invalid one is refused later.
  static int _rawDomainCount(Object? block) => switch (block) {
    {'domains': final List<Object?> domains} => domains.length,
    _ => 0,
  };

  static String _decodeText(List<int> bytes) {
    final hasMark = bytes.length >= 2;
    final little = hasMark && bytes[0] == 0xFF && bytes[1] == 0xFE;
    final big = hasMark && bytes[0] == 0xFE && bytes[1] == 0xFF;
    try {
      if (!little && !big) return utf8.decode(bytes);
      if (bytes.length.isOdd) throw const FormatException('odd length');
      final (low, high) = little ? (0, 1) : (1, 0);
      return String.fromCharCodes([
        for (var i = 2; i < bytes.length; i += 2)
          bytes[i + low] | bytes[i + high] << 8,
      ]);
    } on FormatException {
      throw RuleViolationException.single(
        ErrorCodes.invalidImportFile,
        'Ce fichier n’est pas un texte lisible (UTF-8 attendu).',
      );
    }
  }
}

/// The refusal of a file or a request over [kMaxImportBytes].
RuleViolationException importTooLarge() => RuleViolationException.single(
  ErrorCodes.invalidImportFile,
  'Export trop gros : ${kMaxImportBytes ~/ (1024 * 1024)} Mo au plus.',
);

void _refuseAny(List<RuleViolation> violations) {
  if (violations.isNotEmpty) throw RuleViolationException(violations);
}

RuleViolationException _tooManyDomains() => RuleViolationException.single(
  ErrorCodes.tooManyDomains,
  'Trop de domaines : $kMaxDistinctDomains au plus.',
);

/// [name] with each run of invisible characters (control characters, line
/// separators, marks of text direction, zero-width spaces) as one space,
/// trimmed. The joiners inside emojis and some scripts stay: see
/// `blockNameKey` to compare names.
String cleanBlockName(String name) => name.replaceAll(_control, ' ').trim();

final _control = RegExp(
  r'[\u0000-\u001F\u007F-\u009F\u061C\u200B\u200E\u200F'
  r'\u2028-\u202E\u2060\u2066-\u2069\uFEFF]+',
);

/// What two names are compared on: neither the case nor any invisible
/// character makes a difference.
String blockNameKey(String name) =>
    cleanBlockName(name).replaceAll(_invisible, '').toLowerCase();

final _invisible = RegExp(r'[\p{Cf}\p{Variation_Selector}]+', unicode: true);

/// Fields that speak of a lock, here or in the other documents of VerrouDNS.
const _lockFields = {
  'lock',
  'pendingLock',
  'lockInForce',
  'lockPhaseChangeAt',
  'exitPolicy',
  'exitState',
  'password',
};

/// Refuses an unknown field. A lock has its own message: dropped in silence,
/// the user would believe the imported block is locked.
void checkImportFields(JsonMap json, Set<String> known) {
  for (final key in json.keys) {
    if (_lockFields.contains(key)) {
      throw RuleViolationException.single(
        ErrorCodes.invalidImportLock,
        'Le champ de verrou « $key » n’a rien à faire dans un export : un '
        'import ne crée ni ne change jamais de verrou. Retirez-le, importez '
        'le bloc, puis verrouillez-le.',
      );
    }
    if (!known.contains(key)) {
      throw RuleViolationException.single(
        ErrorCodes.invalidImportFile,
        'Champ inconnu « $key ».',
      );
    }
  }
}

/// Runs [read]; its failures become violations that start with [place]. They
/// may quote the file: cut short, without control characters.
T _located<T>(String? place, T Function() read) {
  String message(String text) {
    final clean = cleanBlockName(
      text.length > _maxMessage ? '${text.substring(0, _maxMessage)}…' : text,
    );
    return place == null ? clean : '$place : $clean';
  }

  try {
    return read();
  } on RuleViolationException catch (e) {
    throw RuleViolationException([
      for (final v in e.violations) RuleViolation(v.code, message(v.message)),
    ]);
  } on FormatException catch (e) {
    throw RuleViolationException.single(
      ErrorCodes.invalidImportFile,
      message('contenu invalide (${e.message}).'),
    );
  }
}

const _maxMessage = 400;
