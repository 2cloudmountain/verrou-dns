import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

void main() {
  group('DomainSetFilter', () {
    final filter = DomainSetFilter(['YouTube.com.', 'ytimg.com']);

    test('blocks a listed domain and its subdomains', () {
      expect(filter.blocks('youtube.com'), isTrue);
      expect(filter.blocks('www.youtube.com'), isTrue);
      expect(filter.blocks('a.b.c.ytimg.com'), isTrue);
    });

    test('does not block look-alike or parent domains', () {
      expect(filter.blocks('notyoutube.com'), isFalse);
      expect(filter.blocks('youtube.com.evil.test'), isFalse);
      expect(filter.blocks('com'), isFalse);
      expect(filter.blocks(''), isFalse);
    });

    test('an empty filter blocks nothing', () {
      expect(DomainSetFilter.empty().blocks('youtube.com'), isFalse);
    });

    test('rejects an invalid domain', () {
      expect(
        () => DomainSetFilter(['https://youtube.com']),
        throwsA(isA<RuleViolationException>()),
      );
    });
  });

  group('anti-bypass list (assets/anti_bypass.json)', () {
    final list = AntiBypassList.parse(
      File('../assets/anti_bypass.json').readAsStringSync(),
    );
    final filter = DomainSetFilter(list.domains);

    test('blocks iCloud Private Relay and the Firefox DoH canary', () {
      expect(filter.blocks('mask.icloud.com'), isTrue);
      expect(filter.blocks('mask-h2.icloud.com'), isTrue);
      expect(filter.blocks('use-application-dns.net'), isTrue);
    });

    test('does not block the rest of iCloud', () {
      expect(filter.blocks('icloud.com'), isFalse);
      expect(filter.blocks('www.icloud.com'), isFalse);
    });
  });

  group('DohEndpoint', () {
    test('NextDNS URL is /<profile>/<device>, known IPs first', () {
      final endpoint = DohEndpoint.nextDns(
        profileId: 'abc123',
        deviceName: 'PC de Test',
        knownIps: ['178.255.153.47', '45.90.28.0'],
      );
      expect(
        endpoint.url.toString(),
        'https://dns.nextdns.io/abc123/PC-de-Test',
      );
      expect(endpoint.bootstrapIps, [
        '178.255.153.47',
        '45.90.28.0',
        '45.90.30.0',
        '2a07:a8c0::',
        '2a07:a8c1::',
      ]);
    });

    test('rejects a profile id that could change the URL path', () {
      for (final id in ['', 'abc/123', '../x', 'ABC123', 'a?b']) {
        expect(
          () => DohEndpoint.nextDns(profileId: id, deviceName: 'pc'),
          throwsArgumentError,
          reason: id,
        );
      }
    });

    test('device name keeps only letters, digits and hyphens', () {
      expect(nextDnsDeviceName('MacBook-Pro.local'), 'MacBook-Pro-local');
      expect(nextDnsDeviceName('PC  de_Léa'), 'PC-de-L-a');
      expect(nextDnsDeviceName('---'), 'VerrouDNS');
      expect(nextDnsDeviceName('a' * 80), hasLength(63));
    });
  });
}
