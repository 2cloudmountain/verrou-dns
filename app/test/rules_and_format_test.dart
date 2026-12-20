import 'package:flutter_test/flutter_test.dart';
import 'package:verroudns_app/src/ui/domain_editor.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_app/src/ui/lock_form.dart';
import 'package:verroudns_core/verroudns_core.dart';

void main() {
  final now = DateTime.utc(2026, 12, 11, 12);

  LockForm form({
    bool useDuration = true,
    Duration? duration = const Duration(hours: 1),
    DateTime? until,
    bool textEnabled = true,
    int? textLength = 200,
    bool countdownEnabled = true,
    double? countdownMinutes = 60,
  }) => LockForm(
    useDuration: useDuration,
    duration: duration,
    until: until,
    textEnabled: textEnabled,
    textLength: textLength,
    countdownEnabled: countdownEnabled,
    countdownMinutes: countdownMinutes,
  );

  // Without `limits`: the limits of the build the tests run in (final).
  group('lockFormErrors reads the fields and applies the core rules', () {
    test('the defaults of a final build are accepted', () {
      expect(lockFormErrors(form(), now: now), isEmpty);
      final request = form().toRequest();
      expect(request.duration, const Duration(hours: 1));
      expect(request.exitPolicy.randomTextLength, 200);
      expect(request.exitPolicy.countdown, const Duration(minutes: 60));
    });

    test('the rules are those of core (validateLockTerms), with the given '
        'limits', () {
      // Too long for a development build, text and countdown too short.
      final f = form(
        duration: const Duration(minutes: 11),
        textLength: 19,
        countdownMinutes: 0.25,
      );
      final expected = validateLockTerms(
        until: now.add(const Duration(minutes: 11)),
        exitPolicy: ExitPolicy(
          randomTextLength: 19,
          countdown: const Duration(seconds: 15),
        ),
        now: now,
        limits: LockLimits.dev,
      );
      expect(expected, hasLength(3));
      expect(lockFormErrors(f, now: now, limits: LockLimits.dev), [
        for (final v in expected) v.message,
      ]);
    });

    test('zero, a missing value or an absurd number is refused, without '
        'throwing', () {
      expect(lockFormErrors(form(textLength: 0), now: now), [
        contains('positives'),
      ]);
      expect(lockFormErrors(form(duration: null), now: now), [
        'Indiquez une durée.',
      ]);
      expect(
        lockFormErrors(form(countdownMinutes: double.infinity), now: now),
        ['Indiquez la durée du compte à rebours.'],
      );
      expect(lockFormErrors(form(countdownMinutes: 1e300), now: now), [
        'Indiquez la durée du compte à rebours.',
      ]);
    });

    test('endAt is the end the engine will set', () {
      expect(form().endAt(now), now.add(const Duration(hours: 1)));
      expect(form(useDuration: false).endAt(now), isNull);
      expect(
        form(
          useDuration: false,
          until: now.add(const Duration(days: 1)),
        ).endAt(now),
        now.add(const Duration(days: 1)),
      );
    });

    test('"until" must be chosen and in the future', () {
      expect(lockFormErrors(form(useDuration: false), now: now), [
        contains('Choisissez'),
      ]);
      expect(lockFormErrors(form(useDuration: false, until: now), now: now), [
        contains('futur'),
      ]);
      final request = form(
        useDuration: false,
        until: now.add(const Duration(days: 2)),
      ).toRequest();
      expect(request.until, now.add(const Duration(days: 2)));
      expect(request.duration, isNull);
    });

    test('no exit at all is allowed (the dialog warns)', () {
      final f = form(textEnabled: false, countdownEnabled: false);
      expect(lockFormErrors(f, now: now), isEmpty);
      expect(f.toRequest().exitPolicy.allowsExit, isFalse);
    });

    test('parseDurationFields', () {
      expect(
        parseDurationFields('1', '', '30'),
        const Duration(days: 1, minutes: 30),
      );
      expect(parseDurationFields('x', '0', '0'), isNull);
      expect(
        parseDurationFields('999999', '999999', '999999'),
        const Duration(days: 999999, hours: 999999, minutes: 999999),
      );
      expect(parseDurationFields('200000000', '0', '0'), isNull);
    });
  });

  group('parseDomains', () {
    test('splits, normalizes, drops schemes and paths, and dedups', () {
      final parsed = parseDomains(
        'YouTube.com, https://www.reddit.com/r/x\nyoutube.com;;  tiktok.com.',
      );
      expect(parsed.domains, ['youtube.com', 'www.reddit.com', 'tiktok.com']);
      expect(parsed.invalid, isEmpty);
    });

    test('keeps the entries that are not domains', () {
      final parsed = parseDomains('ok.com pas-un-domaine 1.2.3.4');
      expect(parsed.domains, ['ok.com']);
      expect(parsed.invalid, ['pas-un-domaine', '1.2.3.4']);
    });
  });

  group('format', () {
    test('durations', () {
      expect(formatDuration(const Duration(seconds: 45)), '45 s');
      expect(
        formatDuration(const Duration(minutes: 3, seconds: 5)),
        '3 min 05 s',
      );
      expect(formatDuration(const Duration(minutes: 12)), '12 min');
      expect(
        formatDuration(const Duration(hours: 1, minutes: 5)),
        '1 h 05 min',
      );
      expect(formatDuration(const Duration(days: 2, hours: 3)), '2 j 3 h');
      expect(formatDuration(const Duration(seconds: -5)), '0 s');
    });

    test('schedules and exit policies', () {
      expect(scheduleSummary(const AlwaysSchedule()), 'Toujours actif');
      expect(
        scheduleSummary(
          WeeklySchedule({
            Weekday.monday: [TimeRange.parse('22:00', '02:00')],
          }),
        ),
        'lundi 22:00–02:00',
      );
      expect(
        exitPolicySummary(
          ExitPolicy(
            randomTextLength: 200,
            countdown: const Duration(hours: 1),
          ),
        ),
        'défi texte de 200 caractères, puis compte à rebours de 1 h 00 min',
      );
      expect(
        exitPolicySummary(ExitPolicy.none()),
        'Aucune sortie avant la fin du verrou',
      );
    });

    test('every mode has a French label', () {
      for (final mode in EngineMode.values) {
        expect(modeLabel(mode), isNotEmpty);
        expect(modeExplanation(mode), isNotEmpty);
      }
    });
  });
}
