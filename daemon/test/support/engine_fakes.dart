import 'dart:io';
import 'dart:math';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/update/update_manager.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'bypass_fakes.dart';
import 'test_log.dart';

/// A system clock the test sets at will.
final class FakeSystemClock implements SystemClock {
  FakeSystemClock(this.current);

  DateTime current;

  @override
  DateTime now() => current;
}

/// A monotonic clock the test advances manually.
final class FakeMonotonicClock implements MonotonicClock {
  Duration current = Duration.zero;

  /// Thrown by [elapsed] when set: an unexpected engine error.
  Error? crash;

  void advance(Duration d) => current += d;

  @override
  Duration get elapsed {
    if (crash case final crash?) throw crash;
    return current;
  }
}

/// Local DNS stand-in: records what the engine asks.
final class FakeDns implements DnsControl {
  Set<String>? filter;
  Set<String>? bypassFilter;
  int cacheClears = 0;
  int connectionResets = 0;

  /// Whether a DNS server answers.
  bool serversAnswer = true;

  /// Names let through whatever the filters say (a broken filter).
  final leaks = <String>{};

  /// Set by the harness: where probe results are reported.
  void Function({required bool ok})? onResult;

  @override
  String upstreamLabel = 'Cloudflare';

  @override
  void setLocalFilter(Set<String>? domains) =>
      filter = domains == null || domains.isEmpty ? null : {...domains};

  @override
  void setBypassFilter(Set<String>? domains) => bypassFilter = domains;

  @override
  bool blocks(String domain) =>
      !leaks.contains(domain) &&
      DomainSetFilter({
        ...builtInAntiBypassList().domains,
        ...?filter,
        ...?bypassFilter,
      }).blocks(domain);

  @override
  void clearCache() => cacheClears++;

  @override
  void resetConnections() => connectionResets++;

  @override
  Future<bool> probe() async {
    onResult?.call(ok: serversAnswer);
    return serversAnswer;
  }

  @override
  Future<void> close() async {}
}

/// UTC frozen for 10 years from 2026-01-01.
final frozenUtc = FrozenTimeZone.capture(
  const FixedOffsetZone(),
  from: DateTime.utc(2026),
);

/// Monday 2026-12-07 at [hour]:[minute] UTC.
DateTime monday(int hour, [int minute = 0]) =>
    DateTime.utc(2026, 12, 7, hour, minute);

/// An engine wired to fakes, a temporary data directory and fake clocks.
final class EngineHarness {
  EngineHarness._(
    this.dir, {
    required this.limits,
    required this.timings,
    required this.killSwitch,
    this.degraded,
    this.uninstaller,
    this.systemOverride,
    this.trustedTimeProbe,
    this.updates,
    this.bypassSource,
  }) : paths = DataPaths(dir) {
    stateCopy = StateCopy(
      Directory('${dir.path}/second-folder'),
      protect: (_) async {
        if (copyFails) throw const FileSystemException('refusé');
      },
    );
    store = StateStore(paths, copy: stateCopy);
    clock = TrustedClock(system: systemClock, monotonic: monotonic);
  }

  static Future<EngineHarness> create({
    EngineState? state,
    bool trustedTime = true,
    LockLimits limits = LockLimits.dev,
    EngineTimings timings = EngineTimings.dev,
    KillSwitch? killSwitch,
    bool degraded = false,
    Uninstaller? uninstaller,
    SystemAdapter? system,
    Future<void> Function(EngineHarness h)? trustedTimeProbe,
    UpdateManager? updates,
    FakeBypassListSource? bypassSource,
  }) async {
    final dir = await Directory.systemTemp.createTemp('verroudns_engine_');
    final h = EngineHarness._(
      dir,
      limits: limits,
      timings: timings,
      killSwitch: killSwitch,
      degraded: degraded
          ? DegradedMode(
              store: DegradedSinceStore(DataPaths(dir).degradedSince),
            )
          : null,
      uninstaller: uninstaller,
      systemOverride: system,
      trustedTimeProbe: trustedTimeProbe,
      updates: updates,
      bypassSource: bypassSource,
    );
    if (trustedTime) h.clock.recordServerTime(monday(10));
    h.build(state ?? EngineState.initial());
    return h;
  }

  final Directory dir;
  final DataPaths paths;
  final systemClock = FakeSystemClock(monday(10));
  final monotonic = FakeMonotonicClock();
  final dns = FakeDns();
  final system = DryRunSystemAdapter();

  /// Used instead of [system] when given.
  final SystemAdapter? systemOverride;
  final Future<void> Function(EngineHarness h)? trustedTimeProbe;
  final logs = <String>[];
  final events = <EngineEvent>[];
  final LockLimits limits;
  final EngineTimings timings;
  final KillSwitch? killSwitch;
  final DegradedMode? degraded;
  final Uninstaller? uninstaller;
  final UpdateManager? updates;

  /// The engine gets a list manager on this source when given.
  final FakeBypassListSource? bypassSource;
  late StateStore store;

  /// The spare copy of the state, and whether its folder can be protected.
  late StateCopy stateCopy;
  bool copyFails = false;
  late TrustedClock clock;
  late Engine engine;

  /// Builds a new engine on [state] (e.g. to simulate a restart).
  void build(EngineState state) {
    engine = Engine(
      initialState: state,
      store: store,
      clock: clock,
      monotonic: monotonic,
      system: systemOverride ?? system,
      dns: dns,
      config: EngineConfig.defaults(timings: timings),
      blocks: BlockService(limits: limits, templates: testTemplates),
      challenges: ChallengeManager(
        random: Random(1),
        clock: monotonic,
        renderer: ChallengeImageRenderer(random: Random(2)),
        rules: const TypingRules(
          minMedianInterval: Duration.zero,
          minTimePerCharacter: Duration.zero,
        ),
      ),
      killSwitch: killSwitch,
      nextDnsFiles: nextDnsFiles(paths),
      degraded: degraded,
      uninstaller: uninstaller,
      updates: updates,
      trustedTimeProbe: switch (trustedTimeProbe) {
        final probe? => () => probe(this),
        null => null,
      },
      bypassList: switch (bypassSource) {
        final source? => BypassListManager(
          store: BypassListStore(paths.bypassList),
          source: source,
          monotonic: monotonic,
          now: () => clock.bestEffortNow,
          log: logs.add,
        ),
        null => null,
      },
      zone: const FixedOffsetZone(),
      passwordIterations: 10,
      log: (line) {
        logs.add(line);
        logOnFailure(line);
      },
    );
    dns.onResult = engine.onDnsResult;
    engine.events.listen(events.add);
  }

  /// Advances both clocks (trusted time follows the monotonic clock).
  void advance(Duration d) {
    monotonic.advance(d);
    systemClock.current = systemClock.current.add(d);
  }

  Future<void> dispose() async {
    await engine.stop();
    await dir.delete(recursive: true);
  }

  static final testTemplates = [
    BlockTemplate(
      id: 'youtube',
      name: 'YouTube',
      domains: const ['youtube.com', 'ytimg.com'],
    ),
  ];
}

/// A kill switch file in a temporary folder.
final class KillSwitchFixture {
  KillSwitchFixture._(this.dir)
    : killSwitch = KillSwitch(
        File('${dir.path}${Platform.pathSeparator}killswitch'),
      );

  static Future<KillSwitchFixture> create() async => KillSwitchFixture._(
    await Directory.systemTemp.createTemp('verroudns_ks_'),
  );

  final Directory dir;
  final KillSwitch killSwitch;

  void trigger() => killSwitch.file.writeAsStringSync('');

  Future<void> dispose() => dir.delete(recursive: true);
}
