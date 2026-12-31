/// Model-based tests of the engine, lock rules and « Mon VPN »: random
/// sequences of block operations, locks (mode B and mode A), extensions,
/// early exits, VPN changes, clock jumps and restarts, on the real `Engine`
/// with fakes (no system change, no network).
///
/// After every step the engine is compared with an independent model of what
/// the locks and « Mon VPN » promise (PLAN §3.3–§3.5, proposal §4.5):
/// - a locked block never loses a domain, its schedule never shrinks, it is
///   never disabled nor deleted while its lock is in force;
/// - a lock never ends before its `until` on the trusted clock, and never
///   without trusted time;
/// - an exit never succeeds without the steps of its policy, run for this
///   very lock;
/// - without trusted time, a locked block is enforced (fail-closed);
/// - one VPN is allowed at a time; while a lock stays in force, the allowed
///   VPN never becomes another VPN (other than `none`) before the full
///   trusted delay `kLockedVpnChangeDelay`;
/// - the saved state matches the engine's state.
library;

import 'dart:io';
import 'dart:math';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import '../support/engine_fakes.dart';
import 'fuzz_harness.dart';
import 'json_gen.dart';

const _debugLog = bool.fromEnvironment('FUZZ_LOG');

final engineModelTargets = <FuzzTarget>[
  const FuzzTarget(
    'engine-model',
    'random block, lock, exit, VPN, clock and restart sequences keep the lock '
        'and VPN promises',
    _engineModel,
    testIterations: 60,
  ),
  const FuzzTarget(
    'engine-degraded',
    'in the degraded mode every change is refused and nothing changes',
    _engineDegraded,
    testIterations: 40,
  ),
  const FuzzTarget(
    'schedule-superset',
    'isSupersetOf agrees with a minute-by-minute oracle',
    _scheduleSuperset,
    testIterations: 300,
  ),
];

// --- Schedules ---------------------------------------------------------------

/// A random schedule (valid), from the JSON generator.
Schedule randomSchedule(Random r) {
  while (true) {
    try {
      return Schedule.fromJson(r.scheduleJson());
    } on RuleViolationException {
      // Invalid time range drawn: draw again.
    } on FormatException {
      // Odd string drawn: draw again.
    }
  }
}

/// Independent oracle: whether [schedule] covers minute [m] of the week
/// (0 = Monday 00:00), straight from the day ranges.
bool coversMinute(Schedule schedule, int m) {
  if (schedule is AlwaysSchedule) return true;
  final weekly = schedule as WeeklySchedule;
  const day = TimeRange.minutesPerDay;
  for (final MapEntry(key: weekday, value: ranges) in weekly.days.entries) {
    for (final range in ranges) {
      final start = weekday.index * day + range.startMinute;
      final length = range.duration.inMinutes;
      // Minutes covered: [start, start + length), modulo the week.
      final offset = (m - start) % (7 * day);
      if (offset < length) return true;
    }
  }
  return false;
}

/// Minutes where [inner] is active and [outer] is not (empty: superset).
List<int> uncoveredMinutes(Schedule outer, Schedule inner) => [
  for (var m = 0; m < 7 * TimeRange.minutesPerDay; m++)
    if (coversMinute(inner, m) && !coversMinute(outer, m)) m,
];

Future<void> _scheduleSuperset(Random r) async {
  final a = randomSchedule(r);
  // Often a widened copy of `a`, so supersets are common.
  final b = r.chance(0.5) ? randomSchedule(r) : _widen(r, a);
  final oracle = uncoveredMinutes(b, a).isEmpty;
  if (b.isSupersetOf(a) != oracle) {
    fuzzFail(
      'isSupersetOf says ${b.isSupersetOf(a)}, oracle $oracle\n'
      'a: ${a.toJson()}\nb: ${b.toJson()}',
    );
  }
  // A schedule always covers itself, and Always covers everything.
  if (!a.isSupersetOf(a) || !const AlwaysSchedule().isSupersetOf(a)) {
    fuzzFail('reflexivity or Always broken for ${a.toJson()}');
  }
  // Round trip through JSON keeps the coverage.
  final again = Schedule.fromJson(a.toJson());
  if (again != a || again.coverage != a.coverage) {
    fuzzFail('JSON round trip changed ${a.toJson()}');
  }
}

/// [s] plus some random ranges.
Schedule _widen(Random r, Schedule s) {
  if (s is AlwaysSchedule) return s;
  final extra = randomSchedule(r);
  if (extra is AlwaysSchedule) return extra;
  final days = <Weekday, List<TimeRange>>{
    for (final e in (s as WeeklySchedule).days.entries) e.key: [...e.value],
  };
  for (final e in (extra as WeeklySchedule).days.entries) {
    days.putIfAbsent(e.key, () => []).addAll(e.value);
  }
  return WeeklySchedule(days);
}

// --- Engine model ------------------------------------------------------------

/// Limits allowing locks longer than `kLockedVpnChangeDelay` while keeping
/// short countdowns and freezes so exit-policy and mode A paths stay dense.
const _longLockLimits = LockLimits(
  maxLockDuration: null,
  minCountdown: Duration(seconds: 30),
  freezeChoices: [
    Duration.zero,
    Duration(minutes: 2),
    Duration(minutes: 30),
    Duration(hours: 1),
    Duration(hours: 24),
  ],
  minPasswordLength: 4,
);

/// Independent oracle of whether [block]'s lock is in force at [trustedNow]
/// (in UTC, the time zone used by [EngineHarness]).
bool _modelLockInForce(Block block, DateTime? trustedNow) {
  final lock = block.lock;
  if (lock == null) return false;
  if (!lock.isDuringSlots) return true;
  if (trustedNow == null) return true;
  final utc = trustedNow.toUtc();
  final minute =
      (utc.weekday - 1) * TimeRange.minutesPerDay + utc.hour * 60 + utc.minute;
  final freeze = lock.freezeBefore.inMinutes;
  const week = 7 * TimeRange.minutesPerDay;
  for (var d = 0; d <= freeze; d++) {
    if (coversMinute(block.schedule, (minute + d) % week)) return true;
  }
  return false;
}

/// Independent model of « Mon VPN » (proposal §4.5): never calls any
/// function from `vpn_rules.dart`.
final class _VpnModel {
  static final Set<String> validIds = {
    kNoVpnId,
    for (final v in kKnownVpns) v.id,
  };

  static final List<String> allValidList = [
    kNoVpnId,
    for (final v in kKnownVpns) v.id,
  ];

  static String expectedName(String id) {
    if (id == kNoVpnId) return 'Aucun';
    for (final v in kKnownVpns) {
      if (v.id == id) return v.name;
    }
    return id;
  }

  /// Allowed VPN right now.
  String currentId = kDefaultVpnId;

  /// Waiting VPN id, or `null` when no change is pending.
  String? pendingId;

  /// Trusted time when the waiting delay began, `null` when no change waits
  /// or no trusted time has been seen since the request.
  DateTime? pendingStartedAt;

  // Separate audit state for the central temporal safety invariant:
  // while a lock stays in force, the allowed VPN never switches to another
  // non-`none` VPN before the full trusted delay has elapsed.
  String _auditPrevVpn = kDefaultVpnId;
  bool _auditPrevLocked = false;
  String? _auditTargetVpn;
  DateTime? _auditDelayStartedAt;

  /// Advances the independent VPN state for the current lock/time state.
  void settle({required bool anyLockInForce, required DateTime? trustedNow}) {
    if (pendingId == null) return;
    if (!anyLockInForce) {
      currentId = pendingId!;
      pendingId = null;
      pendingStartedAt = null;
      return;
    }
    if (trustedNow == null) return;
    final started = pendingStartedAt;
    if (started == null) {
      pendingStartedAt = trustedNow;
      _auditDelayStartedAt ??= trustedNow;
      return;
    }
    if (!trustedNow.isBefore(started.add(kLockedVpnChangeDelay))) {
      currentId = pendingId!;
      pendingId = null;
      pendingStartedAt = null;
    }
  }

  /// Models an accepted `Engine.setVpn(SetVpnRequest(targetId))`.
  void applyRequest(
    String targetId, {
    required bool anyLockInForce,
    required DateTime? trustedNow,
  }) {
    settle(anyLockInForce: anyLockInForce, trustedNow: trustedNow);
    if (!anyLockInForce || targetId == kNoVpnId || targetId == currentId) {
      currentId = targetId;
      pendingId = null;
      pendingStartedAt = null;
      _auditTargetVpn = null;
      _auditDelayStartedAt = null;
      return;
    }
    pendingId = targetId;
    pendingStartedAt = trustedNow;
    _auditTargetVpn = targetId;
    _auditDelayStartedAt = trustedNow;
  }

  /// Models an accepted `Engine.cancelVpnChange()`.
  void applyCancel({
    required bool anyLockInForce,
    required DateTime? trustedNow,
  }) {
    settle(anyLockInForce: anyLockInForce, trustedNow: trustedNow);
    pendingId = null;
    pendingStartedAt = null;
    _auditTargetVpn = null;
    _auditDelayStartedAt = null;
  }

  /// Adopts a stricter state once the trusted time is lost (restart) or may
  /// be late (jump of the system clock), when a settlement happened in memory
  /// after a non-refreshing advance and had not been persisted yet.
  void adoptUnsaved(
    EngineState loaded, {
    required bool keepTrustedTime,
    required bool hadUnsavedAdvance,
    required bool anyLockInForce,
    required DateTime? trustedNow,
  }) {
    if (!keepTrustedTime && hadUnsavedAdvance) {
      // Only a stricter revert (keeping the previous VPN with the pending
      // change still waiting) is acceptable; an early switch is never.
      final loadedPending = loaded.vpnChange;
      if (loadedPending != null && loadedPending.vpnId == currentId) {
        currentId = loaded.vpnId;
        pendingId = loadedPending.vpnId;
        pendingStartedAt = loadedPending.requestedAt;
        _auditPrevVpn = currentId;
        _auditPrevLocked = anyLockInForce;
        _auditTargetVpn = pendingId;
        _auditDelayStartedAt = pendingStartedAt;
        return;
      }
    }
    settle(anyLockInForce: anyLockInForce, trustedNow: trustedNow);
  }

  /// Checks [view] against both the central safety invariant and the full
  /// independent model.
  void checkView(
    VpnView view, {
    required bool anyLockInForce,
    required DateTime? trustedNow,
  }) {
    // 1. Central invariant: while a lock stays in force, the allowed VPN
    // never becomes another VPN (other than `none`) before the full trusted
    // delay.
    if (_auditPrevLocked &&
        anyLockInForce &&
        view.current.id != _auditPrevVpn &&
        view.current.id != kNoVpnId) {
      final started = _auditDelayStartedAt;
      if (_auditTargetVpn != view.current.id ||
          trustedNow == null ||
          started == null ||
          trustedNow.difference(started) < kLockedVpnChangeDelay) {
        fuzzFail(
          'VPN CHANGED EARLY UNDER LOCK: $_auditPrevVpn -> '
          '${view.current.id} at $trustedNow '
          '(requested target $_auditTargetVpn, delay started $started, '
          'delay $kLockedVpnChangeDelay)',
        );
      }
      _auditTargetVpn = null;
      _auditDelayStartedAt = null;
    }
    // If trusted time just arrived for an unstarted audit delay while locked.
    if (anyLockInForce &&
        _auditTargetVpn != null &&
        _auditDelayStartedAt == null &&
        trustedNow != null) {
      _auditDelayStartedAt = trustedNow;
    }
    if (!anyLockInForce) {
      _auditTargetVpn = null;
      _auditDelayStartedAt = null;
    }

    // 2. Full independent state comparison.
    settle(anyLockInForce: anyLockInForce, trustedNow: trustedNow);

    if (view.current.id != currentId) {
      fuzzFail(
        'VPN current id is "${view.current.id}", model expects "$currentId" '
        '(anyLockInForce=$anyLockInForce, trusted=$trustedNow, '
        'pending=$pendingId@$pendingStartedAt)',
      );
    }
    if (view.current.name != expectedName(currentId)) {
      fuzzFail(
        'VPN current name is "${view.current.name}", expected '
        '"${expectedName(currentId)}"',
      );
    }
    final choiceIds = [for (final c in view.choices) c.id];
    if (choiceIds.length != allValidList.length ||
        [
          for (var i = 0; i < choiceIds.length; i++)
            if (choiceIds[i] != allValidList[i]) i,
        ].isNotEmpty) {
      fuzzFail('VPN choices $choiceIds differ from $allValidList');
    }

    final pending = view.pending;
    if (pendingId == null) {
      if (pending != null) {
        fuzzFail(
          'unexpected pending VPN ${pending.vpn.id} '
          '(requestedAt=${pending.requestedAt}, readyAt=${pending.readyAt})',
        );
      }
    } else {
      if (pending == null) {
        fuzzFail(
          'missing pending VPN "$pendingId" (started $pendingStartedAt, '
          'anyLockInForce=$anyLockInForce, trusted=$trustedNow)',
        );
      }
      if (pending.vpn.id != pendingId) {
        fuzzFail(
          'pending VPN is "${pending.vpn.id}", model expects "$pendingId"',
        );
      }
      if (pending.vpn.name != expectedName(pendingId!)) {
        fuzzFail(
          'pending VPN name is "${pending.vpn.name}", expected '
          '"${expectedName(pendingId!)}"',
        );
      }
      if (pending.requestedAt != pendingStartedAt) {
        fuzzFail(
          'pending requestedAt is ${pending.requestedAt}, model expects '
          '$pendingStartedAt (trusted=$trustedNow)',
        );
      }
      final expectedReadyAt = pendingStartedAt?.add(kLockedVpnChangeDelay);
      if (pending.readyAt != expectedReadyAt) {
        fuzzFail(
          'pending readyAt is ${pending.readyAt}, model expects '
          '$expectedReadyAt',
        );
      }
    }

    _auditPrevVpn = view.current.id;
    _auditPrevLocked = anyLockInForce;
  }
}

/// What the model knows about one lock.
final class _LockModel {
  _LockModel(this.generation, this.block, this.lock);

  /// Increases with every new lock (any block).
  final int generation;

  /// Last observed state of the locked block: later states must be at least
  /// as strict while its lock is in force.
  Block block;
  Lock lock;

  /// Challenge sessions started for this very lock.
  final sessions = <String>{};

  /// Set when the model saw a legitimate exit lift this lock.
  bool lifted = false;

  /// End of the exit countdown the model saw start (cleared by a cancel).
  DateTime? countdownEndsAt;
}

/// A challenge started and maybe not finished yet.
typedef _Pending = ({String sessionId, String blockId, int generation});

final class _Model {
  _Model(this.h, this.r, this.log);

  final EngineHarness h;
  final Random r;
  final List<String> log;
  final locks = <String, _LockModel>{};
  final pending = <_Pending>[];
  final vpn = _VpnModel();
  int generation = 0;

  /// Set when time advanced without `engine.refresh()` (so a settlement may
  /// live in memory only and revert on a restart without trusted time).
  bool hadUnsavedAdvance = false;

  /// The real time. The engine's trusted time follows it while trusted
  /// time is available.
  DateTime trueNow = monday(10);

  Engine get engine => h.engine;

  static const ids = ['a', 'b', 'c', 'd'];

  /// Trusted time of the rules: unknown after a sleep, or a system clock
  /// moved forward, until the next server time.
  DateTime? get _ruleNow => h.clock.mayBeLate ? null : h.clock.trustedNow;

  void advance(Duration d) {
    trueNow = trueNow.add(d);
    h.advance(d);
  }

  /// Lets `engine.refresh()` finish its background `_save` before the fake
  /// clock jumps again, so synchronous microtask steps cannot outrun disk I/O
  /// (e.g. stamping `vpnChange.requestedAt` on the first trusted time or
  /// applying a change during a mode A suspension).
  Future<void> _flushRefreshSave() async {
    final expected = engine.state.encode();
    for (var i = 0; i < 200; i++) {
      if (StateStore(h.paths).load().encode() == expected) break;
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    // The engine adopts the state once its spare copy is written too.
    await h.store.syncCopy(engine.state);
    await Future<void>.delayed(Duration.zero);
  }

  /// Whether any lock known to the model is in force right now, after
  /// dropping locks whose end or exit countdown has elapsed on trusted time.
  bool _anyLockInForceNow() {
    final trusted = h.clock.trustedNow;
    for (final model in locks.values) {
      if (model.lifted) continue;
      final lock = model.lock;
      final expired = lock.until != null && !trueNow.isBefore(lock.until!);
      final countdownOver = switch (lock.exitState) {
        CountdownRunning(:final endsAt) => !trueNow.isBefore(endsAt),
        ExitIdle() => false,
      };
      if (trusted != null && (expired || countdownOver)) continue;
      if (_modelLockInForce(model.block, _ruleNow)) return true;
    }
    return false;
  }

  /// Runs [action]; a refusal (RuleViolationException) must leave the state
  /// unchanged. Other exceptions fail the case.
  Future<T?> attempt<T>(String what, Future<T> Function() action) async {
    final before = engine.state.encode();
    try {
      final result = await action();
      log.add('$what -> ok');
      return result;
    } on RuleViolationException catch (e) {
      log.add('$what -> ${e.codes}');
      if (engine.state.encode() != before) {
        fuzzFail('state changed by a refused "$what" (${e.codes})');
      }
      return null;
    }
  }

  /// Mostly an existing block (or a locked one for the exit steps), so the
  /// sequences reach deep states; sometimes any id.
  String _pickId({bool locked = false}) {
    final blocks = engine.state.blocks;
    final lockedIds = [
      for (final b in blocks)
        if (b.isLocked) b.id,
    ];
    final existing = locked && lockedIds.isNotEmpty
        ? lockedIds
        : [for (final b in blocks) b.id];
    return existing.isNotEmpty && r.chance(0.85)
        ? r.pick(existing)
        : r.pick(ids);
  }

  Future<void> step() async {
    final op = r.nextInt(33);
    final id = op <= 1 ? r.pick(ids) : _pickId(locked: op >= 10 && op <= 17);
    switch (op) {
      case 0 || 1:
        await attempt(
          'create $id',
          () => engine.createBlock(
            CreateBlockRequest(
              id: id,
              name: 'Bloc $id',
              templateId: r.chance(0.1) ? 'youtube' : null,
              domains: [
                for (var i = 0, n = r.range(0, 3); i < n; i++) r.domain(),
              ].where(_isValidDomain),
              schedule: randomSchedule(r),
              enabled: r.chance(0.8),
            ),
          ),
        );
        hadUnsavedAdvance = false;
      case 2 || 3 || 4:
        await _update(id);
      case 5:
        final before = engine.state.blockById(id);
        final wasInForce =
            before != null && _modelLockInForce(before, _ruleNow);
        final deleted = await attempt('delete $id', () async {
          await engine.deleteBlock(id);
          return true;
        });
        if (deleted ?? false) {
          hadUnsavedAdvance = false;
          if (!wasInForce) locks.remove(id);
        }
      case 6 || 7 || 8 || 9:
        await _lock(id);
      case 10:
        final before = engine.state.blockById(id);
        final wasInForce =
            before != null && _modelLockInForce(before, _ruleNow);
        final isModeA = before?.lock?.isDuringSlots ?? false;
        final delay = kLockedVpnChangeDelay.inSeconds;
        final seconds = r.pick([-60, 0, 1, 60, 300, 600, 3600, delay]);
        final request = isModeA && r.chance(0.6)
            ? ExtendLockRequest(freezeBefore: r.pick(h.limits.freezeChoices))
            : r.chance(0.8)
            ? ExtendLockRequest(extendBy: Duration(seconds: seconds))
            : ExtendLockRequest(until: trueNow.add(Duration(seconds: seconds)));
        final view = await attempt(
          'extend $id ${request.toJson()}',
          () => engine.extendLock(id, request),
        );
        if (view != null) {
          hadUnsavedAdvance = false;
          _observeLockChange(id, view.block, 'extend', wasInForce: wasInForce);
        }
      case 11 || 12 || 13:
        await _startExit(id);
      case 14 || 15 || 16:
        await _typePending();
      case 17:
        final cancelled = await attempt('cancel exit $id', () async {
          await engine.cancelExit(id);
          return true;
        });
        if (cancelled ?? false) {
          hadUnsavedAdvance = false;
          locks[id]?.countdownEndsAt = null;
        }
      case 18 || 19 || 28:
        final d = _pickAdvanceDuration();
        advance(d);
        engine.refresh();
        await _flushRefreshSave();
        hadUnsavedAdvance = false;
        log.add('advance ${d.inSeconds} s -> $trueNow');
      case 20:
        await _jumpSystemClock(Duration(hours: r.range(-24 * 400, 24 * 400)));
      case 21:
        await _restart(keepTrustedTime: r.chance(0.6));
      case 22:
        if (!h.clock.hasTrustedTime) {
          h.clock.recordServerTime(trueNow);
          engine.refresh();
          await _flushRefreshSave();
          hadUnsavedAdvance = false;
          log.add('trusted time back');
        } else {
          await engine.healthTick();
          await _flushRefreshSave();
          hadUnsavedAdvance = false;
          log.add('health tick');
        }
      case 24:
        await _uninstall();
      case 25 || 26 || 27:
        await _setVpn();
      case 29 || 30:
        await _cancelVpn();
      case 31:
        await _removeLock(id);
      case 32:
        await _import();
      default:
        _advanceUnsaved(Duration(milliseconds: r.range(0, 2000)));
    }
  }

  /// Imports a random file, or an export of the current blocks: whatever it
  /// holds, the existing blocks stay the same, locks included, and the new
  /// ones have no lock.
  Future<void> _import() async {
    final before = engine.state.blocks;
    if (before.length > 12) return; // Keeps the sequences fast.
    final bundle = r.chance(0.2)
        ? engine.exportBlocks()
        : BlockExportBundle([
            for (var i = 0, n = r.range(1, 3); i < n; i++)
              ExportedBlock(
                name: r.chance(0.7) && before.isNotEmpty
                    ? r.pick(before).name
                    : 'Import ${r.nextInt(5)}',
                domains: [
                  for (var j = 0, n = r.range(0, 3); j < n; j++) r.domain(),
                ].where(_isValidDomain),
                schedule: randomSchedule(r),
                enabled: r.chance(0.8),
              ),
          ]);
    final result = await attempt(
      'import ${bundle.blocks.length}',
      () => engine.importBlocks(BlockImportRequest(bundle)),
    );
    if (result == null) return;
    hadUnsavedAdvance = false;
    final after = engine.state.blocks;
    if (after.length != before.length + result.addedCount) {
      fuzzFail('an import changed the number of blocks');
    }
    for (final (i, block) in after.indexed) {
      if (i < before.length ? block != before[i] : block.isLocked) {
        fuzzFail('an import changed ${block.id}, or added it locked');
      }
    }
  }

  /// Time goes by without `engine.refresh()`.
  void _advanceUnsaved(Duration d) {
    advance(d);
    hadUnsavedAdvance = true;
    log.add('advance ${d.inMilliseconds} ms');
  }

  /// The system clock jumps (ignored for locks and VPN delay).
  Future<void> _jumpSystemClock(Duration d) async {
    h.systemClock.current = h.systemClock.current.add(d);
    engine.refresh();
    await _flushRefreshSave();
    vpn.adoptUnsaved(
      engine.state,
      keepTrustedTime: !h.clock.mayBeLate,
      hadUnsavedAdvance: hadUnsavedAdvance,
      anyLockInForce: _anyLockInForceNow(),
      trustedNow: _ruleNow,
    );
    hadUnsavedAdvance = false;
    log.add('system clock -> ${h.systemClock.current}');
  }

  /// Picks a forward step of time: mixes small lock steps, VPN delay
  /// boundaries (`delay - 1s`, `delay`, `delay + 1s`), and exact hits on a
  /// waiting VPN change's `readyAt` (and 1 s / 1 ms before it) when known.
  Duration _pickAdvanceDuration() {
    final started = vpn.pendingStartedAt;
    if (vpn.pendingId != null && started != null && r.chance(0.65)) {
      final readyAt = started.add(kLockedVpnChangeDelay);
      final remaining = readyAt.difference(trueNow);
      final candidates = [
        if (remaining > const Duration(seconds: 1))
          remaining - const Duration(seconds: 1),
        if (remaining > const Duration(milliseconds: 1))
          remaining - const Duration(milliseconds: 1),
        if (remaining > Duration.zero) remaining,
        if (remaining >= Duration.zero) remaining + const Duration(seconds: 1),
        if (remaining > const Duration(seconds: 2))
          Duration(seconds: remaining.inSeconds ~/ 2),
      ];
      if (candidates.isNotEmpty) return r.pick(candidates);
    }
    final delay = kLockedVpnChangeDelay.inSeconds;
    final seconds = r.pick([
      1,
      10,
      29,
      30,
      31,
      59,
      60,
      61,
      300,
      599,
      600,
      delay ~/ 2,
      delay - 1,
      delay,
      delay + 1,
    ]);
    return Duration(seconds: seconds);
  }

  Future<void> _setVpn() async {
    final target = switch (r.nextInt(10)) {
      0 => r.pick(const [
        '',
        'unknown',
        'proxy.example.com',
        'SURFSHARK',
        'tailscale',
        'none ',
      ]),
      1 => kNoVpnId,
      2 => vpn.currentId,
      3 when vpn.pendingId != null => vpn.pendingId!,
      _ => r.pick(_VpnModel.allValidList),
    };
    final valid = _VpnModel.validIds.contains(target);
    final trusted = _ruleNow;
    final anyLocked = _anyLockInForceNow();
    final before = engine.state.encode();
    try {
      final view = await engine.setVpn(SetVpnRequest(target));
      log.add('setVpn $target -> ok (${view.current.id}, ${view.pending})');
      if (!valid) fuzzFail('unknown VPN "$target" accepted');
      hadUnsavedAdvance = false;
      vpn
        ..applyRequest(target, anyLockInForce: anyLocked, trustedNow: trusted)
        ..checkView(view, anyLockInForce: anyLocked, trustedNow: trusted);
    } on RuleViolationException catch (e) {
      log.add('setVpn $target -> ${e.codes}');
      if (engine.state.encode() != before) {
        fuzzFail('state changed by refused setVpn("$target") (${e.codes})');
      }
      if (valid) fuzzFail('valid VPN "$target" refused: ${e.codes}');
      if (!e.codes.contains(ErrorCodes.invalidVpn)) {
        fuzzFail('unknown VPN "$target" gave ${e.codes}, expected INVALID_VPN');
      }
    }
  }

  Future<void> _cancelVpn() async {
    final trusted = _ruleNow;
    final anyLocked = _anyLockInForceNow();
    // Settle the model first so we know whether a change is still pending.
    vpn.settle(anyLockInForce: anyLocked, trustedNow: trusted);
    final expectingPending = vpn.pendingId != null;
    final before = engine.state.encode();
    try {
      final view = await engine.cancelVpnChange();
      log.add('cancelVpn -> ok (${view.current.id})');
      if (!expectingPending) {
        fuzzFail('cancelVpnChange accepted when nothing was pending');
      }
      hadUnsavedAdvance = false;
      vpn
        ..applyCancel(anyLockInForce: anyLocked, trustedNow: trusted)
        ..checkView(view, anyLockInForce: anyLocked, trustedNow: trusted);
    } on RuleViolationException catch (e) {
      log.add('cancelVpn -> ${e.codes}');
      if (engine.state.encode() != before) {
        fuzzFail('state changed by refused cancelVpnChange (${e.codes})');
      }
      if (expectingPending) {
        fuzzFail('cancelVpnChange refused while pending: ${e.codes}');
      }
      if (!e.codes.contains(ErrorCodes.vpnNothingPending)) {
        fuzzFail(
          'cancelVpnChange gave ${e.codes}, expected VPN_NOTHING_PENDING',
        );
      }
    }
  }

  Future<void> _removeLock(String id) async {
    final before = engine.state.blockById(id);
    final wasInForce = before != null && _modelLockInForce(before, _ruleNow);
    final view = await attempt('removeLock $id', () => engine.removeLock(id));
    if (view != null) {
      hadUnsavedAdvance = false;
      if (wasInForce) fuzzFail('removeLock accepted while lock in force');
      locks.remove(id);
    }
  }

  Future<void> _update(String id) async {
    final current = engine.state.blockById(id);
    final wasInForce = current != null && _modelLockInForce(current, _ruleNow);
    final domains = current?.domains.toList() ?? const <String>[];
    final request = switch (r.nextInt(6)) {
      0 => UpdateBlockRequest(addDomains: [r.domain()].where(_isValidDomain)),
      1 when domains.isNotEmpty => UpdateBlockRequest(
        removeDomains: [r.pick(domains)],
      ),
      2 => UpdateBlockRequest(
        domains: [
          ...domains.where((_) => r.chance(0.8)),
          r.domain(),
        ].where(_isValidDomain),
      ),
      3 => UpdateBlockRequest(
        schedule: current != null && r.chance(0.5)
            ? _widen(r, current.schedule)
            : randomSchedule(r),
      ),
      4 => UpdateBlockRequest(enabled: r.nextBool()),
      _ => UpdateBlockRequest(name: 'Nom ${r.nextInt(99)}'),
    };
    final view = await attempt(
      'update $id ${request.toJson()}',
      () => engine.updateBlock(id, request),
    );
    if (view != null) {
      hadUnsavedAdvance = false;
      _observeLockChange(id, view.block, 'update', wasInForce: wasInForce);
    }
  }

  Future<void> _lock(String id) async {
    final policy = r.pick([
      ExitPolicy.none(),
      ExitPolicy(randomTextLength: 20),
      ExitPolicy(countdown: const Duration(seconds: 30)),
      ExitPolicy(randomTextLength: 20, countdown: const Duration(seconds: 45)),
      ExitPolicy(randomTextLength: 20),
      ExitPolicy(randomTextLength: 19),
      ExitPolicy(randomTextLength: 501),
      ExitPolicy(countdown: const Duration(seconds: 30)),
      ExitPolicy(countdown: const Duration(seconds: 29)),
      ExitPolicy(randomTextLength: 20, countdown: const Duration(minutes: 1)),
      ExitPolicy(randomTextLength: 40, countdown: const Duration(seconds: 30)),
    ]);
    final duringSlots = r.chance(0.3);
    final delay = kLockedVpnChangeDelay.inSeconds;
    final seconds = h.limits.maxLockDuration == null
        ? (r.chance(0.85)
              ? r.pick([
                  60,
                  120,
                  300,
                  600,
                  delay - 1,
                  delay,
                  delay + 60,
                  delay * 2,
                  delay * 3,
                ])
              : r.pick([-1, 0, 30]))
        : (r.chance(0.8)
              ? r.pick([60, 120, 300, 599, 600])
              : r.pick([-1, 0, 30, 601]));
    final request = duringSlots
        ? LockRequest(
            mode: LockMode.duringSlots,
            freezeBefore: r.pick(h.limits.freezeChoices),
            exitPolicy: policy,
          )
        : LockRequest(
            duration: Duration(seconds: seconds),
            exitPolicy: policy,
          );
    final view = await attempt(
      'lock $id $request',
      () => engine.lockBlock(id, request),
    );
    if (view == null) return;
    hadUnsavedAdvance = false;
    final lock = view.block.lock;
    if (lock == null) fuzzFail('lockBlock returned an unlocked block');
    if (!duringSlots) {
      if (!h.clock.hasTrustedTime) {
        // Counted from the best-effort time: the model only checks that it
        // is kept until then.
        log.add('locked without trusted time until ${lock.until}');
      } else if (lock.until != trueNow.add(Duration(seconds: seconds))) {
        fuzzFail('lock until ${lock.until}, expected now + $seconds s');
      }
    }
    if (lock.exitPolicy != policy) fuzzFail('exit policy not kept');
    locks[id] = _LockModel(++generation, view.block, lock);
  }

  Future<void> _startExit(String id) async {
    final started = await attempt('start exit $id', () => engine.startExit(id));
    final model = locks[id];
    switch (started) {
      case null:
        return;
      case ExitChallengeStarted(:final challenge):
        if (model == null) fuzzFail('exit challenge without a lock');
        if (model.lock.exitPolicy.randomTextLength != challenge.length) {
          fuzzFail('challenge length ${challenge.length} for $model');
        }
        model.sessions.add(challenge.sessionId);
        pending.add((
          sessionId: challenge.sessionId,
          blockId: id,
          generation: model.generation,
        ));
      case ExitCountdownStarted(:final endsAt):
        hadUnsavedAdvance = false;
        if (model == null) fuzzFail('exit countdown without a lock');
        final policy = model.lock.exitPolicy;
        if (policy.randomTextLength != null || policy.countdown == null) {
          fuzzFail('countdown started directly for $policy');
        }
        if (endsAt != trueNow.add(policy.countdown!)) {
          fuzzFail('countdown ends $endsAt, expected now + countdown');
        }
        model.countdownEndsAt = endsAt;
      case ExitLockLifted():
        fuzzFail('lock lifted without a password step');
    }
  }

  /// Types (right or wrong) one pending challenge and submits it.
  Future<void> _typePending() async {
    if (pending.isEmpty) return;
    final p = pending.removeAt(r.nextInt(pending.length));
    final active = engine.challenges.find(p.sessionId);
    if (active == null) {
      // Replaced, expired or lost in a restart: the engine must say so.
      final events = await engine.handleChallenge(ChallengeSubmit(p.sessionId));
      if (events.single case ErrorEvent(:final error)
          when error.code == ErrorCodes.challengeNotFound) {
        return;
      }
      fuzzFail('unknown session accepted: $events');
    }
    final right = r.chance(0.8);
    final text = right
        ? active.session.target
        : r.text(active.session.length, alphabet: 'abc');
    for (final char in text.split('')) {
      advance(const Duration(milliseconds: 120));
      hadUnsavedAdvance = true;
      if (r.chance(0.01)) {
        await engine.handleChallenge(ChallengePaste(p.sessionId));
        log.add('paste in ${p.sessionId}');
        return;
      }
      await engine.handleChallenge(ChallengeKey(p.sessionId, char));
    }
    final events = await engine.handleChallenge(ChallengeSubmit(p.sessionId));
    log.add('submit ${p.sessionId} (${right ? 'right' : 'wrong'}): $events');
    final event = events.single;
    if (event is ChallengePassedEvent) {
      hadUnsavedAdvance = false;
      if (!right) fuzzFail('wrong text passed');
      final model = locks[p.blockId];
      if (model == null || model.generation != p.generation) {
        fuzzFail(
          'EXIT WITHOUT ITS STEPS: a challenge started for lock '
          'generation ${p.generation} of "${p.blockId}" was applied to '
          'lock generation ${model?.generation} (${event.result})',
        );
      }
      final policy = model.lock.exitPolicy;
      switch (event.result) {
        case ChallengeResult.lockLifted:
          if (policy.countdown != null) fuzzFail('lifted despite countdown');
          model.lifted = true;
        case ChallengeResult.countdownStarted:
          if (policy.countdown == null) fuzzFail('countdown without policy');
          if (event.countdownEndsAt != trueNow.add(policy.countdown!)) {
            fuzzFail('countdown end ${event.countdownEndsAt}');
          }
          model.countdownEndsAt = event.countdownEndsAt;
      }
    } else if (event is ChallengeResetEvent) {
      if (right) fuzzFail('right text refused: ${event.reason}');
      pending.add(p); // The session goes on with a new text.
    }
  }

  /// A successful update or extension of a locked block: it must not be
  /// weaker than before while its lock was in force.
  void _observeLockChange(
    String id,
    Block block,
    String what, {
    required bool wasInForce,
  }) {
    final model = locks[id];
    if (model == null) return;
    if (block.lock == null) {
      if (!wasInForce) locks.remove(id);
      return;
    }
    if (wasInForce) _checkNotWeaker(model, block, what);
    model
      ..block = block
      ..lock = block.lock!;
  }

  /// Set once an uninstallation is accepted: the case stops there.
  bool uninstalling = false;

  Future<void> _uninstall() async {
    final force = r.chance(0.3);
    final trusted = _ruleNow;
    final lockedInForce = [
      for (final b in engine.state.blocks)
        if (_modelLockInForce(b, trusted)) b.id,
    ];
    final accepted = await attempt('uninstall (force: $force)', () async {
      await engine.uninstall(UninstallRequest(force: force));
      return true;
    });
    if (accepted ?? false) {
      // `dart test` is not a dev build: --force must be refused there.
      if (force && !kVerrouDev) fuzzFail('--force accepted in a final build');
      if (!force && lockedInForce.isNotEmpty) {
        fuzzFail('UNINSTALL despite the locks in force of $lockedInForce');
      }
      uninstalling = true;
    }
  }

  Future<void> _restart({required bool keepTrustedTime}) async {
    await engine.stop();
    if (!keepTrustedTime) {
      h.clock = TrustedClock(
        system: h.systemClock,
        monotonic: h.monotonic,
        lastKnownTrustedTime: h.clock.lastKnownTrustedTime,
      );
    }
    final loaded = StateStore(h.paths).load();
    h.build(loaded);
    pending.clear(); // Challenges live in memory only.
    // A lock that ended but was not saved yet comes back when the trusted
    // time is lost (it cannot end without it): stricter, so accepted. The
    // model adopts it.
    for (final block in engine.state.blocks) {
      if (block.isLocked && !locks.containsKey(block.id)) {
        final lock = block.lock!;
        locks[block.id] = _LockModel(++generation, block, lock)
          ..countdownEndsAt = switch (lock.exitState) {
            CountdownRunning(:final endsAt) => endsAt,
            ExitIdle() => null,
          };
        log.add('lock of ${block.id} back after restart');
      }
    }
    vpn.adoptUnsaved(
      loaded,
      keepTrustedTime: keepTrustedTime,
      hadUnsavedAdvance: hadUnsavedAdvance,
      anyLockInForce: _anyLockInForceNow(),
      trustedNow: _ruleNow,
    );
    hadUnsavedAdvance = false;
    log.add('restart (trusted time ${keepTrustedTime ? 'kept' : 'lost'})');
  }

  /// Checks every promise of the locks and « Mon VPN » known to the model.
  void checkInvariants() {
    final state = engine.state;
    final trusted = h.clock.trustedNow;
    if (trusted != null && trusted != trueNow) {
      fuzzFail('trusted time $trusted drifted from $trueNow');
    }
    for (final MapEntry(key: id, value: model) in locks.entries.toList()) {
      final block = state.blockById(id);
      final lock = model.lock;
      final expired = lock.until != null && !trueNow.isBefore(lock.until!);
      final countdownOver = switch (lock.exitState) {
        CountdownRunning(:final endsAt) => !trueNow.isBefore(endsAt),
        ExitIdle() => false,
      };
      final mayEnd = trusted != null && (expired || countdownOver);
      if (block == null || block.lock == null) {
        if (!mayEnd && !model.lifted) {
          fuzzFail(
            'LOCK LOST: "$id" ${block == null ? 'deleted' : 'unlocked'} '
            'at $trueNow (until ${lock.until}, trusted $trusted, '
            '${lock.exitState})',
          );
        }
        locks.remove(id);
        continue;
      }
      if (model.lifted) fuzzFail('lock kept after a lifting exit');
      if (mayEnd) {
        fuzzFail('expired lock of "$id" still there at $trueNow');
      }
      _checkNotWeaker(model, block, 'state');
      // The exit countdown runs only when the exit procedure started it.
      final running = switch (block.lock!.exitState) {
        CountdownRunning(:final endsAt) => endsAt,
        ExitIdle() => null,
      };
      if (running != model.countdownEndsAt) {
        fuzzFail(
          'exit countdown of "$id" is $running, the model expects '
          '${model.countdownEndsAt}',
        );
      }
      model
        ..block = block
        ..lock = block.lock!;
      final view = engine.blockView(id);
      if (view.lockInForce != _modelLockInForce(block, _ruleNow)) {
        fuzzFail(
          'lockInForce of "$id" is ${view.lockInForce}, oracle expects '
          '${_modelLockInForce(block, _ruleNow)} at $_ruleNow',
        );
      }
      // Fail-closed: without trusted time a locked block is enforced.
      if (trusted == null && !view.active) {
        fuzzFail('locked "$id" inactive without trusted time');
      }
    }
    // Every lock in the engine is known to the model (no lock appears on
    // its own) and the saved state matches.
    for (final block in state.blocks) {
      if (block.isLocked && !locks.containsKey(block.id)) {
        fuzzFail(
          'unknown lock on "${block.id}" (model: ${locks.keys}, '
          'state: ${state.encode()})',
        );
      }
    }
    // Check « Mon VPN » against the independent model and central invariant.
    vpn.checkView(
      engine.vpnView(),
      anyLockInForce: _anyLockInForceNow(),
      trustedNow: _ruleNow,
    );
    final saved = engine.blocks.settle(
      StateStore(h.paths).load(),
      EvaluationTime(
        trustedNow: trusted,
        bestEffortNow: h.clock.bestEffortNow,
        zone: engine.zone,
      ),
      late: h.clock.mayBeLate,
    );
    if (saved.encode() != state.encode()) {
      fuzzFail('saved state differs from the engine state');
    }
  }

  void _checkNotWeaker(_LockModel model, Block block, String what) {
    final old = model.block;
    final lock = block.lock!;
    final missing = old.domains.difference(block.domains);
    if (missing.isNotEmpty) fuzzFail('$what removed $missing from a lock');
    if (!block.enabled) fuzzFail('$what disabled a locked block');
    final uncovered = uncoveredMinutes(block.schedule, old.schedule);
    if (uncovered.isNotEmpty) {
      fuzzFail(
        '$what shrank a locked schedule (minute ${uncovered.first}): '
        '${old.schedule.toJson()} -> ${block.schedule.toJson()}',
      );
    }
    if (lock.mode != model.lock.mode) fuzzFail('$what changed lock mode');
    if (model.lock.until != null &&
        (lock.until == null || lock.until!.isBefore(model.lock.until!))) {
      fuzzFail('$what shortened a lock: ${model.lock.until} -> ${lock.until}');
    }
    if (lock.freezeBefore < model.lock.freezeBefore) {
      fuzzFail(
        '$what reduced freeze: ${model.lock.freezeBefore} -> '
        '${lock.freezeBefore}',
      );
    }
    if (lock.exitPolicy != model.lock.exitPolicy) {
      fuzzFail('$what changed an exit policy');
    }
    if (lock.timeZone != model.lock.timeZone) {
      fuzzFail('$what changed the frozen time zone');
    }
  }
}

bool _isValidDomain(String d) {
  try {
    Domains.normalize(d);
    return true;
  } on RuleViolationException {
    return false;
  }
}

Future<void> _engineModel(Random r) async {
  final h = await EngineHarness.create(
    trustedTime: r.chance(0.8),
    limits: r.chance(0.75) ? _longLockLimits : LockLimits.dev,
    uninstaller: (_) async {},
  );
  final log = <String>[];
  final model = _Model(h, r, log);
  try {
    for (final id in _Model.ids.take(r.range(1, 3))) {
      await model.attempt(
        'create $id',
        () => h.engine.createBlock(
          CreateBlockRequest(
            id: id,
            name: 'Bloc $id',
            domains: [r.domain()].where(_isValidDomain),
            schedule: r.chance(0.5)
                ? const AlwaysSchedule()
                : randomSchedule(r),
          ),
        ),
      );
    }
    for (var i = 0, n = r.range(20, 80); i < n; i++) {
      await model.step();
      if (model.uninstalling) break;
      model.checkInvariants();
    }
    if (_debugLog) stdout.writeln(log.join('\n'));
  } on Object catch (e) {
    // Last steps, to understand the failure without replaying.
    final tail = log.length > 25 ? log.sublist(log.length - 25) : log;
    throw TestFailureWithLog('$e', tail);
  } finally {
    await h.dispose();
  }
}

/// Written out, from a case found by `engine-model` (2026-12-29): under a lock,
/// a change of VPN falls due without being saved, then the system clock jumps.
/// The trusted time may be late, so the engine makes the change wait again:
/// stricter, and the model must follow.
Future<void> unsavedVpnChangeThenClockJump() async {
  final h = await EngineHarness.create(limits: _longLockLimits);
  final model = _Model(h, Random(0), []);
  try {
    final block = await h.engine.createBlock(
      CreateBlockRequest(id: 'a', name: 'A', domains: const ['a.com']),
    );
    final view = await h.engine.lockBlock(
      block.block.id,
      LockRequest(
        duration: kLockedVpnChangeDelay * 3,
        exitPolicy: ExitPolicy.none(),
      ),
    );
    model.locks['a'] = _LockModel(1, view.block, view.block.lock!);
    final before = h.engine.vpnView().current.id;
    final target = kKnownVpns
        .map((vpn) => vpn.id)
        .firstWhere((id) => id != before);
    await h.engine.setVpn(SetVpnRequest(target));
    model.vpn.applyRequest(
      target,
      anyLockInForce: true,
      trustedNow: h.clock.trustedNow,
    );
    model
      ..checkInvariants()
      .._advanceUnsaved(kLockedVpnChangeDelay)
      ..checkInvariants();
    if (h.engine.vpnView().current.id != target) fuzzFail('change not due');

    await model._jumpSystemClock(const Duration(hours: 10));
    model.checkInvariants();
    final after = h.engine.vpnView();
    if (after.current.id != before || after.pending?.vpn.id != target) {
      fuzzFail('the change does not wait again: ${after.current.id}');
    }
  } finally {
    await h.dispose();
  }
}

/// A failure with the last steps of the sequence.
final class TestFailureWithLog implements Exception {
  TestFailureWithLog(this.message, this.steps);

  final String message;
  final List<String> steps;

  @override
  String toString() => '$message\nLast steps:\n  ${steps.join('\n  ')}';
}

Future<void> _engineDegraded(Random r) async {
  final h = await EngineHarness.create(
    degraded: true,
    trustedTime: r.nextBool(),
    uninstaller: (_) async {},
  );
  final log = <String>[];
  final model = _Model(h, r, log);
  try {
    final before = h.engine.state.encode();
    final initialVpn = h.engine.vpnView();
    if (initialVpn.current.id != kNoVpnId || initialVpn.pending != null) {
      fuzzFail('degraded vpnView must allow no VPN and have no pending change');
    }
    for (var i = 0, n = r.range(5, 30); i < n; i++) {
      final id = r.pick(_Model.ids);
      final Future<Object?> Function() action = switch (r.nextInt(10)) {
        0 => () => h.engine.createBlock(
          CreateBlockRequest(id: id, name: 'X', domains: const ['x.com']),
        ),
        1 => () => h.engine.updateBlock(id, UpdateBlockRequest(name: 'Y')),
        2 => () => h.engine.deleteBlock(id),
        3 => () => h.engine.lockBlock(
          id,
          LockRequest(
            duration: const Duration(minutes: 5),
            exitPolicy: ExitPolicy.none(),
          ),
        ),
        4 => () => h.engine.startExit(id),
        5 => () => h.engine.setVpn(
          SetVpnRequest(r.pick(_VpnModel.allValidList)),
        ),
        6 => () => h.engine.cancelVpnChange(),
        7 => () => h.engine.importBlocks(
          BlockImportRequest(BlockExportBundle(const []), dryRun: r.nextBool()),
        ),
        8 => () async => h.engine.exportBlocks(),
        _ => () => h.engine.cancelExit(id),
      };
      try {
        await action();
        fuzzFail('a change was accepted in the degraded mode');
      } on RuleViolationException catch (e) {
        log.add('refused ${e.codes}');
        if (!e.codes.contains(ErrorCodes.stateUnreadable)) {
          fuzzFail('unexpected refusal ${e.codes}');
        }
      }
      if (h.engine.state.encode() != before) {
        fuzzFail('state changed in the degraded mode');
      }
      final vpnView = h.engine.vpnView();
      if (vpnView.current.id != kNoVpnId || vpnView.pending != null) {
        fuzzFail('degraded vpnView changed (${vpnView.current.id})');
      }
      if (r.chance(0.2)) model.advance(Duration(seconds: r.range(1, 600)));
    }
    // Decision 015 (F4): uninstalling waits for the delay, counted on the
    // trusted time from the first one seen in the degraded mode.
    await h.engine.healthTick();
    final since = h.engine.status().degradedSince;
    final trusted = h.clock.trustedNow;
    final early =
        trusted == null ||
        since == null ||
        trusted.isBefore(since.add(kDegradedUninstallDelay));
    try {
      await h.engine.uninstall(const UninstallRequest());
      if (early) fuzzFail('degraded uninstall accepted before the delay');
    } on RuleViolationException catch (e) {
      if (!early) fuzzFail('degraded uninstall refused after the delay');
      if (!e.codes.contains(ErrorCodes.uninstallForbiddenDegraded)) {
        fuzzFail('unexpected refusal ${e.codes}');
      }
    }
    if (trusted != null && !h.engine.isUninstalling) {
      model.advance(kDegradedUninstallDelay);
      await h.engine.uninstall(const UninstallRequest());
      if (!h.engine.isUninstalling) fuzzFail('degraded uninstall refused');
    }
  } on Object catch (e) {
    throw TestFailureWithLog('$e', log);
  } finally {
    await h.dispose();
  }
}
