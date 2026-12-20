import 'dart:convert';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/storage/data_paths.dart';
import 'package:verroudns_daemon/src/storage/state_store.dart';

// Files of the degraded mode (decision 009 §7): the NextDNS profile id kept
// apart from the state, the start of the degraded mode, and the journal of
// every entry into it.

/// `profile.json`: the last known NextDNS profile id.
final class ProfileStore {
  ProfileStore(this.file);

  final File file;

  /// The stored id, `null` when missing, unreadable or not a valid id.
  String? read() {
    try {
      if (!file.existsSync()) return null;
      final json = asJsonMap(jsonDecode(file.readAsStringSync()), 'profile');
      final id = json['profileId'];
      return id is String && EngineState.isValidProfileId(id) ? id : null;
    } on Object {
      return null;
    }
  }

  /// Writes [profileId] atomically (no-op when already stored).
  Future<void> write(String profileId) async {
    if (read() == profileId) return;
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(
      jsonEncode({'schemaVersion': 1, 'profileId': profileId}),
      flush: true,
    );
    await temp.rename(file.path);
  }
}

/// `degraded-since.json`: when the degraded mode started (trusted time).
/// Kept across restarts; the earliest date wins.
final class DegradedSinceStore {
  DegradedSinceStore(this.file);

  final File file;

  DateTime? read() {
    try {
      if (!file.existsSync()) return null;
      final json = asJsonMap(jsonDecode(file.readAsStringSync()), 'degraded');
      final raw = json['since'];
      final since = raw is String ? DateTime.tryParse(raw) : null;
      return since != null && since.isUtc ? since : null;
    } on Object {
      return null;
    }
  }

  /// Records [since] unless an earlier date is already stored. Returns the
  /// date in force.
  Future<DateTime> record(DateTime since) async {
    final existing = read();
    if (existing != null && !existing.isAfter(since)) return existing;
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(
      jsonEncode({'schemaVersion': 1, 'since': _utc(since)}),
      flush: true,
    );
    await temp.rename(file.path);
    return since;
  }

  Future<void> clear() async {
    if (file.existsSync()) await file.delete();
  }
}

/// Records an entry into the degraded mode, before anything else is done:
/// the unreadable files are copied to `corrupt\<date>\` and one line is
/// appended to `logs\degraded.log` (decision 009 §7). Returns the folder of
/// the copies. Never throws: a failure is written in the returned text.
String recordDegradedEntry(
  DataPaths paths,
  StateUnreadableException error,
  DateTime systemNow,
) {
  final stamp = _utc(systemNow).replaceAll(':', '-').replaceAll('.', '-');
  final target = Directory(
    '${paths.corrupt.path}${Platform.pathSeparator}$stamp',
  );
  final notes = <String>[];
  try {
    target.createSync(recursive: true);
    for (final file in error.existingFiles) {
      final name = file.uri.pathSegments.last;
      file.copySync('${target.path}${Platform.pathSeparator}$name');
    }
  } on Object catch (e) {
    notes.add('copie en échec : $e');
  }
  final line = [
    _utc(systemNow),
    'mode dégradé',
    for (final (file, why) in error.attempts)
      '${file.uri.pathSegments.last} → ${why.replaceAll('\n', ' ')}',
    'copies : ${target.path}',
    ...notes,
  ].join(' | ');
  try {
    paths.logs.createSync(recursive: true);
    paths.degradedLog.writeAsStringSync(
      '$line\n',
      mode: FileMode.append,
      flush: true,
    );
  } on Object catch (e) {
    notes.add('journal en échec : $e');
  }
  return [target.path, ...notes].join(' ; ');
}

String _utc(DateTime instant) => instant.toUtc().toIso8601String();
