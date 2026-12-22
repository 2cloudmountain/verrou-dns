import 'dart:async';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_source.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_store.dart';

/// Keeps the anti-bypass list up to date (decision 024, D5): downloaded once
/// a day, refused by the rules of `core` when it looks wrong. Whatever goes
/// wrong, the list in use stays, without time limit, with a warning.
///
/// Nothing here blocks the engine: [tick] starts the work and returns.
final class BypassListManager {
  BypassListManager({
    required this.store,
    required this.source,
    required this.monotonic,
    required this.now,
    void Function(String message)? log,
  }) : _log = log ?? ((_) {});

  /// Age at which the list is downloaded again.
  static const updateInterval = Duration(hours: 24);

  /// Time between two tries while an older list is in use.
  static const retryWithList = Duration(hours: 1);

  /// Time between two tries without any list.
  static const retryWithoutList = Duration(minutes: 1);

  /// The same, when an update waits for the list to be confirmed.
  static const urgentRetry = Duration(seconds: 10);

  final BypassListStore store;
  final BypassListSource source;

  /// Paces the retries.
  final MonotonicClock monotonic;

  /// Best-effort time: dates the list, never used for a lock.
  final DateTime Function() now;
  final void Function(String message) _log;

  /// Called after another list came into use, or the warning changed.
  void Function()? onChanged;

  BypassList? _list;

  /// Why the last download did not give the list in use.
  String? _updateWarning;

  /// The list in use could not be written.
  String? _saveWarning;
  Duration? _lastAttempt;
  Duration? _lastRewrite;
  Future<void>? _running;
  Future<void>? _saving;
  bool _writesPaused = false;
  bool _closed = false;

  /// The list in use, `null` before the first download.
  BypassList? get list => _list;

  BypassListStatus get status => BypassListStatus(
    domainCount: _list?.domains.length ?? 0,
    updatedAt: _list?.updatedAt,
    warning:
        _updateWarning ??
        _saveWarning ??
        (_list == null
            ? 'Liste anti-contournement pas encore téléchargée : seuls les '
                  'blocs et la liste fixe sont appliqués.'
            : null),
  );

  /// Completes when no work is in progress (tests).
  Future<void> get idle => _running ?? Future<void>.value();

  /// Reads the saved list. A missing or damaged file is not an error: the
  /// next [tick] downloads the list.
  void load() {
    try {
      _list = store.load();
    } on Object catch (e) {
      _log('Liste anti-contournement abîmée, à télécharger de nouveau : $e');
    }
  }

  /// Starts what is due, if anything: a download, or writing the file again
  /// when it was deleted. [urgent]: a missing list is asked again sooner.
  void tick({bool urgent = false}) {
    if (_closed || _running != null) return;
    final Future<void> Function() work;
    final elapsed = monotonic.elapsed;
    if (_updateDue(elapsed, urgent: urgent)) {
      _lastAttempt = elapsed;
      work = _update;
    } else if (_list != null &&
        !store.exists &&
        _isPast(_lastRewrite, retryWithoutList, elapsed)) {
      _lastRewrite = elapsed;
      work = _rewrite;
    } else {
      return;
    }
    final run = work();
    _running = run;
    unawaited(run.whenComplete(() => _running = null));
  }

  bool _updateDue(Duration elapsed, {required bool urgent}) {
    final list = _list;
    if (list == null) {
      final interval = urgent ? urgentRetry : retryWithoutList;
      return _isPast(_lastAttempt, interval, elapsed);
    }
    final age = now().difference(list.updatedAt);
    // A list dated in the future: the clock was changed since.
    final stale = age >= updateInterval || age < const Duration(hours: -1);
    return stale && _isPast(_lastAttempt, retryWithList, elapsed);
  }

  static bool _isPast(Duration? last, Duration interval, Duration elapsed) =>
      last == null || elapsed - last >= interval;

  /// Never throws.
  Future<void> _update() async {
    final previous = _list;
    try {
      final text = await source.fetch();
      if (_closed) return;
      final list = BypassList(
        domains: acceptBypassList(
          text,
          previousCount: previous?.domains.length,
        ),
        updatedAt: now(),
      );
      _list = list;
      _updateWarning = null;
      _log(
        'Liste anti-contournement à jour : ${list.domains.length} domaines.',
      );
      await _save(list);
    } on Object catch (e) {
      if (_closed) return;
      final reason = switch (e) {
        BypassListRefusedException(:final message) => 'refusée, $message',
        BypassListDownloadException(:final message) => message,
        _ => '$e',
      };
      // From the end of the try: a slow failure must not be tried again at
      // once.
      _lastAttempt = monotonic.elapsed;
      _updateWarning = previous == null
          ? 'Liste anti-contournement absente : seuls les blocs et la liste '
                'fixe sont appliqués. Dernier essai : $reason.'
          : 'Liste anti-contournement pas mise à jour, l’ancienne reste '
                'appliquée. Dernier essai : $reason.';
      _log(_updateWarning!);
    }
    _notify();
  }

  Future<void> _rewrite() async {
    _log('Fichier de la liste anti-contournement disparu : réécrit.');
    await _save(_list!);
    _notify();
  }

  /// The list is in use even when it cannot be written.
  Future<void> _save(BypassList list) async {
    if (_closed || _writesPaused) return;
    final saving = store.save(list);
    _saving = saving;
    try {
      await saving;
      _saveWarning = null;
    } on Object catch (e) {
      _saveWarning = 'Liste anti-contournement appliquée mais pas enregistrée.';
      _log('$_saveWarning $e');
    } finally {
      _saving = null;
    }
  }

  /// Nothing is written until [resumeWrites]: the uninstallation archives
  /// and deletes the data directory. Completes once a write in progress is
  /// over (a download may go on).
  Future<void> pauseWrites() async {
    _writesPaused = true;
    try {
      await _saving;
    } on Object {
      // Reported by _save.
    }
  }

  /// The uninstallation failed, the engine goes on.
  void resumeWrites() => _writesPaused = false;

  void _notify() {
    if (_closed) return;
    try {
      onChanged?.call();
    } on Object catch (e, stack) {
      // Runs outside any request: an error here would stop the daemon.
      _log('Liste anti-contournement : erreur inattendue : $e\n$stack');
    }
  }

  /// Aborts the work in progress; [idle] completes shortly after.
  void close() {
    _closed = true;
    source.close();
  }
}
