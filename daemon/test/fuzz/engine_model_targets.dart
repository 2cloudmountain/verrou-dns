/// Model-based tests of the engine and the lock rules: random sequences of
/// block operations, locks, extensions, early exits, clock jumps and
/// restarts, on the real `Engine` with fakes (no system change, no network).
///
/// After every step the engine is compared with a small model of what the
/// locks promise (PLAN §3.3, §3.4, §3.5):
/// - a locked block never loses a domain, its schedule never shrinks, it is
///   never disabled nor deleted;
/// - a lock never ends before its `until` on the trusted clock, and never
///   without trusted time;
/// - an exit never succeeds without the steps of its policy, run for this
///   very lock;
/// - without trusted time, a locked block is enforced (fail-closed);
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
    'random block, lock, exit, clock and restart sequences keep the lock '
        'promises',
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

/// What the model knows about one lock.
final class _LockModel {
  _LockModel(this.generation, this.block, this.lock);

  /// Increases with every new lock (any block).
  final int generation;

  /// Last observed state of the locked block: later states must be at least
  /// as strict.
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
  int generation = 0;

  /// The real time. The engine's trusted time follows it while trusted
  /// time is available.
  DateTime trueNow = monday(10);

  Engine get engine => h.engine;

  static const ids = ['a', 'b', 'c', 'd'];

  void advance(Duration d) {
    trueNow = trueNow.add(d);
    h.advance(d);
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
    final op = r.nextInt(25);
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
      case 2 || 3 || 4:
        await _update(id);
      case 5:
        await attempt('delete $id', () => engine.deleteBlock(id));
      case 6 || 7 || 8 || 9:
        await _lock(id);
      case 10:
        final seconds = r.pick([-60, 0, 1, 60, 300, 600, 3600]);
        final view = await attempt(
          'extend $id by $seconds s',
          () => engine.extendLock(
            id,
            r.chance(0.8)
                ? ExtendLockRequest(extendBy: Duration(seconds: seconds))
                : ExtendLockRequest(
                    until: trueNow.add(Duration(seconds: seconds)),
                  ),
          ),
        );
        if (view != null) _observeLockChange(id, view.block, 'extend');
      case 11 || 12 || 13:
        await _startExit(id);
      case 14 || 15 || 16:
        await _typePending();
      case 17:
        final cancelled = await attempt('cancel exit $id', () async {
          await engine.cancelExit(id);
          return true;
        });
        if (cancelled ?? false) locks[id]?.countdownEndsAt = null;
      case 18 || 19:
        final seconds = r.pick([1, 10, 29, 30, 31, 59, 60, 61, 300, 599, 600]);
        advance(Duration(seconds: seconds));
        engine.refresh();
        log.add('advance $seconds s -> $trueNow');
      case 20:
        // The system clock jumps (ignored for locks).
        h.systemClock.current = h.systemClock.current.add(
          Duration(hours: r.range(-24 * 400, 24 * 400)),
        );
        engine.refresh();
        log.add('system clock -> ${h.systemClock.current}');
      case 21:
        await _restart(keepTrustedTime: r.chance(0.6));
      case 22:
        if (!h.clock.hasTrustedTime) {
          h.clock.recordServerTime(trueNow);
          engine.refresh();
          log.add('trusted time back');
        } else {
          await engine.healthTick();
          log.add('health tick');
        }
      case 24:
        await _uninstall();
      default:
        final ms = r.range(0, 2000);
        advance(Duration(milliseconds: ms));
        log.add('advance $ms ms');
    }
  }

  Future<void> _update(String id) async {
    final current = engine.state.blockById(id);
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
    if (view != null) _observeLockChange(id, view.block, 'update');
  }

  Future<void> _lock(String id) async {
    final seconds = r.chance(0.8)
        ? r.pick([60, 120, 300, 599, 600])
        : r.pick([-1, 0, 30, 601]);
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
    final view = await attempt(
      'lock $id ${seconds}s $policy',
      () => engine.lockBlock(
        id,
        LockRequest(
          duration: Duration(seconds: seconds),
          exitPolicy: policy,
        ),
      ),
    );
    if (view == null) return;
    final lock = view.block.lock;
    if (lock == null) fuzzFail('lockBlock returned an unlocked block');
    if (!h.clock.hasTrustedTime) {
      // Counted from the best-effort time: the model only checks that it
      // is kept until then.
      log.add('locked without trusted time until ${lock.until}');
    } else if (lock.until != trueNow.add(Duration(seconds: seconds))) {
      fuzzFail('lock until ${lock.until}, expected now + $seconds s');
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
        case ChallengeResult.fallbackActivated:
          fuzzFail('fallback activated by an exit challenge');
      }
    } else if (event is ChallengeResetEvent) {
      if (right) fuzzFail('right text refused: ${event.reason}');
      pending.add(p); // The session goes on with a new text.
    }
  }

  /// A successful update or extension of a locked block: it must not be
  /// weaker than before.
  void _observeLockChange(String id, Block block, String what) {
    final model = locks[id];
    if (model == null || block.lock == null) return;
    _checkNotWeaker(model, block, what);
    model
      ..block = block
      ..lock = block.lock!;
  }

  /// Set once an uninstallation is accepted: the case stops there.
  bool uninstalling = false;

  Future<void> _uninstall() async {
    final force = r.chance(0.3);
    final locked = [
      for (final b in engine.state.blocks)
        if (b.isLocked) b.id,
    ];
    final accepted = await attempt('uninstall (force: $force)', () async {
      await engine.uninstall(UninstallRequest(force: force));
      return true;
    });
    if (accepted ?? false) {
      // `dart test` is not a dev build: --force must be refused there.
      if (force && !kVerrouDev) fuzzFail('--force accepted in a final build');
      if (!force && locked.isNotEmpty) {
        fuzzFail('UNINSTALL despite the locks of $locked');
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
    h.build(StateStore(h.paths).load());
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
    log.add('restart (trusted time ${keepTrustedTime ? 'kept' : 'lost'})');
  }

  /// Checks every promise of the locks known to the model.
  void checkInvariants() {
    final state = engine.state;
    final trusted = h.clock.trustedNow;
    if (trusted != null && trusted != trueNow) {
      fuzzFail('trusted time $trusted drifted from $trueNow');
    }
    for (final MapEntry(key: id, value: model) in locks.entries.toList()) {
      final block = state.blockById(id);
      final lock = model.lock;
      final countdownOver = switch (lock.exitState) {
        CountdownRunning(:final endsAt) => !trueNow.isBefore(endsAt),
        ExitIdle() => false,
      };
      final mayEnd =
          trusted != null && (!trueNow.isBefore(lock.until!) || countdownOver);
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
      // Fail-closed: without trusted time a locked block is enforced.
      if (trusted == null && !engine.blockView(id).active) {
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
    final saved = engine.blocks.settle(
      StateStore(h.paths).load(),
      EvaluationTime(
        trustedNow: trusted,
        bestEffortNow: h.clock.bestEffortNow,
        zone: engine.zone,
      ),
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
    if (lock.until!.isBefore(model.lock.until!)) {
      fuzzFail('$what shortened a lock: ${model.lock.until} -> ${lock.until}');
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

/// A failure with the last steps of the sequence.
final class TestFailureWithLog implements Exception {
  TestFailureWithLog(this.message, this.steps);

  final String message;
  final List<String> steps;

  @override
  String toString() => '$message\nLast steps:\n  ${steps.join('\n  ')}';
}

Future<void> _engineDegraded(Random r) async {
  // The state the degraded engine runs on: the last known profile only.
  final h = await EngineHarness.create(
    degraded: true,
    trustedTime: r.nextBool(),
    uninstaller: (_) async {},
  );
  final log = <String>[];
  final model = _Model(h, r, log);
  try {
    final before = h.engine.state.encode();
    for (var i = 0, n = r.range(5, 30); i < n; i++) {
      final id = r.pick(_Model.ids);
      final Future<Object?> Function() action = switch (r.nextInt(8)) {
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
        5 => () => h.engine.startFallback(),
        6 => () => h.engine.setup(h.gateway.validKey),
        _ => () => h.engine.cancelExit(id),
      };
      try {
        await action();
        fuzzFail('a change was accepted in the degraded mode');
      } on RuleViolationException catch (e) {
        log.add('refused ${e.codes}');
        if (!e.codes.contains(ErrorCodes.stateUnreadable) &&
            !e.codes.contains(ErrorCodes.fallbackNotAvailable)) {
          fuzzFail('unexpected refusal ${e.codes}');
        }
      }
      if (h.engine.state.encode() != before) {
        fuzzFail('state changed in the degraded mode');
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
