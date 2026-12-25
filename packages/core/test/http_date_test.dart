import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

void main() {
  group('parseHttpDate', () {
    test('parses IMF-fixdate as UTC', () {
      expect(
        parseHttpDate('Mon, 07 Dec 2026 10:15:30 GMT'),
        DateTime.utc(2026, 12, 7, 10, 15, 30),
      );
    });

    for (final invalid in [
      '',
      'Monday, 07-Dec-26 10:15:30 GMT',
      'Mon Dec  7 10:15:30 2026',
      'Mon, 07 Dec 2026 10:15:30 UTC',
      'Mon, 31 Feb 2026 10:15:30 GMT',
      'Mon, 07 Dec 2026 25:15:30 GMT',
    ]) {
      test('rejects "$invalid"', () {
        expect(parseHttpDate(invalid), isNull);
      });
    }
  });
}
