import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  group('activeDomains', () {
    final workHours = weekly([(Weekday.monday, '09:00', '17:00')]);
    EvaluationTime at(DateTime t, {bool trusted = true}) => EvaluationTime(
      trustedNow: trusted ? t : null,
      bestEffortNow: t,
      zone: utc,
    );

    Block block(String id, List<String> domains, {Lock? lock}) => Block(
      id: id,
      name: id,
      domains: domains,
      schedule: workHours,
      enabled: true,
      lock: lock,
    );

    test(
      'a domain is blocked if at least one block containing it is active',
      () {
        final blocks = [
          block('a', ['youtube.com', 'youtu.be']),
          Block(
            id: 'b',
            name: 'b',
            domains: const ['youtube.com', 'reddit.com'],
            schedule: const AlwaysSchedule(),
            enabled: true,
          ),
        ];
        expect(activeDomains(blocks, at(monday(20))), {
          'youtube.com',
          'reddit.com',
        });
      },
    );

    test('an inactive block blocks nothing', () {
      expect(
        activeDomains([
          block('a', ['x.com']),
        ], at(monday(20))),
        isEmpty,
      );
    });

    test('a locked block without trusted time is active (fail-closed)', () {
      final locked = block(
        'a',
        ['x.com'],
        lock: Lock(
          until: monday(12, 0, 1),
          exitPolicy: ExitPolicy.none(),
          timeZone: frozenUtc,
        ),
      );
      expect(activeDomains([locked], at(monday(20), trusted: false)), {
        'x.com',
      });
    });

    test('no block, no domain', () {
      expect(activeDomains(const [], at(monday(10))), isEmpty);
    });
  });
}
