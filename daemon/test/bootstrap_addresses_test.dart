import 'package:test/test.dart';
import 'package:verroudns_daemon/src/storage/bootstrap_store.dart';

void main() {
  group('isUsableBootstrapAddress', () {
    test('refuses what a blocked name resolves to', () {
      for (final ip in ['0.0.0.0', '::', '127.0.0.1', '::1', 'fe80::1']) {
        expect(isUsableBootstrapAddress(ip), isFalse, reason: ip);
      }
      expect(isUsableBootstrapAddress('224.0.0.1'), isFalse);
      expect(isUsableBootstrapAddress('not an ip'), isFalse);
    });

    test('accepts public addresses', () {
      expect(isUsableBootstrapAddress('45.90.28.0'), isTrue);
      expect(isUsableBootstrapAddress('2a07:a8c0::'), isTrue);
    });
  });

  group('mergeBootstrapAddresses', () {
    test('puts the fresh addresses first and keeps the previous ones', () {
      expect(
        mergeBootstrapAddresses(
          ['198.51.100.1'],
          ['192.0.2.1', '198.51.100.1'],
        ),
        ['198.51.100.1', '192.0.2.1'],
      );
    });

    test('drops unusable addresses on both sides', () {
      expect(mergeBootstrapAddresses(['0.0.0.0', '::'], ['::1', '192.0.2.1']), [
        '192.0.2.1',
      ]);
    });

    test('keeps at most kMaxBootstrapAddresses', () {
      final fresh = [for (var i = 1; i <= 6; i++) '198.51.100.$i'];
      final previous = [for (var i = 1; i <= 6; i++) '192.0.2.$i'];
      final merged = mergeBootstrapAddresses(fresh, previous);
      expect(merged, hasLength(kMaxBootstrapAddresses));
      expect(merged.take(6), fresh);
    });
  });
}
