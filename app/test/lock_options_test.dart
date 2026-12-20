import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:verroudns_app/src/state/notifications.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_app/src/ui/lock_form.dart';
import 'package:verroudns_app/src/ui/week_timeline.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

LockForm form({
  LockMode mode = LockMode.until,
  bool useDuration = true,
  Duration? duration = const Duration(hours: 1),
  DateTime? until,
  Duration freeze = Duration.zero,
  bool startLater = false,
  DateTime? startsAt,
  bool textEnabled = false,
  bool countdownEnabled = true,
  bool passwordEnabled = false,
  String password = '',
  String? confirmation,
}) => LockForm(
  mode: mode,
  useDuration: useDuration,
  duration: duration,
  until: until,
  freezeBefore: freeze,
  startLater: startLater,
  startsAt: startsAt,
  textEnabled: textEnabled,
  textLength: 200,
  countdownEnabled: countdownEnabled,
  countdownMinutes: 15,
  passwordEnabled: passwordEnabled,
  password: password,
  passwordConfirmation: confirmation ?? password,
);

final mornings = WeeklySchedule({
  for (final day in [
    Weekday.monday,
    Weekday.tuesday,
    Weekday.wednesday,
    Weekday.thursday,
    Weekday.friday,
  ])
    day: [TimeRange.parse('09:00', '12:00')],
});

const LockLimits release = LockLimits.release;

void main() {
  group('lock form', () {
    test('mode A sends no end, the freeze, and the password', () {
      final f = form(
        mode: LockMode.duringSlots,
        freeze: const Duration(minutes: 30),
        passwordEnabled: true,
        password: 'correct horse',
      );
      expect(lockFormErrors(f, now: engineNow, schedule: mornings), isEmpty);
      final request = f.toRequest();
      expect(request.mode, LockMode.duringSlots);
      expect(request.until, isNull);
      expect(request.duration, isNull);
      expect(request.freezeBefore, const Duration(minutes: 30));
      expect(request.password, 'correct horse');
      expect(request.exitPolicy.password, isNull);
      expect(f.endAt(engineNow), isNull);
      expect(f.exitPolicyPreview.password, isNotNull);
    });

    test('mode A on an always active block is refused (never suspended)', () {
      final errors = lockFormErrors(
        form(mode: LockMode.duringSlots),
        now: engineNow,
        schedule: const AlwaysSchedule(),
      );
      expect(errors, isNotEmpty);
    });

    test('mode A where the freeze covers all the free time is refused', () {
      final errors = lockFormErrors(
        form(mode: LockMode.duringSlots, freeze: const Duration(hours: 24)),
        now: engineNow,
        schedule: WeeklySchedule({
          for (final day in Weekday.values)
            day: [TimeRange.parse('09:00', '12:00')],
        }),
      );
      expect(errors, isNotEmpty);
    });

    test('mode B never sends a freeze', () {
      final f = form(freeze: const Duration(hours: 1));
      expect(f.toRequest().freezeBefore, Duration.zero);
      expect(lockFormErrors(f, now: engineNow, schedule: mornings), isEmpty);
    });

    test('a scheduled lock counts its duration from its start', () {
      final start = engineNow.add(const Duration(days: 1));
      final f = form(startLater: true, startsAt: start);
      expect(f.endAt(engineNow), start.add(const Duration(hours: 1)));
      expect(f.toRequest().startsAt, start);
      expect(f.toRequest().duration, const Duration(hours: 1));
    });

    test('a scheduled lock needs a start in the future', () {
      expect(lockFormErrors(form(startLater: true), now: engineNow), [
        'Choisissez la date et l’heure de début.',
      ]);
      expect(
        lockFormErrors(
          form(
            startLater: true,
            startsAt: engineNow.subtract(const Duration(minutes: 1)),
          ),
          now: engineNow,
        ),
        contains('Le début du verrou programmé doit être dans le futur.'),
      );
    });

    test('in development builds, a scheduled lock starts within 10 min', () {
      expect(
        lockFormErrors(
          form(
            duration: const Duration(minutes: 5),
            startLater: true,
            startsAt: engineNow.add(const Duration(hours: 1)),
          ),
          now: engineNow,
          limits: LockLimits.dev,
        ),
        isNotEmpty,
      );
    });

    test('the password is typed twice and long enough', () {
      expect(
        lockFormErrors(
          form(
            passwordEnabled: true,
            password: 'abcdefgh',
            confirmation: 'abcdefgX',
          ),
          now: engineNow,
        ),
        ['Les deux mots de passe ne sont pas identiques.'],
      );
      expect(
        lockFormErrors(
          form(passwordEnabled: true, password: 'short'),
          now: engineNow,
        ),
        isNotEmpty,
      );
      // A password alone is an exit.
      final alone = form(
        countdownEnabled: false,
        passwordEnabled: true,
        password: 'abcdefgh',
      );
      expect(lockFormErrors(alone, now: engineNow), isEmpty);
      expect(alone.exitPolicyPreview.allowsExit, isTrue);
    });

    test('the request never prints the password', () {
      final request = form(
        passwordEnabled: true,
        password: 'abcdefgh',
      ).toRequest();
      expect('$request', isNot(contains('abcdefgh')));
    });
  });

  group('week timeline', () {
    test('the time ranges, and the freeze before them', () {
      final lock = lockDuringSlots(freeze: const Duration(minutes: 30));
      final rows = weekTimelineRows(
        mornings,
        locked: lockedCoverage(lock, mornings),
      );
      expect(rows[0], const [
        TimelineSegment(TimelineKind.frozen, 510, 540),
        TimelineSegment(TimelineKind.blocking, 540, 720),
      ]);
      expect(rows[5], isEmpty);
      expect(
        weekTimelineDescription(rows).first,
        'lundi : gelé 08:30–09:00, bloqué 09:00–12:00',
      );
      expect(weekTimelineDescription(rows)[6], 'dimanche : libre');
    });

    test('a freeze of a day covers the day before, across midnight', () {
      final schedule = WeeklySchedule({
        Weekday.monday: [TimeRange.parse('09:00', '12:00')],
      });
      final rows = weekTimelineRows(
        schedule,
        locked: lockedCoverage(
          lockDuringSlots(freeze: const Duration(hours: 24)),
          schedule,
        ),
      );
      // Sunday 09:00 to midnight, then Monday until the range.
      expect(rows[6], const [TimelineSegment(TimelineKind.frozen, 540, 1440)]);
      expect(rows[0], const [
        TimelineSegment(TimelineKind.frozen, 0, 540),
        TimelineSegment(TimelineKind.blocking, 540, 720),
      ]);
    });

    test('a range across midnight is split on both days', () {
      final rows = weekTimelineRows(
        WeeklySchedule({
          Weekday.sunday: [TimeRange.parse('22:00', '02:00')],
        }),
      );
      expect(rows[6], const [
        TimelineSegment(TimelineKind.blocking, 1320, 1440),
      ]);
      expect(rows[0], const [TimelineSegment(TimelineKind.blocking, 0, 120)]);
    });

    test('always active: every day blocked', () {
      final rows = weekTimelineRows(const AlwaysSchedule());
      expect(rows.every((r) => r.length == 1 && r.single.end == 1440), isTrue);
    });
  });

  group('notifications', () {
    final engages = engineNow.add(const Duration(minutes: 10));
    final ends = engineNow.add(const Duration(hours: 3));
    final blocks = [
      view(
        testBlock(lock: lockDuringSlots(), schedule: mornings),
        lockInForce: false,
        upcoming: [
          UpcomingTransition(TransitionKind.lockEngages, engages),
          UpcomingTransition(TransitionKind.lockEnds, ends),
        ],
      ),
    ];

    test('only the changes within the lead, of the chosen kinds', () {
      final due = dueNotifications(
        blocks,
        now: engineNow,
        settings: const NotificationSettings(),
      );
      expect(due.map((n) => n.kind), [TransitionKind.lockEngages]);
      expect(due.single.blockName, 'YouTube');

      expect(
        dueNotifications(
          blocks,
          now: engineNow,
          settings: const NotificationSettings(lead: Duration(hours: 4)),
        ).map((n) => n.kind),
        [TransitionKind.lockEngages, TransitionKind.lockEnds],
      );
      expect(
        dueNotifications(
          blocks,
          now: engineNow,
          settings: const NotificationSettings(
            kinds: {TransitionKind.lockEnds},
          ),
        ),
        isEmpty,
      );
      expect(
        dueNotifications(
          blocks,
          now: engineNow,
          settings: const NotificationSettings(enabled: false),
        ),
        isEmpty,
      );
    });

    test('a change already passed is not shown', () {
      expect(
        dueNotifications(
          blocks,
          now: engages,
          settings: const NotificationSettings(),
        ),
        isEmpty,
      );
    });

    test('the message says what and when', () {
      final n = dueNotifications(
        blocks,
        now: engineNow,
        settings: const NotificationSettings(),
      ).single;
      expect(
        notificationMessage(n, engineNow),
        '« YouTube » : le verrou entre en vigueur à ${formatTime(engages)} '
        '(dans 10 min). Plus que ce temps pour modifier le bloc.',
      );
      expect(trayNotice(n), contains('entre en vigueur'));
    });

    test('settings: JSON round trip, unknown values ignored', () {
      const settings = NotificationSettings(
        enabled: false,
        lead: Duration(minutes: 30),
        kinds: {TransitionKind.lockEnds, TransitionKind.countdownEnds},
      );
      expect(
        NotificationSettings.fromJson(
          jsonDecode(jsonEncode(settings.toJson())),
        ),
        settings,
      );
      expect(
        NotificationSettings.fromJson(const {
          'enabled': 'yes',
          'leadMinutes': -3,
          'kinds': ['lockEnds', 'future', 42],
        }),
        const NotificationSettings(kinds: {TransitionKind.lockEnds}),
      );
      expect(NotificationSettings.fromJson(null), const NotificationSettings());
    });

    test(
      'settings file: kept in the user folder, defaults when unreadable',
      () {
        final dir = Directory.systemTemp.createTempSync('verrou-settings');
        addTearDown(() => dir.deleteSync(recursive: true));
        final store = FileNotificationSettingsStore(
          '${dir.path}/sub/app-settings.json',
        );
        expect(store.load(), const NotificationSettings());
        const changed = NotificationSettings(lead: Duration(hours: 1));
        store.save(changed);
        expect(store.load(), changed);
        File(store.path).writeAsStringSync('{not json');
        expect(store.load(), const NotificationSettings());
      },
    );

    test('settings file location per system', () {
      expect(
        FileNotificationSettingsStore.forPlatform(
          operatingSystem: 'macos',
          environment: {'HOME': '/Users/me'},
        )!.path,
        startsWith('/Users/me/Library/Application Support/VerrouDNS'),
      );
      expect(
        FileNotificationSettingsStore.forPlatform(
          operatingSystem: 'windows',
          environment: {'APPDATA': r'C:\Users\me\AppData\Roaming'},
        )!.path,
        startsWith(r'C:\Users\me\AppData\Roaming\VerrouDNS'),
      );
      expect(
        FileNotificationSettingsStore.forPlatform(
          operatingSystem: 'windows',
          environment: const {},
        ),
        isNull,
      );
    });

    test('freeze labels', () {
      expect(freezeLabel(Duration.zero), 'Aucun');
      expect(freezeLabel(const Duration(minutes: 30)), '30 min');
      expect(freezeLabel(const Duration(hours: 1)), '1 h');
      expect(freezeLabel(const Duration(hours: 24)), 'La veille (24 h avant)');
    });
  });
}
