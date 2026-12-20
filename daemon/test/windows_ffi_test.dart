@TestOn('windows')
library;

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/system/windows/ip_helper.dart';
import 'package:verroudns_daemon/src/system/windows/registry.dart';
import 'package:verroudns_daemon/src/system/windows/service_manager.dart';
import 'package:verroudns_daemon/src/system/windows/windows_api.dart';

/// The real Windows APIs, **reads only** (decision 009 §3): nothing is
/// written to the registry, the network settings or the services, and no
/// admin right is needed.
void main() {
  group('registry (read)', () {
    final registry = Win32Registry();
    const currentVersion = r'SOFTWARE\Microsoft\Windows NT\CurrentVersion';

    test('reads a string value', () {
      expect(registry.read(currentVersion, 'ProductName'), isA<String>());
      expect(
        registry.read(currentVersion, 'ProductName')! as String,
        contains('Windows'),
      );
    });

    test('reads a DWORD value', () {
      expect(
        registry.read(currentVersion, 'CurrentMajorVersionNumber'),
        greaterThanOrEqualTo(10),
      );
    });

    test('a missing value or key reads as null', () {
      expect(registry.read(currentVersion, 'VerrouDNS-absent'), isNull);
      expect(registry.read(r'SOFTWARE\VerrouDNS-absent', 'x'), isNull);
      expect(registry.keyExists(r'SOFTWARE\VerrouDNS-absent'), isFalse);
      expect(registry.keyExists(currentVersion), isTrue);
    });

    test('enumerates the values of a key', () {
      final values = registry.readAll(currentVersion);

      expect(values, containsPair('ProductName', isA<String>()));
      expect(values.length, greaterThan(5));
      expect(registry.readAll(r'SOFTWARE\VerrouDNS-absent'), isEmpty);
    });

    test('reads the firewall rules', () {
      const rules =
          r'SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters'
          r'\FirewallPolicy\FirewallRules';

      final values = registry.readAll(rules);

      expect(values, isNotEmpty);
      expect(values.values.whereType<String>().first, startsWith('v2.'));
    });

    test('lists the subkeys of a key', () {
      final services = registry.subKeys(r'SYSTEM\CurrentControlSet\Services');

      expect(services.map((s) => s.toLowerCase()), contains('dnscache'));
      expect(registry.subKeys(r'SOFTWARE\VerrouDNS-absent'), isEmpty);
    });
  });

  group('IP Helper (read)', () {
    final network = Win32NetworkDns();

    test('lists the adapters with a GUID and a name', () {
      final adapters = network.adapters();

      expect(adapters, isNotEmpty);
      for (final adapter in adapters) {
        expect(() => parseGuid(adapter.guid), returnsNormally);
        expect(adapter.friendlyName, isNotEmpty);
      }
      expect(
        adapters.any((a) => a.ifType == NetworkAdapter.ifTypeSoftwareLoopback),
        isTrue,
        reason: 'Windows always has the loopback adapter',
      );
    });

    test('an adapter that is up has DNS servers', () {
      final up = network.adapters().where(
        (a) => a.isUp && a.ifType != NetworkAdapter.ifTypeSoftwareLoopback,
      );

      expect(up.any((a) => a.dnsServers.isNotEmpty), isTrue);
    });
  });

  group('service manager (read)', () {
    final services = Win32ServiceControl();

    test('the DNS client service is running', () {
      expect(services.query('Dnscache'), ServiceState.running);
    });

    test('a missing service reads as null', () {
      expect(services.query('VerrouDNS-absent-service'), isNull);
    });
  });

  test('parses a GUID in text order', () {
    expect(parseGuid('{00112233-4455-6677-8899-AABBCCDDEEFF}'), [
      0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, //
      0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF,
    ]);
    expect(() => parseGuid('not-a-guid'), throwsFormatException);
  });
}
