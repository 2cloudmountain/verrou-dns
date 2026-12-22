import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/e2e/dns_probe.dart';
import 'package:verroudns_daemon/src/e2e/scenario.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';

/// A response to `example.org A` with a compressed name in each answer.
Uint8List _response({required int rcode, required List<List<int>> ips}) {
  final query = buildQuery('example.org', DnsType.a, id: 7);
  final out = BytesBuilder()
    ..add([0, 7, 0x81, 0x80 | rcode, 0, 1, 0, ips.length, 0, 0, 0, 0])
    ..add(query.sublist(dnsHeaderLength));
  for (final ip in ips) {
    out.add([0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, ...ip]);
  }
  return out.toBytes();
}

const _wifi = AdapterSnapshot(name: 'Wi-Fi', ipv4: '', ipv6: '', isUp: true);

SystemSnapshot _snapshot({
  Map<String, AdapterSnapshot> adapters = const {'{w}': _wifi},
  Map<String, String> rules = const {'R': 'absente'},
  Map<String, String?> services = const {'S': null},
  List<String> port53 = const [],
}) => SystemSnapshot(
  adapters: adapters,
  firewallRules: rules,
  policies: const {'Chrome DnsOverHttpsMode': null},
  services: services,
  paths: const {r'C:\ProgramData\VerrouDNS-dev': false},
  port53: port53,
);

void main() {
  group('DnsProbe', () {
    test('reads the A records of a response with compressed names', () {
      final bytes = _response(
        rcode: 0,
        ips: [
          [93, 184, 215, 14],
          [1, 2, 3, 4],
        ],
      );
      expect(parseARecords(bytes), ['93.184.215.14', '1.2.3.4']);
    });

    test('only NXDOMAIN is blocked, 0.0.0.0 and real addresses are not', () {
      const nx = DnsProbe(rcode: DnsRcode.nxDomain, addresses: []);
      const zero = DnsProbe(rcode: DnsRcode.noError, addresses: ['0.0.0.0']);
      const real = DnsProbe(rcode: DnsRcode.noError, addresses: ['1.2.3.4']);
      expect([nx.blocked, zero.blocked, real.blocked], [true, false, false]);
      expect([nx.resolved, zero.resolved, real.resolved], [false, false, true]);
    });

    test('a timeout is neither blocked nor resolved', () {
      const probe = DnsProbe.timeout();
      expect(probe.blocked, isFalse);
      expect(probe.resolved, isFalse);
      expect(probe.describe(), 'pas de réponse');
    });

    test('NOERROR without an address is not counted as blocked', () {
      const empty = DnsProbe(rcode: DnsRcode.noError, addresses: []);
      expect(empty.blocked, isFalse);
    });
  });

  group('status helpers', () {
    test('isDnsServerReachable checks the Serveur DNS line', () {
      expect(
        isDnsServerReachable('Serveur DNS : Cloudflare joignable\n'),
        isTrue,
      );
      expect(isDnsServerReachable('Serveur DNS : Google joignable'), isTrue);
      expect(
        isDnsServerReachable(
          'Serveur DNS : Cloudflare INJOIGNABLE depuis 22/12/2026 10:00:00',
        ),
        isFalse,
      );
      expect(isDnsServerReachable('VerrouDNS 0.1.0 — mode : normal'), isFalse);
    });

    test('hasHealthyBypassList requires at least 10000 domains and no '
        'ATTENTION', () {
      expect(
        E2eScenario.hasHealthyBypassList(
          'Liste anti-contournement : 15458 domaines, du 22/12/2026 10:00:00',
        ),
        isTrue,
      );
      expect(
        E2eScenario.hasHealthyBypassList(
          'Liste anti-contournement : 9999 domaines, du 22/12/2026 10:00:00',
        ),
        isFalse,
      );
      expect(
        E2eScenario.hasHealthyBypassList(
          'Liste anti-contournement : 15458 domaines, du 22/12/2026 10:00:00 '
          '— ATTENTION : téléchargement échoué',
        ),
        isFalse,
      );
      expect(
        E2eScenario.hasHealthyBypassList('Liste anti-contournement : absente'),
        isFalse,
      );
    });
  });

  group('SystemSnapshot', () {
    test('survives a JSON round trip', () {
      final s = _snapshot(
        adapters: const {
          '{w}': _wifi,
          '{e}': AdapterSnapshot(
            name: 'Ethernet',
            ipv4: '192.168.1.1',
            ipv6: null,
            isUp: false,
          ),
        },
        services: const {'S': 'running'},
        port53: const ['UDP 127.0.0.1:53 : verroudns.exe (PID 1)'],
      );
      final copy = SystemSnapshot.fromJson(s.toJson());
      expect(copy.toJson(), s.toJson());
      expect(diffSnapshots(s, copy), isEmpty);
    });

    test('a changed DNS, rule or service is a new difference', () {
      final before = _snapshot();
      final after = _snapshot(
        adapters: const {
          '{w}': AdapterSnapshot(
            name: 'Wi-Fi',
            ipv4: '127.0.0.1',
            ipv6: '',
            isUp: true,
          ),
        },
        rules: const {'R': 'conforme'},
        services: const {'S': 'running'},
      );
      final diffs = diffSnapshots(before, after);
      expect(diffs, hasLength(3));
      expect(diffs.every((d) => !d.known), isTrue);
      expect(diffs.first.description, contains('auto → 127.0.0.1'));
    });

    test('no IPv6 DNS value and an empty one are the same (automatic)', () {
      const noValue = AdapterSnapshot(
        name: 'Ethernet 3',
        ipv4: '',
        ipv6: null,
        isUp: true,
      );
      const empty = AdapterSnapshot(
        name: 'Ethernet 3',
        ipv4: '',
        ipv6: '',
        isUp: true,
      );
      expect(
        diffSnapshots(
          _snapshot(adapters: const {'{e}': noValue}),
          _snapshot(adapters: const {'{e}': empty}),
        ),
        isEmpty,
      );
    });

    test('an adapter that appeared or vanished is a known difference', () {
      final before = _snapshot();
      final after = _snapshot(
        adapters: const {
          '{bt}': AdapterSnapshot(
            name: 'Bluetooth',
            ipv4: '',
            ipv6: '',
            isUp: false,
          ),
        },
      );
      final diffs = diffSnapshots(before, after);
      expect(diffs, hasLength(2));
      expect(diffs.every((d) => d.known), isTrue);
    });

    test('a new PID on port 53 is not a difference, a new program is', () {
      final before = _snapshot(
        port53: const ['UDP 127.0.0.1:53 : dnscache.exe (PID 10)'],
      );
      final samePid = _snapshot(
        port53: const ['UDP 127.0.0.1:53 : dnscache.exe (PID 99)'],
      );
      final other = _snapshot(
        port53: const ['UDP 127.0.0.1:53 : verroudns.exe (PID 99)'],
      );
      expect(diffSnapshots(before, samePid), isEmpty);
      expect(diffSnapshots(before, other), hasLength(2));
    });
  });
}
