import 'dart:async';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/bypass_fakes.dart';
import 'support/dns_fixtures.dart' show FakeUpstream;
import 'support/engine_fakes.dart';

/// The engine with the downloaded list and « Mon VPN » (M13, decision 024).
void main() {
  late EngineHarness h;
  late FakeBypassListSource source;

  tearDown(() => h.dispose());

  Future<void> create({
    bool trustedTime = true,
    bool degraded = false,
    EngineState? state,
  }) async {
    source = FakeBypassListSource()
      ..text = bypassListText(
        10000,
        extra: [
          'surfshark.com',
          'nordvpn.com',
          'mullvad.net',
          'dns.google.com',
        ],
      );
    h = await EngineHarness.create(
      trustedTime: trustedTime,
      degraded: degraded,
      state: state,
      // Final-build limits: the lock must outlast the delay.
      limits: LockLimits.release,
      bypassSource: source,
    );
  }

  /// Runs one health tick and waits for the download.
  Future<void> tick() async {
    await h.engine.healthTick();
    await h.engine.bypassList!.idle;
  }

  bool blocked(String name) =>
      DomainSetFilter(h.dns.bypassFilter ?? const <String>{}).blocks(name);

  Future<void> lock([Duration d = const Duration(days: 9)]) async {
    await h.engine.createBlock(
      CreateBlockRequest(id: 'b', name: 'B', domains: const ['b.example']),
    );
    await h.engine.lockBlock(
      'b',
      LockRequest(duration: d, exitPolicy: ExitPolicy.none()),
    );
  }

  test('the list is filtered once downloaded, the cache cleared, the status '
      'filled', () async {
    await create();
    h.engine.loadFilters();
    expect(h.dns.bypassFilter, isNull);
    expect(h.engine.status().bypassList!.warning, isNotNull);
    final clears = h.dns.cacheClears;

    await tick();

    expect(blocked('dns.google.com'), isTrue);
    expect(blocked('api.surfshark.com'), isFalse);
    expect(blocked('dns.surfshark.com'), isTrue);
    expect(blocked('api.nordvpn.com'), isTrue);
    expect(h.dns.cacheClears, clears + 1);
    final status = h.engine.status().bypassList!;
    expect(status.domainCount, 10004);
    expect(status.warning, isNull);
    expect(h.events.whereType<StateChanged>(), isNotEmpty);
  });

  test('blocks and the saved list are filtered before the engine starts, '
      'without NextDNS nor trusted time', () async {
    await create();
    h.engine.loadFilters();
    await tick();
    await lock();
    final saved = StateStore(h.paths).load();
    h
      ..clock = TrustedClock(system: h.systemClock, monotonic: h.monotonic)
      ..build(saved);
    h.dns
      ..filter = null
      ..bypassFilter = null;

    h.engine.loadFilters();

    expect(h.dns.filter, {'b.example'});
    expect(blocked('api.nordvpn.com'), isTrue);
  });

  test('a block wins over the chosen VPN and over an exception', () async {
    await create();
    h.engine.loadFilters();
    await tick();
    await h.engine.createBlock(
      CreateBlockRequest(
        id: 'b',
        name: 'B',
        domains: const ['surfshark.com', 'github.com'],
      ),
    );
    final resolver = DnsResolver(
      upstream: FakeUpstream.fixed(),
      cache: DnsCache(clock: h.monotonic),
      localFilter: DomainSetFilter(h.dns.filter!),
      bypassFilter: DomainSetFilter.normalized(h.dns.bypassFilter!),
    );
    Future<int> rcode(String name) async => DnsResponseInfo.parse(
      (await resolver.resolve(buildQuery(name, DnsType.a), DnsTransport.udp))!,
    ).rcode;

    expect(await rcode('api.surfshark.com'), DnsRcode.nxDomain);
    expect(await rcode('github.com'), DnsRcode.nxDomain);
    expect(await rcode('nordvpn.com'), DnsRcode.nxDomain);
    expect(await rcode('example.org'), DnsRcode.noError);
  });

  test('a slow download delays nothing', () async {
    await create();
    h.engine.loadFilters();
    source.gate = Completer<void>();
    await h.engine.healthTick();
    await h.engine.healthTick();
    expect(source.fetches, 1);
    source.gate!.complete();
    await h.engine.bypassList!.idle;
    expect(h.engine.bypassList!.list, isNotNull);
  });

  test('stop closes the source', () async {
    await create();
    await h.engine.stop();
    expect(source.closed, isTrue);
  });

  group('Mon VPN', () {
    test('without a lock: at once, saved, and the old VPN is blocked '
        'again', () async {
      await create();
      h.engine.loadFilters();
      await tick();
      final clears = h.dns.cacheClears;

      final view = await h.engine.setVpn(const SetVpnRequest('nordvpn'));

      expect(view.current.id, 'nordvpn');
      expect(view.pending, isNull);
      expect(blocked('api.nordvpn.com'), isFalse);
      expect(blocked('dns1.nordvpn.com'), isTrue);
      expect(blocked('api.surfshark.com'), isTrue);
      expect(h.dns.cacheClears, greaterThan(clears));
      expect(StateStore(h.paths).load().vpnId, 'nordvpn');
    });

    test('with a lock: after the delay, across a restart', () async {
      await create();
      h.engine.loadFilters();
      await tick();
      await lock();

      final view = await h.engine.setVpn(const SetVpnRequest('nordvpn'));
      expect(view.current.id, 'surfshark');
      expect(view.pending!.vpn.name, 'NordVPN');
      expect(view.pending!.readyAt, monday(10).add(kLockedVpnChangeDelay));
      expect(blocked('api.nordvpn.com'), isTrue);
      expect(blocked('api.surfshark.com'), isFalse);

      h.build(StateStore(h.paths).load());
      h.engine
        ..loadFilters()
        ..refresh();
      expect(h.engine.vpnView().pending, isNotNull);

      h.advance(kLockedVpnChangeDelay);
      h.engine.refresh();
      expect(h.engine.state.blockById('b')!.isLocked, isTrue);
      expect(h.engine.vpnView().current.id, 'nordvpn');
      expect(blocked('api.nordvpn.com'), isFalse);
      expect(blocked('api.surfshark.com'), isTrue);
      expect(h.logs, contains('Changement de VPN appliqué : NordVPN.'));
    });

    test('with a lock and no trusted time: waits, then counts from the first '
        'trusted time', () async {
      await create(trustedTime: false);
      await lock();
      final view = await h.engine.setVpn(const SetVpnRequest('nordvpn'));
      expect(view.pending!.requestedAt, isNull);
      expect(view.pending!.readyAt, isNull);

      h.advance(const Duration(days: 3));
      h.engine.refresh();
      expect(h.engine.vpnView().current.id, 'surfshark');

      h.clock.recordServerTime(monday(10, 1));
      h.engine.refresh();
      expect(h.engine.vpnView().current.id, 'surfshark');
      expect(h.engine.vpnView().pending!.requestedAt, monday(10, 1));
      await h.engine.stop(); // Waits for the save.
      final saved = StateStore(h.paths).load();
      expect(saved.vpnChange!.requestedAt, monday(10, 1));
      h
        ..build(saved)
        ..advance(kLockedVpnChangeDelay);
      h.engine.refresh();
      expect(h.engine.vpnView().current.id, 'nordvpn');
    });

    test('mode A lock: immediate while suspended, delayed while in force or '
        'without trusted time', () async {
      await create();
      await h.engine.createBlock(
        CreateBlockRequest(
          id: 'b',
          name: 'B',
          domains: const ['b.example'],
          schedule: WeeklySchedule({
            Weekday.monday: [TimeRange.parse('12:00', '14:00')],
          }),
        ),
      );
      await h.engine.lockBlock(
        'b',
        LockRequest(mode: LockMode.duringSlots, exitPolicy: ExitPolicy.none()),
      );
      expect(
        (await h.engine.setVpn(const SetVpnRequest('nordvpn'))).current.id,
        'nordvpn',
      );

      h.advance(const Duration(hours: 3)); // 13:00, in force.
      final waiting = await h.engine.setVpn(const SetVpnRequest('mullvad'));
      expect(waiting.current.id, 'nordvpn');
      expect(waiting.pending!.vpn.id, 'mullvad');

      await h.engine.stop();
      h
        ..clock = TrustedClock(system: h.systemClock, monotonic: h.monotonic)
        ..build(StateStore(h.paths).load())
        ..advance(const Duration(hours: 3)); // 16:00, but not trusted.
      expect(h.engine.vpnView().current.id, 'nordvpn');

      h.clock.recordServerTime(monday(16)); // Suspended: applied.
      expect(h.engine.vpnView().current.id, 'mullvad');
    });

    test('cancelled: the current VPN stays', () async {
      await create();
      await lock();
      await h.engine.setVpn(const SetVpnRequest('nordvpn'));
      final view = await h.engine.cancelVpnChange();
      expect(view.pending, isNull);
      h.advance(kLockedVpnChangeDelay);
      h.engine.refresh();
      expect(h.engine.vpnView().current.id, 'surfshark');
    });

    test('« Aucun » is immediate under a lock', () async {
      await create();
      h.engine.loadFilters();
      await tick();
      await lock();
      final view = await h.engine.setVpn(const SetVpnRequest(kNoVpnId));
      expect(view.current.name, 'Aucun');
      expect(blocked('api.surfshark.com'), isTrue);
    });

    test('degraded: no VPN is allowed, no change either', () async {
      await create(degraded: true);
      h.engine.loadFilters();
      await tick();
      expect(blocked('api.surfshark.com'), isTrue);
      expect(h.engine.vpnView().current.id, kNoVpnId);
      expect(h.dns.filter, isNull);
      await expectLater(
        h.engine.setVpn(const SetVpnRequest('nordvpn')),
        throwsA(isA<RuleViolationException>()),
      );
    });
  });
}
