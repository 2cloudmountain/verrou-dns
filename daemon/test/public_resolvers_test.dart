import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/system/public_resolvers.dart';

/// The public resolver list and address ranges (decision 015, F6, F9).
void main() {
  group('kPublicResolverAddresses', () {
    test('every entry is an address or a CIDR block, without duplicates', () {
      for (final entry in kPublicResolverAddresses) {
        final address = entry.split('/').first;
        expect(InternetAddress.tryParse(address), isNotNull, reason: entry);
        expect(AddressRange.tryParse(entry), isNotNull, reason: entry);
      }
      expect(
        kPublicResolverAddresses.toSet(),
        hasLength(kPublicResolverAddresses.length),
      );
    });

    test('never covers the loopback nor a private network', () {
      final ranges = [
        for (final entry in kPublicResolverAddresses)
          AddressRange.tryParse(entry)!,
      ];
      for (final local in [
        '127.0.0.1',
        '::1',
        '10.0.0.1',
        '192.168.1.1',
        '172.16.0.1',
        'fe80::1',
      ]) {
        expect(
          AddressRange.tryParse(local)!.coveredBy(ranges),
          isFalse,
          reason: local,
        );
      }
    });
  });

  group('AddressRange', () {
    test('reads an address, a range, a prefix or a mask', () {
      expect(
        AddressRange.tryParse('10.0.0.0/8'),
        AddressRange.tryParse('10.0.0.0-10.255.255.255'),
      );
      expect(
        AddressRange.tryParse('10.1.2.3/255.0.0.0'),
        AddressRange.tryParse('10.0.0.0-10.255.255.255'),
      );
      expect(
        AddressRange.tryParse('2a07:a8c0::/32'),
        AddressRange.tryParse(
          '2a07:a8c0::-2a07:a8c0:ffff:ffff:ffff:ffff:ffff:ffff',
        ),
      );
      expect(AddressRange.tryParse('1.1.1.1')!.bits, 32);
    });

    test('refuses keywords, reversed ranges and bad masks', () {
      for (final text in [
        'LocalSubnet',
        'DNS',
        '10.0.0.9-10.0.0.1',
        '1.1.1.1-::1',
        '10.0.0.0/33',
        '10.0.0.0/255.0.255.0',
        '',
      ]) {
        expect(AddressRange.tryParse(text), isNull, reason: text);
      }
    });

    test('covers through adjacent or overlapping ranges only', () {
      expect(
        AddressRange.covers(
          ['0.0.0.0/1', '128.0.0.0-200.0.0.0', '200.0.0.1-255.255.255.255'],
          ['0.0.0.0-255.255.255.255'],
        ),
        isTrue,
      );
      expect(
        AddressRange.covers(
          ['0.0.0.0/1', '128.0.0.1-255.255.255.255'],
          ['0.0.0.0-255.255.255.255'],
        ),
        isFalse,
      );
      expect(AddressRange.covers(['::/0'], ['1.1.1.1']), isFalse);
      expect(AddressRange.covers(['1.1.1.1'], ['nonsense']), isFalse);
    });
  });
}
