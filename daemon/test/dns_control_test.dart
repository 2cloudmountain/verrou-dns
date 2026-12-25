import 'package:test/test.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/dns_fixtures.dart';

void main() {
  group('ResolverDnsControl', () {
    (DnsResolver, ResolverDnsControl, List<bool>) wire(DnsUpstream upstream) {
      final resolver = DnsResolver(
        upstream: upstream,
        cache: DnsCache(clock: FakeMonotonicClock()),
        antiBypass: DomainSetFilter(['fixed.example']),
      );
      final results = <bool>[];
      final control = ResolverDnsControl(
        resolver: resolver,
        onResult: ({required ok}) => results.add(ok),
      );
      return (resolver, control, results);
    }

    test('traffic and probes report whether a server answers', () async {
      var down = false;
      final (resolver, control, results) = wire(
        FakeUpstream((q) async {
          if (down) throw UpstreamException('down');
          return answerA(q, ['192.0.2.53']);
        }),
      );

      expect(await control.probe(), isTrue);
      down = true;
      expect(await control.probe(), isFalse);
      await resolver.resolve(
        buildQuery('example.org', DnsType.a),
        DnsTransport.udp,
      );

      expect(results, [true, false, false]);
      await control.close();
    });

    test('says which server is used after a failover', () async {
      final down = <String>{'Cloudflare'};
      DnsUpstream server(String label) => FakeUpstream((q) async {
        if (down.contains(label)) throw UpstreamException('down');
        return answerA(q, ['192.0.2.53']);
      }, label: label);
      final (_, control, results) = wire(
        FailoverUpstream([
          server('Cloudflare'),
          server('Google'),
        ], clock: FakeMonotonicClock()),
      );
      expect(control.upstreamLabel, 'Cloudflare');

      expect(await control.probe(), isTrue);

      expect(control.upstreamLabel, 'Google');
      expect(results, [true], reason: 'one server is enough');
      await control.close();
    });

    test('blocks() follows the three filters', () async {
      final (_, control, _) = wire(FakeUpstream.fixed());
      control
        ..setLocalFilter({'block.example'})
        ..setBypassFilter({'vpn.example'});

      expect(control.blocks('www.fixed.example'), isTrue);
      expect(control.blocks('www.block.example'), isTrue);
      expect(control.blocks('www.vpn.example'), isTrue);
      expect(control.blocks('example.org'), isFalse);

      control
        ..setLocalFilter(null)
        ..setBypassFilter(null);
      expect(control.blocks('block.example'), isFalse);
      expect(control.blocks('vpn.example'), isFalse);
      await control.close();
    });
  });
}
