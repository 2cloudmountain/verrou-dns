import 'dart:async';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/storage/data_paths.dart';
import 'package:verroudns_daemon/src/storage/state_copy.dart';

/// Neither the state file nor any backup can be trusted. The engine must not
/// use an empty state, which would unblock everything (fail-closed): it
/// enters the degraded mode instead (decision 009 §7).
final class StateUnreadableException implements Exception {
  StateUnreadableException(this.attempts);

  /// Every file tried, in order, with why it was refused.
  final List<(File, String)> attempts;

  /// The files that exist (to copy aside for the analysis).
  List<File> get existingFiles => [
    for (final (file, _) in attempts)
      if (file.existsSync()) file,
  ];

  String get message =>
      [for (final (file, error) in attempts) '${file.path}: $error'].join('; ');

  @override
  String toString() => 'StateUnreadableException: $message';
}

/// The state read at start, and the file it came from.
///
/// `restoredLocks` lists the blocks whose lock was taken from an older file
/// than `source` (see [mergeBackupLocks]); empty when `state.json` was read.
typedef LoadedState = ({
  EngineState state,
  File? source,
  List<String> restoredLocks,
});

/// Merges the locks of [older] states into [chosen], so that falling back
/// to a backup never shortens or drops a lock (decision 015, §5.2).
///
/// [chosen] is the backup the engine falls back to; [older] are the other
/// readable files. For each block, the lock with the latest end is kept,
/// whichever file holds it (fail-closed: a successful early exit just
/// before the corruption is undone). A locked block missing from [chosen]
/// is added back.
///
/// When the lock comes from an older file, the block keeps the content of
/// [chosen] only if it is a hardening of the locked content (the lock rules
/// of core); otherwise the locked content of the older file is used.
///
/// Locks already over at the latest `lastKnownTrustedTime` of all files (a
/// trusted time that was reached) are ignored. Other ended locks are removed
/// by the engine with the trusted clock, as usual.
///
/// With a restored lock, the VPN allowed is the one of the file the lock
/// comes from (none if several files disagree), without a waiting change: a
/// VPN chosen after an early exit that is undone must not outlive it
/// (decision 024).
({EngineState state, List<String> restored}) mergeBackupLocks(
  EngineState chosen,
  Iterable<EngineState> older,
) {
  var floor = chosen.lastKnownTrustedTime;
  for (final state in older) {
    final known = state.lastKnownTrustedTime;
    if (known != null && (floor == null || known.isAfter(floor))) {
      floor = known;
    }
  }
  final blocks = [...chosen.blocks];
  final restored = <String>[];
  final vpnIds = <String>{};
  for (final state in older) {
    for (final locked in state.blocks) {
      final lock = locked.lock;
      if (lock == null || settleLock(lock, floor) == null) continue;
      final index = blocks.indexWhere((b) => b.id == locked.id);
      if (index < 0) {
        blocks.add(locked);
      } else {
        final current = blocks[index];
        final currentLock = current.lock;
        if (currentLock != null && !_isStronger(lock, currentLock)) {
          continue;
        }
        final kept = current.withLock(lock);
        blocks[index] = validateBlockUpdate(locked, kept).isEmpty
            ? kept
            : locked;
      }
      if (!restored.contains(locked.id)) restored.add(locked.id);
      vpnIds.add(state.vpnId);
    }
  }
  if (restored.isEmpty) return (state: chosen, restored: const []);
  return (
    state: chosen.copyWith(
      blocks: blocks,
      vpnId: vpnIds.length == 1 ? vpnIds.single : kNoVpnId,
      clearVpnChange: true,
    ),
    restored: restored,
  );
}

/// When [lock] ends if nothing else happens: its end, or the end of its
/// running exit countdown if sooner (see `settleLock`). `null`: never (a
/// mode A lock without end).
DateTime? _effectiveEnd(Lock lock) => switch (lock.exitState) {
  CountdownRunning(:final endsAt)
      when lock.until == null || endsAt.isBefore(lock.until!) =>
    endsAt,
  _ => lock.until,
};

/// Whether [a] must replace [b]. A lock « jusqu’au » beats a lock « pendant
/// les créneaux » whatever their ends: that one can be removed as soon as it
/// is suspended.
bool _isStronger(Lock a, Lock b) => a.mode == b.mode
    ? _endsLater(_effectiveEnd(a), _effectiveEnd(b))
    : a.mode == LockMode.until;

/// Whether end [a] is later than end [b] (`null` never ends).
bool _endsLater(DateTime? a, DateTime? b) =>
    b != null && (a == null || a.isAfter(b));

/// Persists the [EngineState] (decision 006 §2, decision 009 §7).
///
/// Writes are atomic (temporary file, flush, rename) and serialized. Before
/// each write the previous versions rotate: `state.json` becomes `.bak1`,
/// `.bak1` becomes `.bak2`, `.bak2` becomes `.bak3`.
///
/// Each write also goes to [copy], outside the data folder (decision 024,
/// D7). A copy that cannot be written never fails the write: it is reported
/// in [copyError] and tried again by [syncCopy].
final class StateStore {
  StateStore(this.paths, {this.copy});

  final DataPaths paths;

  /// `null` when the engine is not installed.
  final StateCopy? copy;
  Future<void> _pending = Future<void>.value();
  bool _copyPaused = false;
  String? _copyError;

  /// Why the copy could not be written, `null` when it is in place.
  String? get copyError => _copyError;

  /// Files tried at start, most recent first.
  List<File> get candidates => [
    paths.state,
    ?copy?.file,
    ...paths.stateBackups,
    paths.legacyStateBackup,
  ];

  /// Reads the state: see [loadWithSource].
  EngineState load() => loadWithSource().state;

  /// Reads the state from the first readable file of [candidates]. A first
  /// start (no file at all) gives [EngineState.initial] with no source.
  /// Throws [StateUnreadableException] when files exist but none can be
  /// read.
  ///
  /// When `state.json` cannot be read, the backup used gets the locks of
  /// every other readable file merged in ([mergeBackupLocks], decision 015
  /// §5.2): a rolled-back or damaged state never shortens a lock. The copy
  /// comes first, unless the last backup proves that it is older.
  ///
  /// [allowFirstStart] is false for an installed engine: `install` writes
  /// the first state before starting it, so no file at all means they were
  /// deleted, and the engine must not run on an empty state (decision 015,
  /// F3).
  LoadedState loadWithSource({bool allowFirstStart = true}) {
    final files = candidates;
    if (!files.any((f) => f.existsSync())) {
      if (allowFirstStart) {
        return (
          state: EngineState.initial(),
          source: null,
          restoredLocks: const [],
        );
      }
      throw StateUnreadableException([
        for (final file in files) (file, 'absent'),
      ]);
    }
    final attempts = <(File, String)>[];
    final readable = <(File, EngineState)>[];
    for (final file in files) {
      if (!file.existsSync()) {
        attempts.add((file, 'absent'));
        continue;
      }
      try {
        final state = EngineState.parse(file.readAsStringSync());
        if (file.path == paths.state.path) {
          return (state: state, source: file, restoredLocks: const []);
        }
        readable.add((file, state));
      } on Object catch (e) {
        attempts.add((file, _describe(e)));
      }
    }
    if (readable.isEmpty) throw StateUnreadableException(attempts);
    if (readable.length > 1 &&
        readable.first.$1.path == copy?.file.path &&
        _isOlder(readable[0].$2, readable[1].$2)) {
      readable.insert(1, readable.removeAt(0));
    }
    final (source, chosen) = readable.first;
    final merged = mergeBackupLocks(chosen, [
      for (final (_, state) in readable.skip(1)) state,
    ]);
    return (
      state: merged.state,
      source: source,
      restoredLocks: merged.restored,
    );
  }

  /// Why a file was refused, without any of its content: a
  /// [FormatException] quotes the text around the error, blocked domains
  /// included, and the logs are readable by every user.
  static String _describe(Object error) => switch (error) {
    FormatException(:final message, :final offset) =>
      'FormatException: $message${offset == null ? '' : ' (position $offset)'}',
    RuleViolationException(:final codes) => codes.join(', '),
    FileSystemException() => '$error',
    _ => '${error.runtimeType}',
  };

  /// Whether [a] was written before [b], from the trusted time each knows.
  static bool _isOlder(EngineState a, EngineState b) {
    final timeA = a.lastKnownTrustedTime;
    final timeB = b.lastKnownTrustedTime;
    return timeB != null && (timeA == null || timeA.isBefore(timeB));
  }

  /// Writes [copy] again if it is missing or differs from [state], the state
  /// in force. Never call it on a state that could not be read.
  Future<void> syncCopy(EngineState state) {
    final encoded = state.encode();
    return _pending = _pending.then((_) => _writeCopy(encoded));
  }

  /// No more copy from now on, and none in progress once it completes: the
  /// uninstallation deletes it.
  Future<void> pauseCopy() {
    _copyPaused = true;
    return _pending;
  }

  void resumeCopy() => _copyPaused = false;

  /// Never throws.
  Future<void> _writeCopy(String encoded) async {
    final target = copy;
    if (target == null || _copyPaused || target.holds(encoded)) return;
    try {
      await target.write(encoded);
      _copyError = null;
    } on Object catch (e) {
      _copyError = 'Copie de secours de l’état non écrite : $e';
    }
  }

  /// Writes [state]. Calls are queued: the last one wins, none interleave.
  Future<void> save(EngineState state) {
    final encoded = state.encode();
    final next = _pending.then((_) => _write(encoded));
    // A failed write must not block the following ones.
    _pending = next.catchError((Object _) {});
    return next;
  }

  Future<void> _write(String encoded) async {
    await paths.directory.create(recursive: true);
    final main = paths.state;
    final temp = File('${main.path}.tmp');
    await temp.writeAsString(encoded, flush: true);
    final backups = paths.stateBackups;
    for (var i = backups.length - 1; i > 0; i--) {
      if (backups[i - 1].existsSync()) {
        await backups[i - 1].rename(backups[i].path);
      }
    }
    if (main.existsSync()) await main.copy(backups.first.path);
    await temp.rename(main.path);
    await _writeCopy(encoded);
  }
}
