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
}
