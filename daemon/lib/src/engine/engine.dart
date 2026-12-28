import 'dart:async';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/assets/assets.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_manager.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_store.dart';
import 'package:verroudns_daemon/src/engine/block_service.dart';
import 'package:verroudns_daemon/src/engine/challenge_manager.dart';
import 'package:verroudns_daemon/src/engine/dns_control.dart';
import 'package:verroudns_daemon/src/engine/health.dart';
import 'package:verroudns_daemon/src/storage/degraded_store.dart';
import 'package:verroudns_daemon/src/storage/engine_config.dart';
import 'package:verroudns_daemon/src/storage/state_store.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';
import 'package:verroudns_daemon/src/update/update_manager.dart';

/// The degraded mode (decision 009 §7, decision 024 D8): the state and its
/// copy are unreadable. The engine is read-only and nothing resolves; the
/// uninstallation is possible after a delay of trusted time.
final class DegradedMode {
  DegradedMode({required this.store, this.since});

  final DegradedSinceStore store;

  /// Start of the degraded mode (trusted time), `null` until the first
  /// trusted time after it started.
  DateTime? since;
}

/// Does the uninstallation work of the platform (restore the system, remove
/// the services, archive the data). Called once the request is accepted.
typedef Uninstaller = Future<void> Function(void Function(String) log);

/// The engine: the only authority (PLAN §2.1). It owns the state, applies
/// the lock rules of `core`, keeps the filters of the local DNS in line with
/// the blocks, watches the DNS servers and runs the challenges (decision
/// 006, decision 024).
///
/// Every change of the state goes through one queue, so writes never
/// interleave. Loops run only after [start]; tests drive [refresh]
/// and [healthTick] directly.
final class Engine {
  Engine({
    required EngineState initialState,
    required this.store,
    required this.clock,
    required this.monotonic,
    required this.system,
    required this.dns,
    required this.config,
    required this.blocks,
    required this.challenges,
    this.killSwitch,
    this.degraded,
    this.uninstaller,
    this.updates,
    this.trustedTimeProbe,
    this.bypassList,
    this.nextDnsFiles = const [],
    this.zone = const SystemTimeZone(),
    this.passwordIterations = ExitPassword.defaultIterations,
    void Function(String message)? log,
  }) : _state = initialState,
       _log = log ?? _noLog,
       health = HealthMonitor(clock: monotonic);

  final StateStore store;
  final TrustedClock clock;
  final MonotonicClock monotonic;
  final SystemAdapter system;
  final DnsControl dns;
  final EngineConfig config;
  final BlockService blocks;
  final ChallengeManager challenges;

  /// Development kill switch, `null` in final builds (PLAN §7).
  final KillSwitch? killSwitch;

  /// Non-null when the state is lost: read-only, nothing resolves.
  final DegradedMode? degraded;

  /// `null` when the engine is not installed (`run --dry-run`).
  final Uninstaller? uninstaller;

  /// Locked update (decision 018), `null` when not installed.
  final UpdateManager? updates;

  /// Asks a trusted source for the time (it feeds [clock] itself), used on
  /// each health tick while the engine has no trusted time, and all along
  /// the degraded mode: no query is forwarded then, so nothing else brings
  /// the time, and the uninstallation delay would never elapse (decision
  /// 015, F4), or stop with the monotonic clock while the Mac sleeps.
  final Future<void> Function()? trustedTimeProbe;

  /// The downloaded anti-bypass list (decision 024), `null` in tests that do
  /// not need it.
  final BypassListManager? bypassList;

  /// Files of the versions with NextDNS, its API key included: erased once
  /// no update can be undone any more (decision 024, D10).
  final List<File> nextDnsFiles;
  final TimeZoneResolver zone;

  /// PBKDF2 iterations of new exit passwords (tests use few).
  final int passwordIterations;
  final HealthMonitor health;
  final void Function(String message) _log;

  EngineState _state;
  final _events = StreamController<EngineEvent>.broadcast();
  final _done = Completer<void>();
  Future<void> _queue = Future<void>.value();

  /// One exit password check at a time: concurrent tries must not get
  /// around the failure count.
  Future<void> _passwordTail = Future<void>.value();
  Set<String>? _lastLockedInForce;
  bool _filtersLoaded = false;

  /// What the bypass filter in place was made of.
  (BypassList?, String?)? _bypassFilterKey;

  bool _started = false;
  bool _closed = false;
  bool _settling = false;
  bool _uninstalling = false;
  bool _restartRequested = false;

  /// Set once this engine has confirmed (or refused) the update it may
  /// have been started for: no update is applied before, otherwise its own
  /// confirmation would see the new `pending.json` (CI, 2026-12-16).
  bool _updateStartupDone = false;
  Timer? _healthTimer;
  Timer? _refreshTimer;
  Timer? _countdownTimer;

  Set<String>? _lastBlocked;
  String? _systemError;

  /// Problems of the local servers (DNS, API), by name.
  final _listenerErrors = <String, String>{};
  String? _lastCopyError;
  String? _lastStatusKey;
  Duration? _lastDnsProbe;
  Duration? _lastTrustedTimePersist;

  EngineTimings get _timings => config.timings;

  EvaluationTime get _time => EvaluationTime.of(clock, zone: zone);

  /// Trusted time for what a suspended lock allows: unknown when it may be
  /// late, so that every lock is then in force (fail-closed). The filters
  /// and the end of the locks keep [_time]: late, they only last longer.
  DateTime? get _ruleNow => clock.mayBeLate ? null : clock.trustedNow;

  EvaluationTime get _ruleTime => EvaluationTime(
    trustedNow: _ruleNow,
    bestEffortNow: clock.bestEffortNow,
    zone: zone,
  );

  /// The current state, expired locks removed and due scheduled starts
  /// applied.
  EngineState get state => _settled();

  EngineState _settled() => blocks.settle(_state, _time, late: clock.mayBeLate);

  /// Ids of the blocks whose lock is in force now (decision 020).
  Iterable<String> _lockedInForce(EngineState current) => [
    for (final b in current.blocks)
      if (isLockInForce(b, _ruleNow)) b.id,
  ];

  /// `state.changed` and `countdown.tick` events, for the WebSocket.
  Stream<EngineEvent> get events => _events.stream;

  /// Completes when the engine stopped (kill switch or [stop]).
  Future<void> get done => _done.future;

  /// Feeds the health monitor with every DoH result (wired to
  /// `ResolverDnsControl.onResult`).
  void onDnsResult({required bool ok}) =>
      ok ? health.recordSuccess() : health.recordFailure();

  bool get isDegraded => degraded != null;

  /// The uninstallation was accepted and is running.
  bool get isUninstalling => _uninstalling;

  /// The engine stopped to be restarted by the service manager on a new
  /// binary (locked update applied).
  bool get restartRequested => _restartRequested;

  /// How the engine filters now.
  EngineMode get mode => isDegraded ? EngineMode.degraded : EngineMode.normal;

  // --- Lifecycle ------------------------------------------------------------

  /// Reads the saved anti-bypass list and puts the filters in place. Called
  /// before the DNS server opens, so that no query is answered unfiltered
  /// at startup; [start] does it otherwise.
  void loadFilters() {
    if (_filtersLoaded) return;
    _filtersLoaded = true;
    bypassList
      ?..load()
      ..onChanged = _onBypassListChanged;
    final time = _time;
    final current = _settled();
    final blocked = _localFilter(current, time);
    _lastBlocked = blocked;
    dns.setLocalFilter(blocked);
    _applyBypassFilter(current);
  }

  void _onBypassListChanged() {
    if (_closed) return;
    refresh();
    _emitIfStatusChanged();
  }

  /// Applies the system settings, then starts the loops.
  Future<void> start() async {
    loadFilters();
    _started = true;
    if (isDegraded) {
      _log(
        'MODE DÉGRADÉ : état et copie de secours perdus. Plus aucune '
        'résolution (SERVFAIL), API en lecture seule, désinstallation '
        'possible après le délai de sécurité.',
      );
    } else {
      await _syncStateCopy();
    }
    _log('Moteur démarré (${system.label}, ${_state.blocks.length} bloc(s)).');
    await healthTick();
    if (_closed) return;
    refresh();
    _healthTimer = Timer.periodic(
      _timings.healthInterval,
      (_) => unawaited(_guard('santé', healthTick)),
    );
  }

  /// Stops the loops and closes the connections. The state stays on disk.
  Future<void> stop() async {
    if (_closed) return;
    _closed = true;
    for (final timer in [_healthTimer, _refreshTimer, _countdownTimer]) {
      timer?.cancel();
    }
    bypassList?.close();
    // A write in progress must not outlive the engine; bounded, a stop must
    // never hang.
    await bypassList?.idle.timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    await _queue;
    await dns.close();
    await _events.close();
    if (!_done.isCompleted) _done.complete();
  }

  /// The local server [listener] (DNS, API) does not listen (`null`: it
  /// does). Shown with the system errors of the status.
  void reportListenerError(String listener, String? error) {
    if (error == _listenerErrors[listener]) return;
    if (error == null) {
      _listenerErrors.remove(listener);
    } else {
      _listenerErrors[listener] = error;
    }
    _emitIfStatusChanged();
  }

  // --- Reads ------------------------------------------------------------

  EngineStatus status() {
    final time = _time;
    final now = time.bestEffortNow;
    final current = state;
    final failing = health.failingFor;
    return EngineStatus(
      version: kVerrouVersion,
      buildMode: kBuildModeLabel,
      mode: mode,
      now: now,
      trustedTime: time.trustedNow,
      dnsReachable: health.reachable,
      dnsFailingSince: failing == null ? null : now.subtract(failing),
      systemAdapter: system.label,
      systemError: [
        ?_systemError,
        ..._listenerErrors.values,
        ?store.copyError,
        ?system.warning,
      ].join(' ; ').nullIfEmpty,
      blockCount: current.blocks.length,
      activeBlockCount: current.blocks
          .where((b) => isBlockActive(b, time))
          .length,
      lockedBlockCount: _lockedInForce(current).length,
      degradedSince: degraded?.since,
      uninstalling: _uninstalling,
      // A build-time constant: 0 only when built without a build number.
      // ignore: avoid_redundant_argument_values
      build: kVerrouBuild,
      pendingUpdate: _pendingUpdate(),
      bypassList: bypassList?.status,
      dnsServer: isDegraded ? null : dns.upstreamLabel,
    );
  }

  List<BlockView> blockViews() {
    final time = _time;
    return [for (final block in state.blocks) _view(block, time)];
  }

  BlockView blockView(String id) {
    final block = state.blockById(id);
    if (block == null) {
      throw RuleViolationException.single(
        ErrorCodes.blockNotFound,
        'Aucun bloc « $id ».',
      );
    }
    return _view(block, _time);
  }

  List<BlockTemplate> get templates => blocks.templates;

  BlockView _view(Block block, EvaluationTime time) => BlockView(
    block: block,
    active: isBlockActive(block, time),
    nextTransitionAt: nextBlockTransition(block, time),
    lockInForce: isLockInForce(block, _ruleNow),
    lockPhaseChangeAt: nextLockPhaseChange(block, time.trustedNow),
    upcoming: upcomingTransitions(block, time),
  );

  // --- Block operations -------------------------------------------------

  Future<BlockView> createBlock(CreateBlockRequest request) async {
    final block = await _mutate((s, t) => blocks.create(s, request, t));
    _log('Bloc créé : ${block.id} (${block.domains.length} domaine(s)).');
    return _view(block, _time);
  }

  Future<BlockView> updateBlock(String id, UpdateBlockRequest request) async {
    final block = await _mutate((s, t) => blocks.update(s, id, request, t));
    _log('Bloc modifié : $id.');
    return _view(block, _time);
  }

  Future<void> deleteBlock(String id) async {
    await _mutate((s, t) => (blocks.delete(s, id, t), null));
    challenges.removeFor(ExitPurpose(id));
    _log('Bloc supprimé : $id.');
  }

  /// The export of every block, without the locks. Refused in the degraded
  /// mode: the blocks are unknown, and an empty export could replace a good
  /// one.
  BlockExportBundle exportBlocks() {
    _requireReadableState();
    return BlockExportBundle.fromBlocks(state.blocks);
  }

  /// Adds the blocks of an export; the existing ones never change. With
  /// `dryRun`, only answers what it would do.
  Future<BlockImportResult> importBlocks(BlockImportRequest request) async {
    if (request.dryRun) {
      _requireWritable();
      return blocks.importBlocks(_settled(), request, _ruleTime).$2;
    }
    final result = await _mutate((s, t) => blocks.importBlocks(s, request, t));
    _log(
      'Import de blocs : ${result.addedCount} ajouté(s), '
      '${result.skippedCount} déjà présent(s).',
    );
    return result;
  }

  Future<BlockView> lockBlock(String id, LockRequest request) async {
    _requireWritable();
    ExitPassword? password;
    if (request.password case final clear?) {
      // Refuse an invalid request before the slow hash (a placeholder
      // stands for the password meanwhile).
      blocks.lock(_state, id, request, _time);
      password = await ExitPassword.create(
        clear,
        iterations: passwordIterations,
      );
    }
    final block = await _mutate(
      (s, t) => blocks.lock(s, id, request, t, password: password),
    );
    // An exit challenge started for a previous lock of this block must not
    // count for this one (its policy may be stricter).
    challenges.removeFor(ExitPurpose(id));
    final pending = block.pendingLock;
    if (pending != null) {
      _log(
        'Verrou programmé : $id à partir du ${pending.startsAt} '
        '(${_describeLock(pending.lock)}).',
      );
    } else {
      _log('Bloc verrouillé : $id (${_describeLock(block.lock!)}).');
    }
    return _view(block, _time);
  }

  Future<BlockView> extendLock(String id, ExtendLockRequest request) async {
    final block = await _mutate((s, t) => blocks.extendLock(s, id, request, t));
    final lock = block.lock!;
    if (request.freezeBefore != null) {
      _log('Gel du verrou changé : $id, ${_describeLock(lock)}.');
    } else {
      _log('Verrou prolongé : $id jusqu’au ${lock.until}.');
    }
    return _view(block, _time);
  }

  /// Removes a suspended mode A lock, or cancels a pending lock.
  Future<BlockView> removeLock(String id) async {
    final had = state.blockById(id)?.lock != null;
    final block = await _mutate((s, t) => blocks.removeLock(s, id, t));
    challenges.removeFor(ExitPurpose(id));
    _log(
      had
          ? 'Verrou retiré pendant sa suspension : $id.'
          : 'Verrou programmé annulé : $id.',
    );
    return _view(block, _time);
  }

  // --- « Mon VPN » (decision 024) -----------------------------------------

  VpnView vpnView() {
    final current = state;
    final change = current.vpnChange;
    return VpnView(
      // Degraded: the choice is unknown and none is allowed.
      current: VpnChoice.of(isDegraded ? kNoVpnId : current.vpnId),
      pending: change == null
          ? null
          : PendingVpnView(
              vpn: VpnChoice.of(change.vpnId),
              requestedAt: change.requestedAt,
              readyAt: vpnChangeReadyAt(current),
            ),
      choices: [
        VpnChoice.of(kNoVpnId),
        for (final vpn in kKnownVpns) VpnChoice.of(vpn.id),
      ],
    );
  }

  /// Allows another VPN: at once, or after the delay while a lock is in
  /// force (rules of `core`).
  Future<VpnView> setVpn(SetVpnRequest request) async {
    final after = await _mutate((s, t) {
      final next = blocks.setVpn(s, request.vpnId, t);
      return (next, next);
    });
    final change = after.vpnChange;
    _log(
      change == null
          ? 'VPN autorisé : ${vpnName(after.vpnId)}.'
          : 'Changement de VPN demandé sous verrou : '
                '${vpnName(change.vpnId)} (effet : '
                '${vpnChangeReadyAt(after) ?? 'délai lancé dès l’heure '
                        'fiable'}).',
    );
    return vpnView();
  }

  /// Cancels the waiting change of VPN.
  Future<VpnView> cancelVpnChange() async {
    await _mutate((s, t) => (blocks.cancelVpn(s, t), null));
    _log('Changement de VPN en attente annulé.');
    return vpnView();
  }

  static String _describeLock(Lock lock) => lock.isDuringSlots
      ? 'pendant les créneaux, gel ${formatLockDuration(lock.freezeBefore)}'
            '${lock.until == null ? '' : ', fin ${lock.until}'}'
      : 'jusqu’au ${lock.until}';

  // --- Early exit ----------------------------------------------

  /// Starts the early exit of block [id]: the third party's [password]
  /// first when the policy has one, then a text challenge, or directly the
  /// countdown, or the lock is lifted (password only).
  Future<ExitStarted> startExit(String id, {String? password}) async {
    _requireWritable();
    await _askTimeIfLate();
    final step = blocks.beginExit(state, id, _ruleTime);
    final policy = blocks.lockOf(_state, id, _time).exitPolicy;
    if (policy.password != null) {
      await _checkExitPassword(id, password, policy);
    }
    switch (step) {
      case TextChallengeStep(:final length):
        final challenge = challenges.start(ExitPurpose(id), length);
        _log('Sortie de secours demandée : $id (défi de $length caractères).');
        return ExitChallengeStarted(challenges.imageOf(challenge));
      case CountdownStep():
        final lock = await _mutate(
          (s, t) => blocks.startCountdown(s, id, t, policy: policy),
        );
        final endsAt = (lock.exitState as CountdownRunning).endsAt;
        _log('Compte à rebours de sortie lancé : $id, fin $endsAt.');
        return ExitCountdownStarted(endsAt);
      case LiftStep():
        await _mutate(
          (s, t) => (blocks.liftLock(s, id, t, policy: policy), null),
        );
        _log('Sortie de secours : verrou levé par le mot de passe ($id).');
        return const ExitLockLifted();
    }
  }

  /// Checks the exit password of block [id]: one try at a time, failures
  /// counted in the state (5 free tries, then a doubling wait). The
  /// password is never logged.
  Future<void> _checkExitPassword(
    String id,
    String? password,
    ExitPolicy policy,
  ) async {
    if (password == null || password.isEmpty) {
      throw RuleViolationException.single(
        ErrorCodes.exitPasswordRequired,
        'Ce verrou demande le mot de passe du tiers.',
      );
    }
    final previous = _passwordTail;
    final done = Completer<void>();
    _passwordTail = done.future;
    await previous;
    try {
      final lock = blocks.lockOf(_state, id, _time);
      final refused = validatePasswordAttempt(lock, _ruleNow);
      if (refused.isNotEmpty) throw RuleViolationException(refused);
      final ok = await policy.password!.verify(password);
      final after = await _mutate(
        (s, t) =>
            blocks.recordPasswordTry(s, id, t, success: ok, policy: policy),
      );
      if (!ok) {
        _log(
          'Sortie de secours : mot de passe incorrect ($id, '
          '${after.passwordFailures} échec(s) de suite).',
        );
        throw RuleViolationException.single(
          ErrorCodes.exitPasswordWrong,
          wrongPasswordMessage(after),
        );
      }
      _log('Sortie de secours : mot de passe accepté ($id).');
    } finally {
      done.complete();
    }
  }

  /// Cancels the exit countdown of block [id].
  Future<void> cancelExit(String id) async {
    await _mutate((s, t) => (blocks.cancelCountdown(s, id, t), 0));
    _log('Compte à rebours de sortie annulé : $id.');
  }

  /// Handles one WebSocket challenge event; returns the events for the
  /// connection that sent it.
  Future<List<EngineEvent>> handleChallenge(ChallengeCommand command) async {
    final challenge = challenges.find(command.sessionId);
    if (challenge == null) {
      return [
        ErrorEvent(
          ApiError(
            ErrorCodes.challengeNotFound,
            'Ce défi n’existe plus (expiré ou remplacé) : recommencez.',
          ),
        ),
      ];
    }
    final at = monotonic.elapsed;
    challenge.lastActivity = at;
    final session = challenge.session;
    final outcome = switch (command) {
      ChallengeKey(:final character) => session.key(character, at),
      ChallengeBackspace() => session.backspace(at),
      ChallengePaste() => session.paste(),
      ChallengeSubmit() => session.submit(),
    };
    switch (outcome) {
      case ChallengeContinues():
        return const [];
      case ChallengeWasReset(:final reason):
        return [
          ChallengeResetEvent(
            reason: reason,
            challenge: challenges.imageOf(challenge),
          ),
        ];
      case ChallengePassed():
        challenges.remove(challenge.id);
        try {
          return [await _applyPassed(challenge)];
        } on RuleViolationException catch (e) {
          return [ErrorEvent(ApiError.fromViolations(e.violations))];
        }
    }
  }

  Future<EngineEvent> _applyPassed(ActiveChallenge challenge) async {
    switch (challenge.purpose) {
      case ExitPurpose(:final blockId):
        final lock = await _mutate(
          (s, t) => blocks.completeTextChallenge(s, blockId, t),
        );
        if (lock == null) {
          _log('Défi réussi : verrou levé ($blockId).');
          return ChallengePassedEvent(
            sessionId: challenge.id,
            result: ChallengeResult.lockLifted,
          );
        }
        final endsAt = (lock.exitState as CountdownRunning).endsAt;
        _log('Défi réussi : compte à rebours lancé ($blockId, fin $endsAt).');
        return ChallengePassedEvent(
          sessionId: challenge.id,
          result: ChallengeResult.countdownStarted,
          countdownEndsAt: endsAt,
        );
    }
  }

  // --- Uninstallation -----------------------------------------------------

  /// Accepts or refuses the uninstallation (rules of `core`), then runs it
  /// shortly after, so the API can answer first. Throws
  /// [RuleViolationException] when refused.
  Future<void> uninstall(UninstallRequest request) async {
    if (_uninstalling) {
      throw RuleViolationException.single(
        ErrorCodes.uninstallInProgress,
        'La désinstallation est déjà en cours.',
      );
    }
    if (uninstaller == null) {
      throw RuleViolationException.single(
        ErrorCodes.uninstallUnavailable,
        'Ce moteur n’est pas installé (mode --dry-run) : rien à '
        'désinstaller.',
      );
    }
    if (updates?.isApplying ?? false) {
      throw RuleViolationException.single(
        ErrorCodes.updateInProgress,
        'Une mise à jour est en train de s’installer : réessayez dans une '
        'minute.',
      );
    }
    final violations = validateUninstall(
      blocks: state.blocks,
      force: request.force,
      degraded: isDegraded,
      degradedSince: degraded?.since,
      trustedNow: _ruleNow,
    );
    if (violations.isNotEmpty) throw RuleViolationException(violations);
    _uninstalling = true;
    _emitState();
    final reason = [
      if (request.force) '--force (dev)',
      if (isDegraded) 'mode dégradé',
    ];
    Timer(
      const Duration(milliseconds: 300),
      () => unawaited(
        _performUninstall(reason.isEmpty ? 'demande' : reason.join(', ')),
      ),
    );
  }

  Future<void> _performUninstall(String reason) async {
    _uninstalling = true;
    _log('DÉSINSTALLATION ($reason) : restauration du système et retrait.');
    try {
      // A run already started would put back what is about to be removed.
      await _enforcing?.timeout(
        const Duration(seconds: 30),
        onTimeout: () => _log('Application système toujours en cours.'),
      );
      await bypassList?.pauseWrites();
      await store.pauseCopy();
      await uninstaller!(_log);
    } on Object catch (e, stack) {
      _log('Désinstallation en échec, le moteur continue : $e\n$stack');
      _uninstalling = false;
      bypassList?.resumeWrites();
      store.resumeCopy();
      _emitState();
      return;
    }
    _log('Désinstallation terminée : arrêt du moteur.');
    await stop();
  }

  // --- Locked update (decision 018) ------------------------------------

  UpdateContext get _updateContext => (
    degraded: isDegraded,
    uninstalling: _uninstalling,
    anyLocked: _lockedInForce(state).isNotEmpty,
    trustedNow: _ruleNow,
  );

  UpdateManager _requireUpdates() {
    final manager = updates;
    if (manager == null) {
      throw RuleViolationException.single(
        ErrorCodes.updateUnavailable,
        'Ce moteur n’est pas installé (mode --dry-run) : rien à mettre à '
        'jour.',
      );
    }
    return manager;
  }

  /// Confirms the update this engine was started for, if any (decision 018),
  /// then allows queued updates to be applied. Called once the engine
  /// serves; returns the line to log, or `null`.
  ///
  /// An update is confirmed only when this engine really filters (decision
  /// 024, D9). Until then it is tried again in the background; without a
  /// confirmation in time, the guardian puts the previous version back.
  Future<String?> confirmUpdateStartup() async {
    final manager = updates;
    if (manager == null) {
      await _eraseNextDnsLeftovers();
      return null;
    }
    if (isDegraded || !manager.awaitsConfirmation) {
      return await _finishUpdateStartup(manager);
    }
    final missing = await _missingForConfirmation();
    if (missing.isEmpty && !manager.confirmationExpired) {
      return await _finishUpdateStartup(manager);
    }
    unawaited(_guard('validation de la mise à jour', _confirmWhenReady));
    return missing.isEmpty
        ? null
        : 'Mise à jour pas encore validée : ${missing.join(' ; ')}.';
  }

  Future<void> _confirmWhenReady() async {
    final manager = updates!;
    while (!_closed && !_uninstalling) {
      await Future<void>.delayed(_timings.updateCheckInterval);
      if (_closed || _uninstalling) return;
      final missing = await _missingForConfirmation();
      if (_closed || _uninstalling) return;
      // Checked last: the queries above take time, and the guardian may be
      // putting the previous version back by now.
      if (manager.confirmationExpired) {
        _log(
          'Mise à jour non validée à temps (${missing.join(' ; ')}) : le '
          'gardien remet la version précédente.',
        );
        return;
      }
      if (missing.isNotEmpty) {
        // The usual minute between two downloads would use up the time left.
        if (bypassList?.list == null) bypassList?.tick(urgent: true);
        continue;
      }
      final line = await _finishUpdateStartup(manager);
      if (line != null) _log(line);
      return;
    }
  }

  Future<String?> _finishUpdateStartup(UpdateManager manager) async {
    try {
      final line = await manager.confirmStartup(degraded: isDegraded);
      // As long as the guardian may put the previous version back, that
      // version needs its key.
      if (!manager.inProgress && !manager.rolledBack) {
        await _eraseNextDnsLeftovers();
      }
      return line;
    } finally {
      _updateStartupDone = true;
      // An update queued during the startup, without a lock.
      Timer(
        const Duration(milliseconds: 300),
        () => unawaited(_guard('mise à jour', _updateTick)),
      );
    }
  }

  /// What this engine still misses to replace the previous version (decision
  /// 024, D9), in French. Empty: the update may be confirmed.
  Future<List<String>> _missingForConfirmation() async {
    final list = bypassList?.list;
    final current = state;
    // One domain of each filter, asked to the resolver itself. The message
    // names the filter: the log must not tell what is blocked.
    final samples = {
      'liste fixe': builtInAntiBypassList().domains.first,
      'blocs': ?_localFilter(current, _time)?.firstOrNull,
      if (list != null)
        'liste anti-contournement': ?applyBypassExceptions(
          list.domains,
          vpnById(current.vpnId),
        ).firstOrNull,
    };
    return [
      ..._listenerErrors.values,
      if (list == null) 'liste anti-contournement absente',
      for (final MapEntry(key: filter, value: domain) in samples.entries)
        if (!dns.blocks(domain)) 'un domaine filtré passe ($filter)',
      if (!await dns.probe()) 'aucun serveur DNS ne répond',
    ];
  }

  /// Erases the NextDNS API key and what went with it (decision 024, D10).
  /// Tried again at the next start if it fails.
  Future<void> _eraseNextDnsLeftovers() async {
    // Degraded: nothing is erased, the files are kept for the analysis.
    if (isDegraded) return;
    final erased = <String>[];
    for (final file in nextDnsFiles) {
      try {
        if (!file.existsSync()) continue;
        await file.delete();
        erased.add(file.uri.pathSegments.last);
      } on Object catch (e) {
        _log('Effacement de ${file.path} en échec : $e');
      }
    }
    if (erased.isNotEmpty) {
      _log('Restes de NextDNS effacés : ${erased.join(', ')}.');
    }
    if (_state.nextDnsProfileId == null) return;
    try {
      await _serial(() => _save(_state.copyWith(clearNextDnsProfile: true)));
    } on Object catch (e) {
      _log('Retrait du profil NextDNS de l’état en échec : $e');
    }
  }

  /// Copies, verifies and queues a release (rules of `core`). Applied at
  /// once without a locked block, after the delay otherwise. Throws
  /// [RuleViolationException] when refused.
  Future<PendingUpdateView> requestUpdate(UpdateRequest request) async {
    final context = _updateContext;
    final view = await _requireUpdates().request(request, context);
    _log(
      'Mise à jour ${view.version}+${view.build} vérifiée, en attente '
      '(prête : '
      '${view.readyAt?.toUtc().toIso8601String() ?? 'dès l’heure fiable'}).',
    );
    _emitState();
    if (!context.anyLocked) {
      Timer(
        const Duration(milliseconds: 300),
        () => unawaited(_guard('mise à jour', _updateTick)),
      );
    }
    return view;
  }

  /// Drops the queued update.
  Future<void> cancelUpdate() async {
    await _requireUpdates().cancel();
    _log('Mise à jour en attente annulée.');
    _emitState();
  }

  PendingUpdateView? _pendingUpdate() {
    try {
      return updates?.view(_updateContext);
    } on Object {
      return null;
    }
  }

  /// Applies the queued update once due, then stops the engine so that
  /// the service restarts on the new binary. The kill switch and the
  /// uninstallation come first (checked earlier in [healthTick]).
  Future<void> _updateTick() async {
    final manager = updates;
    if (manager == null || !_updateStartupDone || _closed || _uninstalling) {
      return;
    }
    final context = _updateContext;
    if (!await manager.due(context)) return;
    if (_closed || _uninstalling) return;
    try {
      final version = await manager.apply(context);
      _log('Mise à jour $version installée : redémarrage du moteur.');
    } on Object catch (e) {
      _log('Mise à jour en échec, la version actuelle continue : $e');
      _emitState();
      return;
    }
    _restartRequested = true;
    await stop();
  }

  /// Refuses any change in the degraded mode and during the uninstallation.
  void _requireWritable() {
    _requireReadableState();
    if (_uninstalling) {
      throw RuleViolationException.single(
        ErrorCodes.uninstallInProgress,
        'Désinstallation en cours : plus aucune modification possible.',
      );
    }
  }

  void _requireReadableState() {
    if (isDegraded) {
      throw RuleViolationException.single(
        ErrorCodes.stateUnreadable,
        'État illisible (mode dégradé) : le moteur est en lecture seule. '
        r'Voir le journal logs\degraded.log.',
      );
    }
  }

  // --- Loops --------------------------------------------------------------

  /// Re-evaluates schedules and locks: removes expired locks, updates the
  /// filters and clears the DNS cache when what is blocked changed, then arms
  /// the timer for the next known event.
  void refresh() {
    if (_closed) return;
    final time = _time;
    var changed = false;

    final settled = _settled();
    // Saved asynchronously; until then the next refresh sees the same
    // expired lock and must not report it twice.
    if (!identical(settled, _state) && !_settling) {
      for (final block in _state.blocks) {
        final after = settled.blockById(block.id);
        if (block.isLocked && after?.lock == null) {
          _log('Verrou terminé : ${block.id}.');
        }
        if (block.pendingLock != null && after?.pendingLock == null) {
          _log('Verrou programmé démarré : ${block.id}.');
        }
        if (block.enableAt != null && after?.enableAt == null) {
          _log('Démarrage programmé : bloc ${block.id} activé.');
        }
      }
      if (_state.vpnChange != null && settled.vpnChange == null) {
        _log('Changement de VPN appliqué : ${vpnName(settled.vpnId)}.');
      }
      changed = true;
      _settling = true;
      unawaited(
        _serial(() => _save(_settled()))
            .catchError((Object e) => _log('Enregistrement en échec : $e'))
            .whenComplete(() => _settling = false),
      );
    }

    final blocked = _localFilter(settled, time);
    final previous = _lastBlocked;
    if (blocked != null && !_sameDomains(previous, blocked)) {
      _lastBlocked = blocked;
      dns.setLocalFilter(blocked);
      if (previous != null) {
        dns.clearCache();
        changed = true;
      }
    }

    // A mode A lock changing phase changes nothing to filter, but the
    // clients must learn that the block can (or can no longer) be changed.
    final phases = _lockedInForce(settled).toSet();
    final previousPhases = _lastLockedInForce;
    _lastLockedInForce = phases;
    if (previousPhases != null &&
        (previousPhases.length != phases.length ||
            !previousPhases.containsAll(phases))) {
      changed = true;
    }

    if (_applyBypassFilter(settled)) {
      dns.clearCache();
      changed = true;
    }
    if (_started) {
      _armRefreshTimer(settled, time);
      _updateCountdownTicker(settled);
    }
    if (changed) _emitState();
  }

  /// The network changed (macOS watcher: new network, wake, VPN): new
  /// connections to the DNS servers, and the system settings applied at once.
  ///
  /// The answers kept are dropped: the clock of the cache stops while the
  /// machine sleeps, and another network may answer otherwise. So does the
  /// one of the trusted time: it is asked again, then a slot that began
  /// during the sleep applies at once.
  Future<void> networkChanged() async {
    if (!_closed && !_uninstalling) {
      dns
        ..resetConnections()
        ..clearCache();
    }
    await enforceSystem();
    if (_closed || _uninstalling) return;
    await _askTime();
    refresh();
  }

  Future<void>? _enforcing;
  bool _enforceAgain = false;

  /// Applies the system settings now (health tick, or a network change seen
  /// by the macOS watcher, decision 011 §4). One run at a time: a request
  /// during a run asks for one more run after it.
  Future<void> enforceSystem() async {
    if (_closed || _uninstalling) return;
    final running = _enforcing;
    if (running != null) {
      _enforceAgain = true;
      await running;
      return;
    }
    final run = _enforceLoop();
    _enforcing = run;
    try {
      await run;
    } finally {
      _enforcing = null;
    }
  }

  Future<void> _enforceLoop() async {
    do {
      _enforceAgain = false;
      try {
        system.protectedDomains = _protectedDomains();
        final applied = await system.enforce();
        _systemError = null;
        for (final action in applied) {
          _log('Système (${system.label}) : $action');
        }
      } on Object catch (e) {
        _systemError = 'Application système en échec : $e';
        _log(_systemError!);
      }
    } while (_enforceAgain && !_closed && !_uninstalling);
  }

  /// Domains of the locked active blocks: the system adapter removes the
  /// hosts entries and per-domain resolvers aimed at them (decision 015,
  /// F10, F12).
  Set<String> _protectedDomains() {
    final time = _time;
    return {
      for (final block in _state.blocks)
        if (block.isLocked && isBlockActive(block, time)) ...block.domains,
    };
  }

  /// Health loop: kill switch, system enforcement, probe of the DNS
  /// servers, trusted time persistence.
  Future<void> healthTick() async {
    // During the uninstallation, the system must not be enforced again.
    if (_closed || _uninstalling) return;
    if (killSwitch?.isTriggered ?? false) {
      await _onKillSwitch();
      return;
    }
    await enforceSystem();
    // In the background: a slow download must not delay the kill switch.
    bypassList?.tick();
    if (!clock.hasTrustedTime || isDegraded || clock.mayBeLate) {
      await _askTime();
    }
    await _recordDegradedSince();

    final now = monotonic.elapsed;
    final lastProbe = _lastDnsProbe;
    if (lastProbe == null || now - lastProbe >= _timings.dnsProbeInterval) {
      _lastDnsProbe = now;
      await dns.probe();
    }

    await _persistTrustedTime();
    await _syncStateCopy();
    challenges.expireIdle(_timings.challengeIdleTimeout);
    refresh();
    _emitIfStatusChanged();
    await _updateTick();
  }

  // --- Internals ----------------------------------------------------------

  Future<void> _askTimeIfLate() async {
    if (clock.mayBeLate) await _askTime();
  }

  Future<void> _askTime() async {
    try {
      await trustedTimeProbe?.call();
    } on Object catch (e) {
      _log('Sonde de l’heure fiable en échec : $e');
    }
  }

  /// Applies [change] to the state, saves it, then refreshes and notifies.
  /// Nothing is changed if [change] throws or the save fails.
  Future<T> _mutate<T>(
    (EngineState, T) Function(EngineState state, EvaluationTime time) change,
  ) async {
    _requireWritable();
    await _askTimeIfLate();
    final result = await _serial(() async {
      // From the state the views show: a lock that has ended is not one any
      // more, even where the rules do without the trusted time.
      final (next, result) = change(_settled(), _ruleTime);
      await _save(next);
      return result;
    });
    refresh();
    _emitState();
    return result;
  }

  Future<T> _serial<T>(Future<T> Function() action) {
    final next = _queue.then((_) => action());
    _queue = next.then((_) {}, onError: (Object _) {});
    return next;
  }

  /// Must run inside [_serial].
  Future<void> _save(EngineState next) async {
    await store.save(next);
    _state = next;
  }

  /// Every active block, locked or not (decision 024).
  Set<String>? _localFilter(EngineState current, EvaluationTime time) =>
      // Degraded: the blocks are unknown, and nothing resolves.
      isDegraded ? null : activeDomains(current.blocks, time);

  /// Puts the anti-bypass list in place, without the exceptions and the
  /// chosen VPN. Returns whether the filter changed.
  bool _applyBypassFilter(EngineState current) {
    final list = bypassList?.list;
    // Degraded: the choice is unknown, no VPN is allowed (fail-closed).
    final vpn = isDegraded ? null : vpnById(current.vpnId);
    final key = (list, vpn?.id);
    final previous = _bypassFilterKey;
    if (key == previous) return false;
    _bypassFilterKey = key;
    // Without a list before nor now, there is nothing to filter.
    if (list == null && previous?.$1 == null) return false;
    dns.setBypassFilter(
      list == null ? null : applyBypassExceptions(list.domains, vpn),
    );
    return true;
  }

  void _armRefreshTimer(EngineState current, EvaluationTime time) {
    var delay = _timings.maxRefreshInterval;
    final now = time.bestEffortNow;
    final trusted = time.trustedNow;
    void consider(DateTime? at, DateTime reference) {
      if (at == null) return;
      final d = at.difference(reference);
      if (d < delay) delay = d.isNegative ? Duration.zero : d;
    }

    for (final block in current.blocks) {
      final lock = block.lock;
      consider(
        nextBlockTransition(block, time),
        lock == null ? now : (trusted ?? now),
      );
      if (lock != null && trusted != null) {
        consider(lock.until, trusted);
        consider(nextLockPhaseChange(block, trusted), trusted);
        if (lock.exitState case CountdownRunning(:final endsAt)) {
          consider(endsAt, trusted);
        }
      }
      consider(block.pendingLock?.startsAt, now);
      consider(block.enableAt, now);
    }
    if (trusted != null) consider(vpnChangeReadyAt(current), trusted);
    _refreshTimer?.cancel();
    _refreshTimer = Timer(delay + const Duration(milliseconds: 50), refresh);
  }

  void _updateCountdownTicker(EngineState current) {
    final running = current.blocks.any(
      (b) => b.lock?.exitState is CountdownRunning,
    );
    if (!running) {
      _countdownTimer?.cancel();
      _countdownTimer = null;
      return;
    }
    _countdownTimer ??= Timer.periodic(
      const Duration(seconds: 1),
      (_) => _emitCountdownTicks(),
    );
  }

  void _emitCountdownTicks() {
    final trusted = clock.trustedNow;
    if (trusted == null || _closed) return;
    for (final block in state.blocks) {
      if (block.lock?.exitState case CountdownRunning(:final endsAt)) {
        final remaining = endsAt.difference(trusted);
        _events.add(
          CountdownTick(
            blockId: block.id,
            endsAt: endsAt,
            remainingSeconds: remaining.isNegative ? 0 : remaining.inSeconds,
          ),
        );
      }
    }
  }

  Future<void> _persistTrustedTime() async {
    // Degraded: the state files are never rewritten (kept for the analysis).
    if (isDegraded) return;
    final trusted = clock.lastKnownTrustedTime;
    if (trusted == null || trusted == _state.lastKnownTrustedTime) return;
    final now = monotonic.elapsed;
    final last = _lastTrustedTimePersist;
    if (last != null && now - last < _timings.trustedTimePersistInterval) {
      return;
    }
    _lastTrustedTimePersist = now;
    try {
      await _serial(
        () => _save(
          _state.copyWith(lastKnownTrustedTime: clock.lastKnownTrustedTime),
        ),
      );
    } on Object catch (e) {
      _log('Enregistrement de l’heure fiable en échec : $e');
    }
  }

  /// Writes the spare copy of the state again if it is missing, damaged or
  /// not up to date.
  Future<void> _syncStateCopy() async {
    // Degraded: an empty state must never replace what could be repaired.
    if (isDegraded || _closed || _uninstalling) return;
    await _serial(() => store.syncCopy(_state));
    final error = store.copyError;
    if (error != null && error != _lastCopyError) _log(error);
    _lastCopyError = error;
  }

  Future<void> _onKillSwitch() async {
    if (uninstaller != null) {
      // Installed: same path as `uninstall --force` (decision 009 §6).
      _log(
        'COUPE-CIRCUIT (dev) : fichier ${killSwitch!.file.path} présent. '
        'Désinstallation, verrous ignorés.',
      );
      await _performUninstall('coupe-circuit');
      return;
    }
    _log(
      'COUPE-CIRCUIT (dev) : fichier ${killSwitch!.file.path} présent. '
      'Restauration du système et arrêt, verrous ignorés.',
    );
    try {
      await system.restore();
      _log('Système (${system.label}) : restauré.');
    } on Object catch (e) {
      _log('Restauration en échec : $e');
    }
    await stop();
  }

  /// Records the start of the degraded mode with the first trusted time.
  Future<void> _recordDegradedSince() async {
    final mode = degraded;
    final trusted = _ruleNow;
    if (mode == null || mode.since != null || trusted == null) return;
    try {
      mode.since = await mode.store.record(trusted);
      _log('Mode dégradé depuis ${mode.since} (heure fiable).');
      _emitState();
    } on Object catch (e) {
      _log('Enregistrement du début du mode dégradé en échec : $e');
    }
  }

  void _emitState() {
    if (_closed) return;
    _lastStatusKey = _statusKey();
    _events.add(StateChanged(status()));
  }

  void _emitIfStatusChanged() {
    if (_closed || _statusKey() == _lastStatusKey) return;
    _emitState();
  }

  String _statusKey() => [
    mode.name,
    health.reachable,
    dns.upstreamLabel,
    _systemError,
    _listenerErrors,
    store.copyError,
    _uninstalling,
    degraded?.since,
    clock.hasTrustedTime,
    _pendingUpdate()?.toJson(),
    bypassList?.status.toJson(),
  ].join('|');

  Future<void> _guard(String what, Future<void> Function() action) async {
    try {
      await action();
    } on Object catch (e, stack) {
      _log('Erreur inattendue ($what) : $e\n$stack');
    }
  }

  static bool _sameDomains(Set<String>? a, Set<String> b) =>
      a != null && a.length == b.length && a.containsAll(b);
}

void _noLog(String _) {}

extension on String {
  String? get nullIfEmpty => isEmpty ? null : this;
}
