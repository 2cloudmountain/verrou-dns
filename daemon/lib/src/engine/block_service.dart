import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_core/verroudns_core.dart' as core;

/// Most distinct domains in all blocks.
const int kMaxDistinctDomains = 5000;

/// Most blocks, and most time ranges in one day of a schedule: they are all
/// evaluated at every tick, on the thread that answers the DNS. Checked on
/// the requests only: an existing state must always stay readable.
const int kMaxBlocks = 200;
const int kMaxRangesPerDay = 48;

/// The block operations of the API, as pure functions on [EngineState].
///
/// Each operation first settles the state ([settle]: expired locks removed
/// with the trusted time, due scheduled starts applied with the best-effort
/// time), then applies the lock rules of `core`. Refusals are thrown as
/// [RuleViolationException]; the state is never partially changed.
final class BlockService {
  BlockService({
    required this.limits,
    required Iterable<BlockTemplate> templates,
  }) : templates = List.unmodifiable(templates);

  final LockLimits limits;
  final List<BlockTemplate> templates;

  /// [state] with every expired lock removed and every due scheduled start
  /// applied (decision 020), and a due change of VPN (decision 024). Returns
  /// [state] itself when nothing changes.
  ///
  /// [late]: the trusted time may be late (`TrustedClock.mayBeLate`). Locks
  /// may still end on it, but a change of VPN waits.
  EngineState settle(
    EngineState state,
    EvaluationTime time, {
    bool late = false,
  }) {
    final vpnTime = late ? null : time.trustedNow;
    final blocks = [
      for (final b in state.blocks)
        _settleOne(b, time.trustedNow, time.bestEffortNow),
    ];
    final changed = [
      for (var i = 0; i < blocks.length; i++)
        if (!identical(blocks[i], state.blocks[i])) i,
    ].isNotEmpty;
    final settled = changed ? state.copyWith(blocks: blocks) : state;
    return settleVpnChange(
      settled,
      anyLocked: settled.blocks.any((b) => isLockInForce(b, vpnTime)),
      trustedNow: vpnTime,
    );
  }

  static bool _anyLocked(EngineState state, EvaluationTime time) =>
      state.blocks.any((b) => isLockInForce(b, time.trustedNow));

  /// Chooses the VPN to allow (« Mon VPN »); see [requestVpn].
  EngineState setVpn(EngineState state, String vpnId, EvaluationTime time) {
    final current = settle(state, time);
    return requestVpn(
      current,
      vpnId,
      anyLocked: _anyLocked(current, time),
      trustedNow: time.trustedNow,
    );
  }

  /// Drops the waiting change of VPN.
  EngineState cancelVpn(EngineState state, EvaluationTime time) =>
      cancelVpnChange(settle(state, time));

  static Block _settleOne(Block block, DateTime? trustedNow, DateTime now) {
    final started = applyScheduledStarts(block, now);
    return settleBlock(started, trustedNow);
  }

  BlockTemplate? templateById(String id) {
    for (final template in templates) {
      if (template.id == id) return template;
    }
    return null;
  }

  /// Creates a block (unlocked). Returns the new state and the block.
  (EngineState, Block) create(
    EngineState state,
    CreateBlockRequest request,
    EvaluationTime time,
  ) {
    final current = settle(state, time);
    if (current.blocks.length >= kMaxBlocks) {
      throw RuleViolationException.single(
        ErrorCodes.tooManyBlocks,
        'Trop de blocs : $kMaxBlocks au plus.',
      );
    }
    _checkRanges(request.schedule);
    final templateId = request.templateId;
    final template = templateId == null ? null : templateById(templateId);
    if (templateId != null && template == null) {
      throw RuleViolationException.single(
        ErrorCodes.templateNotFound,
        'Modèle de bloc inconnu : « $templateId ».',
      );
    }
    final name = request.name ?? template?.name ?? '';
    final id = request.id ?? _freeId(current, name);
    if (current.blockById(id) != null) {
      throw RuleViolationException.single(
        ErrorCodes.duplicateBlockId,
        'Un bloc « $id » existe déjà.',
      );
    }
    final block = Block(
      id: id,
      name: name,
      domains: {...?template?.domains, ...request.domains},
      schedule: request.schedule,
      enabled: request.enabled,
      enableAt: request.enableAt,
    );
    if (request.enableAt case final enableAt?) {
      _throwIfAny(validateEnableAt(block, enableAt, now: time.bestEffortNow));
    }
    final next = current.copyWith(blocks: [...current.blocks, block]);
    _checkDomainCount(next);
    return (next, block);
  }

  /// Updates the content of a block; the lock rules decide.
  (EngineState, Block) update(
    EngineState state,
    String id,
    UpdateBlockRequest request,
    EvaluationTime time,
  ) {
    if (request.isEmpty) {
      throw RuleViolationException.single(
        ErrorCodes.emptyUpdate,
        'Aucune modification demandée.',
      );
    }
    _checkRanges(request.schedule);
    final current = settle(state, time);
    final old = _require(current, id);
    final added = request.addDomains.map(Domains.normalize).toSet();
    final removed = request.removeDomains.map(Domains.normalize).toSet();
    final domains = {
      ...(request.domains?.map(Domains.normalize) ?? old.domains),
      ...added,
    }..removeAll(removed);
    var updated = old.copyWith(
      name: request.name,
      domains: domains,
      schedule: request.schedule,
      enabled: request.enabled,
      // Enabling now replaces a scheduled start.
      clearEnableAt: request.clearEnableAt || request.enabled == true,
    );
    if (request.enableAt case final enableAt?) {
      _throwIfAny(validateEnableAt(updated, enableAt, now: time.bestEffortNow));
      updated = updated.copyWith(enableAt: enableAt);
    }
    _throwIfAny(validateBlockUpdate(old, updated, trustedNow: time.trustedNow));
    updated = settleUpdatedLock(updated);
    final next = _replace(current, updated);
    _checkDomainCount(next);
    return (next, updated);
  }

  /// Deletes an unlocked block.
  EngineState delete(EngineState state, String id, EvaluationTime time) {
    final current = settle(state, time);
    final block = _require(current, id);
    _throwIfAny(validateBlockDeletion(block, trustedNow: time.trustedNow));
    return current.copyWith(
      blocks: [
        for (final b in current.blocks)
          if (b.id != id) b,
      ],
    );
  }

  /// Locks a block now, or schedules its lock ([LockRequest.startsAt]). The
  /// end of a mode B lock counts from its start; a mode A lock has none,
  /// except the implicit end of development builds. The system time zone is
  /// frozen in the lock.
  ///
  /// [password] is the hash of [LockRequest.password], computed by the
  /// engine (slow) once this call has accepted the request with a
  /// placeholder (see `ExitPassword.redactedMarker`).
  (EngineState, Block) lock(
    EngineState state,
    String id,
    LockRequest request,
    EvaluationTime time, {
    ExitPassword? password,
  }) {
    final current = settle(state, time);
    final block = _require(current, id);
    final now = time.bestEffortNow;
    final start = request.startsAt ?? now;
    final max = limits.maxLockDuration;
    final DateTime? until;
    if (request.mode == LockMode.until) {
      until = request.until ?? _endAfter(start, request.duration!);
    } else {
      until = max == null ? null : _endAfter(start, max);
    }
    if (request.mode == LockMode.until &&
        request.freezeBefore != Duration.zero) {
      throw RuleViolationException.single(
        ErrorCodes.lockFreezeOnlyDuringSlots,
        'Le gel avant le créneau n’existe que pour un verrou « pendant les '
        'créneaux ».',
      );
    }
    final passwordLength = request.password?.length;
    final lock = Lock(
      until: until,
      mode: request.mode,
      freezeBefore: request.freezeBefore,
      exitPolicy: request.exitPolicy.withPassword(
        password ??
            (passwordLength == null ? null : ExitPassword.redactedMarker()),
      ),
      timeZone: FrozenTimeZone.capture(time.zone, from: now),
    );
    final Block result;
    if (request.startsAt case final startsAt?) {
      final pending = PendingLock(startsAt: startsAt, lock: lock);
      _throwIfAny(
        validatePendingLock(
          block,
          pending,
          now: now,
          limits: limits,
          passwordLength: passwordLength,
        ),
      );
      result = block.withPendingLock(pending);
    } else {
      _throwIfAny(
        validateNewLock(
          block,
          lock,
          now: now,
          limits: limits,
          passwordLength: passwordLength,
        ),
      );
      result = block.withLock(lock);
    }
    return (_replace(current, result), result);
  }

  /// Pushes the end of a mode B lock back, or changes the freeze of a mode
  /// A lock.
  (EngineState, Block) extendLock(
    EngineState state,
    String id,
    ExtendLockRequest request,
    EvaluationTime time,
  ) {
    final current = settle(state, time);
    final block = _require(current, id);
    final old = _requireLock(block);
    if (request.freezeBefore case final freeze?) {
      _throwIfAny(
        validateFreezeChange(
          block,
          freeze,
          trustedNow: time.trustedNow,
          limits: limits,
        ),
      );
      final changed = block.withLock(old.copyWith(freezeBefore: freeze));
      return (_replace(current, changed), changed);
    }
    final oldUntil = old.until;
    if (oldUntil == null) {
      throw RuleViolationException.single(
        ErrorCodes.lockHasNoEnd,
        'Ce verrou « pendant les créneaux » n’a pas de date de fin : il se '
        'retire quand il est suspendu.',
      );
    }
    final updated = old.copyWith(
      until: request.until ?? _endAfter(oldUntil, request.extendBy!),
    );
    _throwIfAny(
      validateLockUpdate(old, updated, now: time.bestEffortNow, limits: limits),
    );
    final extended = block.withLock(updated);
    return (_replace(current, extended), extended);
  }

  /// Removes a suspended mode A lock, or cancels a pending lock (decision
  /// 020). Refused while a lock is in force.
  (EngineState, Block) removeLock(
    EngineState state,
    String id,
    EvaluationTime time,
  ) {
    final current = settle(state, time);
    final block = _require(current, id);
    _throwIfAny(validateLockRemoval(block, trustedNow: time.trustedNow));
    final result = block.lock == null
        ? block.withPendingLock(null)
        : block.withLock(null);
    return (_replace(current, result), result);
  }

  /// The lock of block [id], for the password step of an early exit.
  Lock lockOf(EngineState state, String id, EvaluationTime time) =>
      _requireLock(_require(settle(state, time), id));

  /// Records a password try on the lock of block [id] ([success] or not).
  ///
  /// Here, in [liftLock] and in [startCountdown], [policy] is the one of the
  /// lock whose exit was asked: checking a password is slow, and a lock set
  /// meanwhile must stay.
  (EngineState, Lock) recordPasswordTry(
    EngineState state,
    String id,
    EvaluationTime time, {
    required bool success,
    required ExitPolicy policy,
  }) {
    final current = settle(state, time);
    final block = _require(current, id);
    final old = _requireLock(block, policy);
    final lock = success
        ? recordPasswordSuccess(old)
        : recordPasswordFailure(old, time.trustedNow);
    return (_replace(current, block.withLock(lock)), lock);
  }

  /// Lifts the lock of block [id] after the last exit step (a password-only
  /// policy, see `LiftStep`).
  EngineState liftLock(
    EngineState state,
    String id,
    EvaluationTime time, {
    required ExitPolicy policy,
  }) {
    final current = settle(state, time);
    final block = _require(current, id);
    _requireLock(block, policy);
    return _replace(current, block.withLock(null));
  }

  /// First step of an early exit of block [id] (PLAN §3.4). Refuses right
  /// away what could not be completed (a countdown without trusted time).
  ExitStep beginExit(EngineState state, String id, EvaluationTime time) {
    final trustedNow = time.trustedNow;
    final block = _require(settle(state, time), id);
    final lock = _requireLock(block);
    final step = core.beginExit(lock);
    if (lock.exitPolicy.countdown != null && trustedNow == null) {
      throw RuleViolationException.single(
        ErrorCodes.exitRequiresTrustedTime,
        'Heure fiable indisponible (Internet coupé ?) : le compte à '
        'rebours de sortie ne peut pas démarrer pour l’instant.',
      );
    }
    return step;
  }

  /// After a passed text challenge: the lock is lifted (`null`) or its
  /// countdown starts.
  (EngineState, Lock?) completeTextChallenge(
    EngineState state,
    String id,
    EvaluationTime time,
  ) {
    final current = settle(state, time);
    final block = _require(current, id);
    final lock = core.completeTextChallenge(
      _requireLock(block),
      time.trustedNow,
    );
    return (_replace(current, block.withLock(lock)), lock);
  }

  /// Starts the countdown of an exit policy without text step.
  (EngineState, Lock) startCountdown(
    EngineState state,
    String id,
    EvaluationTime time, {
    required ExitPolicy policy,
  }) {
    final current = settle(state, time);
    final block = _require(current, id);
    final lock = core.startCountdown(
      _requireLock(block, policy),
      time.trustedNow,
    );
    return (_replace(current, block.withLock(lock)), lock);
  }

  /// Cancels a running exit countdown.
  EngineState cancelCountdown(
    EngineState state,
    String id,
    EvaluationTime time,
  ) {
    final current = settle(state, time);
    final block = _require(current, id);
    final lock = core.cancelCountdown(_requireLock(block));
    return _replace(current, block.withLock(lock));
  }

  /// [start] + [duration], refused past the last date `DateTime` can hold
  /// (it would throw a `RangeError`, an internal error for the API).
  static DateTime _endAfter(DateTime start, Duration duration) {
    final end = start.microsecondsSinceEpoch + duration.inMicroseconds;
    if (end.abs() > _maxMicrosecondsSinceEpoch) {
      throw RuleViolationException.single(
        ErrorCodes.lockTooLong,
        'La fin du verrou dépasse la dernière date possible.',
      );
    }
    return start.add(duration);
  }

  static const _maxMicrosecondsSinceEpoch = 8640000000000000000;

  static void _throwIfAny(List<RuleViolation> violations) {
    if (violations.isNotEmpty) throw RuleViolationException(violations);
  }

  static Block _require(EngineState state, String id) {
    final block = state.blockById(id);
    if (block == null) {
      throw RuleViolationException.single(
        ErrorCodes.blockNotFound,
        'Aucun bloc « $id ».',
      );
    }
    return block;
  }

  /// The lock of [block]; with [policy], only the lock that has it (the salt
  /// of a password makes it unique).
  static Lock _requireLock(Block block, [ExitPolicy? policy]) {
    final lock = block.lock;
    if (lock == null) {
      throw RuleViolationException.single(
        ErrorCodes.blockNotLocked,
        'Le bloc « ${block.id} » n’est pas verrouillé.',
      );
    }
    if (policy != null && lock.exitPolicy != policy) {
      throw RuleViolationException.single(
        ErrorCodes.exitLockChanged,
        'Le verrou a changé pendant la sortie de secours : recommencez.',
      );
    }
    return lock;
  }

  static EngineState _replace(EngineState state, Block block) => state.copyWith(
    blocks: [
      for (final b in state.blocks)
        if (b.id == block.id) block else b,
    ],
  );

  static void _checkRanges(Schedule? schedule) {
    if (schedule is! WeeklySchedule) return;
    if (schedule.days.values.any((r) => r.length > kMaxRangesPerDay)) {
      throw RuleViolationException.single(
        ErrorCodes.tooManyTimeRanges,
        'Trop de plages horaires : $kMaxRangesPerDay par jour au plus.',
      );
    }
  }

  static void _checkDomainCount(EngineState state) {
    final count = {for (final b in state.blocks) ...b.domains}.length;
    if (count > kMaxDistinctDomains) {
      throw RuleViolationException.single(
        ErrorCodes.tooManyDomains,
        'Trop de domaines : $count au total, $kMaxDistinctDomains au plus.',
      );
    }
  }

  /// An id derived from [name] (`[a-z0-9-]`), made unique with a suffix.
  static String _freeId(EngineState state, String name) {
    var base = name
        .toLowerCase()
        .replaceAll(RegExp('[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    if (base.isEmpty) base = 'bloc';
    if (base.length > 48) base = base.substring(0, 48);
    var candidate = base;
    for (var i = 2; state.blockById(candidate) != null; i++) {
      candidate = '$base-$i';
    }
    return candidate;
  }
}
