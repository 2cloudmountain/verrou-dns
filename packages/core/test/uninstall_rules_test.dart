import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  Block block(String id, {Lock? lock}) => Block(
    id: id,
    name: id,
    domains: const ['example.com'],
    schedule: const AlwaysSchedule(),
    enabled: true,
    lock: lock,
  );

  final locked = block(
    'yt',
    lock: Lock(
      until: monday(12),
      exitPolicy: ExitPolicy.none(),
      timeZone: frozenUtc,
    ),
  );
  final free = block('news');

  List<String> codes(List<RuleViolation> violations) => [
    for (final v in violations) v.code,
  ];

  group('normal state', () {
    test('allows uninstalling without any lock', () {
      expect(
        validateUninstall(
          blocks: [free],
          force: false,
          degraded: false,
          degradedSince: null,
          trustedNow: monday(10),
        ),
        isEmpty,
      );
    });

    test('refuses while a block is locked, naming it', () {
      final violations = validateUninstall(
        blocks: [free, locked],
        force: false,
        degraded: false,
        degradedSince: null,
        trustedNow: monday(10),
      );

      expect(codes(violations), [ErrorCodes.uninstallForbiddenByLock]);
      expect(violations.single.message, contains('yt'));
    });

    test('refuses without trusted time while a block is locked', () {
      expect(
        codes(
          validateUninstall(
            blocks: [locked],
            force: false,
            degraded: false,
            degradedSince: null,
            trustedNow: null,
          ),
        ),
        [ErrorCodes.uninstallForbiddenByLock],
      );
    });
  });

  group('force', () {
    test('ignores the locks in a development build', () {
      expect(
        validateUninstall(
          blocks: [locked],
          force: true,
          degraded: false,
          degradedSince: null,
          trustedNow: monday(10),
          devBuild: true,
        ),
        isEmpty,
      );
    });

    test('is refused in a final build', () {
      expect(
        codes(
          validateUninstall(
            blocks: const [],
            force: true,
            degraded: false,
            degradedSince: null,
            trustedNow: monday(10),
            // Explicit: the default follows the build mode of the test run.
            // ignore: avoid_redundant_argument_values
            devBuild: false,
          ),
        ),
        [ErrorCodes.uninstallForceUnavailable],
      );
    });
  });

  group('degraded mode', () {
    test('default delay: 24 h in a final build, 2 min in a dev build', () {
      expect(
        kDegradedUninstallDelay,
        kVerrouDev ? const Duration(minutes: 2) : const Duration(hours: 24),
      );
    });

    test('default delay: refused without trusted time', () {
      expect(
        codes(
          validateUninstall(
            blocks: const [],
            force: false,
            degraded: true,
            degradedSince: null,
            trustedNow: null,
          ),
        ),
        [ErrorCodes.uninstallForbiddenDegraded],
      );
    });

    test('a zero delay (phase 1) still allows it at once', () {
      expect(
        validateUninstall(
          blocks: const [],
          force: false,
          degraded: true,
          degradedSince: null,
          trustedNow: null,
          degradedDelay: Duration.zero,
        ),
        isEmpty,
      );
    });

    group('phase 2 (24 h delay)', () {
      const delay = kDegradedUninstallDelay;

      test('refused before the delay', () {
        expect(
          codes(
            validateUninstall(
              blocks: const [],
              force: false,
              degraded: true,
              degradedSince: monday(10),
              trustedNow: monday(10).add(delay - const Duration(seconds: 1)),
            ),
          ),
          [ErrorCodes.uninstallForbiddenDegraded],
        );
      });

      test('allowed once the delay has elapsed', () {
        expect(
          validateUninstall(
            blocks: const [],
            force: false,
            degraded: true,
            degradedSince: monday(10),
            trustedNow: monday(10).add(delay),
          ),
          isEmpty,
        );
      });

      test('refused without trusted time: the delay does not elapse', () {
        for (final (since, now) in [(null, monday(10)), (monday(10), null)]) {
          expect(
            codes(
              validateUninstall(
                blocks: const [],
                force: false,
                degraded: true,
                degradedSince: since,
                trustedNow: now,
              ),
            ),
            [ErrorCodes.uninstallForbiddenDegraded],
          );
        }
      });
    });
  });
}
