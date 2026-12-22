import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/dns_fixtures.dart';

void main() {
  group('ResolverDnsControl', () {
    test('rebuilds the NextDNS upstream immediately when bootstrap addresses '
        'change, and ignores identical lists', () async {
      final created = <DohEndpoint>[];
      var closedCount = 0;
      DnsUpstream makeUpstream(DohEndpoint endpoint) {
        created.add(endpoint);
        return _CountingUpstream(
          (q) async => answerA(q, ['192.0.2.53']),
          onClose: () => closedCount++,
        );
      }

      final initial = _CountingUpstream(
        (q) async => answerA(q, ['192.0.2.53']),
        onClose: () => closedCount++,
      );
      final resolver = DnsResolver(
        upstream: initial,
        cache: DnsCache(clock: FakeMonotonicClock()),
      );
      final control =
          ResolverDnsControl(
              resolver: resolver,
              initialProfileId: 'abc123',
              deviceName: 'PC',
              initialKnownIps: const ['198.51.100.1'],
              upstreamFactory: makeUpstream,
            )
            // Same list as initialKnownIps: no rebuild.
            ..useNextDnsAddresses(const ['198.51.100.1']);
      expect(created, isEmpty);
      expect(closedCount, 0);

      // New IP list: rebuilds immediately and closes previous upstream.
      control.useNextDnsAddresses(const ['203.0.113.10', 'not-an-ip']);
      expect(created, hasLength(1));
      expect(created.single.bootstrapIps.first, '203.0.113.10');
      expect(closedCount, 1);

      // Repeating the same valid list does not rebuild again.
      control.useNextDnsAddresses(const ['203.0.113.10']);
      expect(created, hasLength(1));

      await control.close();
    });

    test('keeps a fail-closed upstream in degraded mode when bootstrap '
        'addresses arrive', () async {
      final created = <DohEndpoint>[];
      final initial = FakeUpstream(
        (_) async => throw UpstreamException('fail-closed'),
      );
      final resolver = DnsResolver(
        upstream: initial,
        cache: DnsCache(clock: FakeMonotonicClock()),
      );
      final control = ResolverDnsControl(
        resolver: resolver,
        initialProfileId: null,
        deviceName: 'PC',
        failClosed: true,
        upstreamFactory: (endpoint) {
          created.add(endpoint);
          return FakeUpstream((q) async => answerA(q, ['192.0.2.53']));
        },
      )..useNextDnsAddresses(const ['203.0.113.10']);

      expect(created, isEmpty);
      expect(await control.probeNextDns(), isFalse);
      await control.close();
    });

    test('the fallback moves to the next server when one stops answering, '
        'and says which one is used', () async {
      final down = <String>{'Cloudflare'};
      final resolver = DnsResolver(
        upstream: FakeUpstream((_) async => throw UpstreamException('x')),
        cache: DnsCache(clock: FakeMonotonicClock()),
      );
      final control = ResolverDnsControl(
        resolver: resolver,
        initialProfileId: 'abc123',
        deviceName: 'PC',
        clock: FakeMonotonicClock(),
        upstreamFactory: (endpoint) => FakeUpstream((q) async {
          if (down.contains(endpoint.label)) throw UpstreamException('down');
          return answerA(q, ['192.0.2.53']);
        }, label: endpoint.label),
      );

      final endpoints = [DohEndpoint.cloudflare(), DohEndpoint.google()];
      expect(await control.useFallback(endpoints), 'Google');

      down
        ..clear()
        ..add('Google');
      await resolver.resolve(
        buildQuery('example.com', DnsType.a),
        DnsTransport.udp,
      );
      expect(control.upstreamLabel, 'Cloudflare');
      await control.close();
    });

    test(
      'logs the first DoH failure, throttles repeats, and logs recovery',
      () async {
        final clock = FakeMonotonicClock();
        final logs = <String>[];
        UpstreamException? error = UpstreamException(
          'NextDNS: timeout after 5s',
        );
        final resolver = DnsResolver(
          upstream: FakeUpstream((q) async {
            final current = error;
            if (current != null) throw current;
            return answerA(q, ['192.0.2.53']);
          }),
          cache: DnsCache(clock: clock),
        );
        final control = ResolverDnsControl(
          resolver: resolver,
          initialProfileId: 'abc123',
          deviceName: 'PC',
          upstreamFactory: (_) =>
              FakeUpstream((q) async => answerA(q, ['192.0.2.53'])),
          log: logs.add,
          clock: clock,
        );

        // First failure logged immediately.
        expect(await control.probeNextDns(), isFalse);
        expect(logs, ['DoH NextDNS en échec : NextDNS: timeout after 5s']);

        // Burst of identical failures is suppressed.
        clock.advance(const Duration(seconds: 5));
        expect(await control.probeNextDns(), isFalse);
        expect(await control.probeNextDns(), isFalse);
        expect(logs, hasLength(1));

        // Different error logged once errorLogInterval elapsed.
        error = UpstreamException('NextDNS: TLS handshake failed');
        clock.advance(const Duration(seconds: 30));
        expect(await control.probeNextDns(), isFalse);
        expect(logs, hasLength(2));
        expect(logs.last, contains('TLS handshake failed'));

        // Same error repeated after repeatErrorLogInterval logs a reminder.
        clock.advance(const Duration(minutes: 5));
        expect(await control.probeNextDns(), isFalse);
        expect(logs, hasLength(3));

        // Recovery logs once.
        error = null;
        expect(await control.probeNextDns(), isTrue);
        expect(logs.last, 'DoH NextDNS : de nouveau joignable.');

        // Further successes stay quiet.
        expect(await control.probeNextDns(), isTrue);
        expect(logs, hasLength(4));

        await control.close();
      },
    );
  });
}

final class _CountingUpstream implements DnsUpstream {
  _CountingUpstream(this._handler, {required this.onClose});

  final Future<Uint8List> Function(Uint8List query) _handler;
  final void Function() onClose;

  @override
  String get label => 'NextDNS';

  @override
  Future<Uint8List> exchange(Uint8List query) => _handler(query);

  @override
  void close() => onClose();
}
