import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/storage/data_paths.dart';
import 'package:verroudns_daemon/src/storage/state_store.dart';
import 'package:verroudns_daemon/src/system/binary_files.dart';
import 'package:verroudns_daemon/src/system/file_hash.dart';

// Locked update, option B (docs/propositions/mise-a-jour-v1.md, decision
// 018). The CLI asks (`POST /v1/update`, admin token), the engine decides:
//
// 1. the release folder is copied into `update\incoming\` (SYSTEM / root
//    only), so nothing can change between the checks and the install;
// 2. signature, manifest rules of `core` and file hashes are checked there,
//    then the copy becomes `update\staging\` and `update\request.json`;
// 3. with a locked block, it waits [kLockedUpdateDelay] on the trusted
//    time (cancellable); without one, it is applied at once;
// 4. applying: the previous binary goes to `update\previous\`, the new one
//    becomes the spare copy then the installed binary, `pending.json` is
//    written and the engine exits to be restarted on the new binary;
// 5. the new engine confirms once it serves and filters (`highest.json`,
//    decision 024 D9), or the guardian puts the previous binary back
//    after [kUpdateValidationWindow] ([UpdateWatch]).

/// Files of the update, under `update\` in the data directory.
final class UpdatePaths {
  UpdatePaths(this.data);

  final DataPaths data;

  Directory get root => _dir('update');
  Directory get incoming => _dir('update${_sep}incoming');
  Directory get staging => _dir('update${_sep}staging');
  Directory get previous => _dir('update${_sep}previous');

  /// Verified update waiting for its delay.
  File get request => _file('request.json');

  /// Applied update waiting for the new engine's confirmation.
  File get pending => _file('pending.json');

  /// Highest version ever installed (no downgrade, even by hand).
  File get highest => _file('highest.json');

  /// State as it was before applying, put back with the previous binary.
  File get stateBefore => _file('state-before.json');

  /// One line per update event, readable by the users (no secret).
  File get log => File('${data.logs.path}${_sep}update.log');

  static final String _sep = Platform.pathSeparator;

  File _file(String name) => File('${root.path}$_sep$name');

  Directory _dir(String path) => Directory('${data.directory.path}$_sep$path');
}

/// Puts the binary of a release in place. One per platform.
abstract interface class ReleaseInstaller {
  /// Name of the executable in a release for this engine (`verroudns.exe`,
  /// `verroudns`, `verroudns-dev`): the only file a release may carry.
  String get executableName;

  /// Copies [source] (the new or the previous binary) over the spare copy
  /// first, then over the installed binary, so that the guardian, which
  /// puts back an installed binary that differs from the spare one, never
  /// undoes the change. Throws when a copy fails.
  Future<void> putInPlace(File source, void Function(String) log);

  /// The spare copy of the binary in use (the guardian's reference).
  File get spareExecutable;

  /// Restarts the guardian so it runs the new binary too.
  Future<void> restartGuardian(void Function(String) log);

  /// Restarts the engine (rollback by the guardian).
  Future<void> restartEngine(void Function(String) log);
}

/// What the engine tells the manager about itself when it is asked.
typedef UpdateContext = ({
  bool degraded,
  bool uninstalling,
  bool anyLocked,
  DateTime? trustedNow,
});

/// Owns the update files and rules of one engine.
final class UpdateManager {
  UpdateManager({
    required this.paths,
    required this.installer,
    required this.platform,
    required this.current,
    required this.wallClock,
    this.publicKeys = kReleasePublicKeys,
    this.delay = kLockedUpdateDelay,
    this.devBuild = kVerrouDev,
    this.stateSchemaVersion = EngineState.schemaVersion,
    Future<String?> Function(File file)? hashFile,
    Stopwatch? sinceStart,
  }) : hashFile = hashFile ?? sha256Of,
       _sinceStart = sinceStart ?? (Stopwatch()..start()),
       _startedPending = paths.pending.existsSync();

  final UpdatePaths paths;
  final ReleaseInstaller installer;

  /// `windows-x64`, `macos-arm64`… ([releasePlatform]).
  final String platform;

  /// Version of the running engine.
  final ReleaseVersion current;

  /// Wall clock, for the log and `pending.json` only (never for a delay).
  final DateTime Function() wallClock;
  final List<List<int>> publicKeys;
  final Duration delay;
  final bool devBuild;
  final int stateSchemaVersion;
  final Future<String?> Function(File file) hashFile;

  /// Runs since this engine started.
  final Stopwatch _sinceStart;

  /// An update waited for its confirmation when this engine started, and has
  /// not been settled by it.
  bool _startedPending;

  bool _applying = false;

  /// The binaries are being replaced now.
  bool get isApplying => _applying;

  /// The guardian took the update back while this engine was starting: the
  /// previous version is about to run again, with what it needs.
  bool get rolledBack => _startedPending && !paths.pending.existsSync();

  /// Applying now, or applied and not yet confirmed by the new engine.
  bool get inProgress => _applying || paths.pending.existsSync();

  // --- Request ------------------------------------------------------------

  /// Copies, verifies and queues the release in [request]. Throws
  /// [RuleViolationException] when refused; nothing queued then (a request
  /// already queued stays). Returns what is now waiting.
  Future<PendingUpdateView> request(
    UpdateRequest request,
    UpdateContext context,
  ) async {
    _refuseIfUnavailable(context);
    final source = Directory(request.source);
    if (!source.isAbsolute || !source.existsSync()) {
      throw RuleViolationException.single(
        ErrorCodes.updateBadManifest,
        'Dossier de la mise à jour introuvable : ${request.source} (donner '
        'un chemin absolu).',
      );
    }
    final incoming = paths.incoming;
    await _deleteDir(incoming);
    await incoming.create(recursive: true);
    try {
      final manifest = await _copyAndVerify(source, incoming);
      // The new request replaces any older one and starts its delay again.
      await _deleteDir(paths.staging);
      await incoming.rename(paths.staging.path);
      final requestedAt = context.anyLocked ? context.trustedNow : null;
      await _writeJson(paths.request, {
        ...manifest.version.toJson(),
        'requestedAt': requestedAt == null ? null : _instant(requestedAt),
      });
      final when = context.anyLocked
          ? 'verrou actif : délai de ${_human(delay)}'
          : 'aucun verrou : application immédiate';
      _record('Mise à jour ${manifest.version} vérifiée, en attente ($when).');
      return view(context)!;
    } on Object {
      await _deleteDir(incoming);
      rethrow;
    }
  }

  /// Drops the queued update.
  Future<void> cancel() async {
    if (_applying) {
      throw RuleViolationException.single(
        ErrorCodes.updateInProgress,
        'La mise à jour est déjà en train de s’installer.',
      );
    }
    if (!paths.request.existsSync()) {
      throw RuleViolationException.single(
        ErrorCodes.updateNothingPending,
        'Aucune mise à jour en attente.',
      );
    }
    final waiting = _readRequest();
    await _clearQueue();
    _record('Mise à jour ${waiting?.version ?? '?'} annulée.');
  }

  /// The queued update, `null` when none.
  PendingUpdateView? view(UpdateContext context) {
    final waiting = _readRequest();
    if (waiting == null) return null;
    return PendingUpdateView(
      version: waiting.version.version,
      build: waiting.version.build,
      requestedAt: waiting.requestedAt,
      readyAt: updateReadyAt(
        anyLocked: context.anyLocked,
        requestedAt: waiting.requestedAt,
        now: context.trustedNow ?? wallClock(),
        delay: delay,
      ),
    );
  }

  /// Called on every health tick: starts the delay with the first trusted
  /// time, and says whether the queued update may be applied now.
  Future<bool> due(UpdateContext context) async {
    if (inProgress || context.degraded || context.uninstalling) return false;
    final waiting = _readRequest();
    if (waiting == null) return false;
    if (!context.anyLocked) return true;
    final trusted = context.trustedNow;
    if (trusted == null) return false;
    if (waiting.requestedAt == null) {
      // Locked, and no trusted time at the request (or the lock came
      // after it): the delay starts now.
      await _writeJson(paths.request, {
        ...waiting.version.toJson(),
        'requestedAt': _instant(trusted),
      });
      return false;
    }
    return !trusted.isBefore(waiting.requestedAt!.add(delay));
  }

  // --- Apply --------------------------------------------------------------

  /// Checks the staged release again, then puts it in place. On success the
  /// caller stops the engine so that the service restarts on the new
  /// binary. On failure the previous binary is put back and the error is
  /// rethrown; the queue is dropped.
  Future<ReleaseVersion> apply(UpdateContext context) async {
    _refuseIfUnavailable(context);
    _applying = true;
    try {
      final manifest = await _verify(paths.staging);
      final exe = installer.executableName;
      final newBinary = File(_child(paths.staging, exe));
      final previous = paths.previous;
      await _deleteDir(previous);
      await previous.create(recursive: true);
      final oldBinary = File(_child(previous, exe));
      await copyToDisk(installer.spareExecutable, oldBinary);
      if (paths.data.state.existsSync()) {
        await copyToDisk(paths.data.state, paths.stateBefore);
      }
      await _writeJson(paths.pending, {
        'from': current.toJson(),
        'to': manifest.version.toJson(),
        'appliedAt': _instant(wallClock()),
      });
      try {
        await installer.putInPlace(newBinary, _record);
      } on Object catch (e) {
        _record(
          'Mise à jour ${manifest.version} en échec ($e) : retour à $current.',
        );
        try {
          await installer.putInPlace(oldBinary, _record);
        } on Object catch (e2) {
          _record('Retour à $current en échec : $e2');
        }
        await _deleteFile(paths.pending);
        rethrow;
      }
      await _clearQueue();
      _record(
        'Mise à jour ${manifest.version} installée : redémarrage du moteur '
        '(validation sous ${_human(kUpdateValidationWindow)}, sinon retour '
        'automatique à $current).',
      );
      return manifest.version;
    } on Object {
      await _clearQueue();
      rethrow;
    } finally {
      _applying = false;
    }
  }

  // --- After the restart --------------------------------------------------

  /// This engine was started by an update that is not confirmed yet.
  bool get awaitsConfirmation {
    final to = _readJson(paths.pending)?['to'];
    try {
      return to != null &&
          ReleaseVersion.fromJson(asJsonMap(to, 'to')) == current;
    } on Object {
      return false;
    }
  }

  /// Too late to confirm: the guardian may be putting the previous version
  /// back. Its own [kUpdateValidationWindow] starts between the update and
  /// the start of this engine, hence the margin on both.
  bool get confirmationExpired {
    if (_sinceStart.elapsed >=
        kUpdateValidationWindow - const Duration(seconds: 30)) {
      return true;
    }
    final appliedAt = switch (_readJson(paths.pending)?['appliedAt']) {
      final String text => DateTime.tryParse(text),
      _ => null,
    };
    return appliedAt != null &&
        wallClock().difference(appliedAt) >=
            kUpdateValidationWindow - const Duration(seconds: 15);
  }

  /// Called by the new engine once it serves. Confirms the update when it
  /// is the expected version; returns a line for the engine log, `null`
  /// when no update was pending. A degraded engine never confirms: the
  /// guardian then puts the previous version back.
  Future<String?> confirmStartup({required bool degraded}) async {
    final pending = _readJson(paths.pending);
    if (rolledBack) return 'Mise à jour reprise par le gardien.';
    if (pending == null && !paths.pending.existsSync()) {
      await _rememberHighest(current);
      return null;
    }
    final ReleaseVersion to;
    try {
      to = ReleaseVersion.fromJson(asJsonMap(pending?['to'], 'to'));
    } on Object {
      await _settlePending();
      return 'pending.json illisible : supprimé.';
    }
    if (to != current) {
      // The previous binary runs again: put back by the guardian, or never
      // replaced because the installation was cut short.
      await _putPreviousBack(pending!);
      await _settlePending();
      _record('Mise à jour $to non validée : $current tourne.');
      return 'Mise à jour $to non validée : $current tourne.';
    }
    if (degraded) {
      return 'Mise à jour $to : état illisible, pas de validation (retour '
          'automatique par le gardien).';
    }
    await _rememberHighest(current);
    await _settlePending();
    await _deleteFile(paths.stateBefore);
    _record('Mise à jour $current validée.');
    try {
      await installer.restartGuardian(_record);
    } on Object catch (e) {
      _record('Redémarrage du gardien en échec : $e');
    }
    return 'Mise à jour $current validée.';
  }

  // --- Internals ----------------------------------------------------------

  Future<void> _settlePending() async {
    await _deleteFile(paths.pending);
    _startedPending = false;
  }

  /// An installation cut between the spare copy and the installed binary
  /// leaves the new version as the spare one: the next try would keep it as
  /// the « previous » version, and a failed update could not be undone.
  Future<void> _putPreviousBack(JsonMap pending) async {
    final ReleaseVersion from;
    try {
      from = ReleaseVersion.fromJson(asJsonMap(pending['from'], 'from'));
    } on Object {
      return;
    }
    final previous = File(_child(paths.previous, installer.executableName));
    // Another version was installed by hand since: it stays.
    if (from != current || !previous.existsSync()) return;
    if (await hashFile(previous) == await hashFile(installer.spareExecutable)) {
      return;
    }
    await installer.putInPlace(previous, _record);
  }

  void _refuseIfUnavailable(UpdateContext context) {
    final violations = validateUpdateContext(
      degraded: context.degraded,
      uninstalling: context.uninstalling,
      inProgress: inProgress,
    );
    if (violations.isNotEmpty) throw RuleViolationException(violations);
  }

  /// Copies the manifest, its signature and the files it lists from
  /// [source] into [target], then verifies the copy.
  Future<ReleaseManifest> _copyAndVerify(
    Directory source,
    Directory target,
  ) async {
    for (final name in [kReleaseManifestFileName, kReleaseSignatureFileName]) {
      final file = File(_child(source, name));
      if (!file.existsSync()) {
        throw RuleViolationException.single(
          ErrorCodes.updateBadManifest,
          '$name absent du dossier ${source.path}.',
        );
      }
      await file.copy(_child(target, name));
    }
    final manifest = await _readManifest(target);
    for (final name in manifest.files.keys) {
      final file = File(_child(source, name));
      if (!file.existsSync()) {
        throw RuleViolationException.single(
          ErrorCodes.updateFileMismatch,
          '$name absent du dossier ${source.path}.',
        );
      }
      await file.copy(_child(target, name));
    }
    return await _verify(target);
  }

  /// Verifies a copied release: signature, rules, files.
  Future<ReleaseManifest> _verify(Directory dir) async {
    final manifest = await _readManifest(dir);
    final violations = validateUpdate(
      manifest: manifest,
      current: current,
      highestInstalled: _readHighest(),
      platform: platform,
      stateSchemaVersion: stateSchemaVersion,
      degraded: false,
      uninstalling: false,
      updateInProgress: false,
      devBuild: devBuild,
    );
    if (violations.isNotEmpty) throw RuleViolationException(violations);
    final exe = installer.executableName;
    if (manifest.files.length != 1 || !manifest.files.containsKey(exe)) {
      throw RuleViolationException.single(
        ErrorCodes.updateBadManifest,
        'Le manifeste doit lister un seul fichier, « $exe » '
        '(trouvé : ${manifest.files.keys.join(', ')}).',
      );
    }
    for (final MapEntry(key: name, value: wanted) in manifest.files.entries) {
      if (await hashFile(File(_child(dir, name))) != wanted) {
        throw RuleViolationException.single(
          ErrorCodes.updateFileMismatch,
          'L’empreinte de $name ne correspond pas au manifeste.',
        );
      }
    }
    return manifest;
  }

  /// Reads and checks the signature, then parses the manifest of [dir].
  Future<ReleaseManifest> _readManifest(Directory dir) async {
    final bytes = await File(_child(dir, kReleaseManifestFileName))
        .readAsBytes();
    final signature = decodeReleaseSignature(
      await File(_child(dir, kReleaseSignatureFileName)).readAsString(),
    );
    if (signature == null ||
        !await verifyReleaseSignature(bytes, signature, publicKeys)) {
      throw RuleViolationException.single(
        ErrorCodes.updateBadSignature,
        publicKeys.isEmpty
            ? 'Aucune clé de signature dans ce moteur : il refuse toute '
                  'mise à jour.'
            : 'Signature de release.json invalide : cette version ne vient '
                  'pas du propriétaire, ou a été modifiée.',
      );
    }
    try {
      return ReleaseManifest.parse(bytes);
    } on FormatException catch (e) {
      throw RuleViolationException.single(
        ErrorCodes.updateBadManifest,
        'release.json invalide : ${e.message}',
      );
    }
  }

  ({ReleaseVersion version, DateTime? requestedAt})? _readRequest() {
    final json = _readJson(paths.request);
    if (json == null || !paths.staging.existsSync()) return null;
    try {
      final raw = json['requestedAt'];
      return (
        version: ReleaseVersion.fromJson(json),
        requestedAt: raw is String ? DateTime.parse(raw).toUtc() : null,
      );
    } on Object {
      return null;
    }
  }

  ReleaseVersion? _readHighest() {
    final json = _readJson(paths.highest);
    if (json == null) return null;
    try {
      return ReleaseVersion.fromJson(json);
    } on Object {
      return null;
    }
  }

  Future<void> _rememberHighest(ReleaseVersion version) async {
    final known = _readHighest();
    if (known != null && !(version > known)) return;
    await _writeJson(paths.highest, version.toJson());
  }

  Future<void> _clearQueue() async {
    await _deleteFile(paths.request);
    await _deleteDir(paths.staging);
    await _deleteDir(paths.incoming);
  }

  void _record(String message) => appendUpdateLog(paths, wallClock(), message);

  static String _child(Directory dir, String name) =>
      '${dir.path}${Platform.pathSeparator}$name';

  static String _human(Duration d) =>
      d.inHours >= 1 ? '${d.inHours} h' : '${d.inSeconds} s';
}

/// Refusals that do not depend on the release.
List<RuleViolation> validateUpdateContext({
  required bool degraded,
  required bool uninstalling,
  required bool inProgress,
}) => [
  if (uninstalling)
    const RuleViolation(
      ErrorCodes.updateUnavailable,
      'Mise à jour impossible : la désinstallation est en cours.',
    )
  else if (degraded)
    const RuleViolation(
      ErrorCodes.updateUnavailable,
      'Mise à jour impossible : l’état est illisible (mode dégradé).',
    )
  else if (inProgress)
    const RuleViolation(
      ErrorCodes.updateInProgress,
      'Une mise à jour est déjà en train de s’installer.',
    ),
];

/// Watches `pending.json` from the guardian: when the new engine has not
/// confirmed within [window], puts the previous binary and state back and
/// restarts the engine (decision 018). Fail-closed: the previous version
/// keeps the same locks.
final class UpdateWatch {
  UpdateWatch({
    required this.paths,
    required this.installer,
    required this.wallClock,
    this.window = kUpdateValidationWindow,
    Stopwatch Function()? stopwatch,
  }) : _newStopwatch = stopwatch ?? (() => Stopwatch()..start());

  final UpdatePaths paths;
  final ReleaseInstaller installer;
  final DateTime Function() wallClock;
  final Duration window;
  final Stopwatch Function() _newStopwatch;

  String? _seen;
  Stopwatch? _watch;

  /// One check, every guardian cycle. Never throws.
  Future<void> check(void Function(String) log) async {
    try {
      final file = paths.pending;
      if (!file.existsSync()) {
        _seen = null;
        _watch = null;
        return;
      }
      final content = file.readAsStringSync();
      if (content != _seen) {
        // Monotonic time from when this guardian first saw it: a changed
        // wall clock cannot shorten or stretch the window.
        _seen = content;
        _watch = _newStopwatch();
        return;
      }
      if (_watch!.elapsed < window) return;
      await rollBack(log);
    } on Object catch (e) {
      log('Gardien : suivi de la mise à jour en échec : $e');
    }
  }

  /// The state of before the update, with the locks set or extended since: a
  /// rollback never shortens a lock.
  String _stateToRestore() {
    final before = paths.stateBefore.readAsStringSync();
    try {
      final merged = mergeBackupLocks(EngineState.parse(before), [
        EngineState.parse(paths.data.state.readAsStringSync()),
      ]);
      return merged.restored.isEmpty ? before : merged.state.encode();
    } on Object {
      // The newer version may write a state this one cannot read.
      return before;
    }
  }

  /// Puts back `update\previous\` and `state-before.json`.
  Future<void> rollBack(void Function(String) log) async {
    final previous = File(
      '${paths.previous.path}${Platform.pathSeparator}'
      '${installer.executableName}',
    );
    if (!previous.existsSync()) {
      await paths.pending.delete();
      appendUpdateLog(
        paths,
        wallClock(),
        'Mise à jour non validée, mais pas de version précédente gardée.',
      );
      return;
    }
    await installer.putInPlace(previous, log);
    if (paths.stateBefore.existsSync()) {
      final state = paths.data.state;
      final temp = File('${state.path}.tmp');
      await temp.writeAsString(_stateToRestore(), flush: true);
      await temp.rename(state.path);
      await paths.stateBefore.delete();
    }
    await paths.pending.delete();
    final message =
        'Mise à jour non validée sous ${window.inMinutes} min : version '
        'précédente remise par le gardien.';
    appendUpdateLog(paths, wallClock(), message);
    log('Gardien : $message');
    await installer.restartEngine(log);
    _seen = null;
    _watch = null;
  }
}

/// Appends a line to `logs\update.log`. Never throws.
void appendUpdateLog(UpdatePaths paths, DateTime now, String message) {
  try {
    paths.log.parent.createSync(recursive: true);
    paths.log.writeAsStringSync(
      '${_instant(now)}  $message\n',
      mode: FileMode.append,
      flush: true,
    );
  } on Object {
    // The log is a convenience; the update itself does not depend on it.
  }
}

/// Platform name of this engine in release manifests.
String releasePlatform() => Abi.current().toString().replaceAll('_', '-');

/// The running engine's version.
ReleaseVersion get currentRelease =>
    ReleaseVersion.parse(kVerrouVersion, kVerrouBuild);

JsonMap? _readJson(File file) {
  try {
    if (!file.existsSync()) return null;
    return asJsonMap(jsonDecode(file.readAsStringSync()), file.path);
  } on Object {
    return null;
  }
}

Future<void> _writeJson(File file, JsonMap json) async {
  await file.parent.create(recursive: true);
  final temp = File('${file.path}.tmp');
  await temp.writeAsString(jsonEncode(json), flush: true);
  await temp.rename(file.path);
}

Future<void> _deleteFile(File file) async {
  if (file.existsSync()) await file.delete();
}

Future<void> _deleteDir(Directory dir) async {
  if (dir.existsSync()) await dir.delete(recursive: true);
}

String _instant(DateTime instant) => instant.toUtc().toIso8601String();
