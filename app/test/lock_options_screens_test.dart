import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/state/notifications.dart';
import 'package:verroudns_app/src/ui/block_editor_page.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_app/src/ui/lock_dialogs.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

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

void main() {
  late FakeApi api;
  late FakeEvents events;

  setUp(() {
    api = FakeApi();
    events = FakeEvents();
  });

  Future<void> open(WidgetTester tester, BlockView block) async {
    api.currentBlocks = [block];
    await pumpPage(
      tester,
      BlockEditorPage(initial: block),
      api: api,
      events: events,
    );
  }

  group('lock dialog', () {
    testWidgets('mode A with a freeze and a third party password', (
      tester,
    ) async {
      await open(tester, view(testBlock(schedule: mornings)));

      await tapVisible(tester, find.byKey(const ValueKey('lock-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pendant les créneaux'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('lock-dialog-timeline')), findsOne);
      await tapVisible(tester, find.byKey(const ValueKey('freeze-30')));
      await tester.pump();
      await tapVisible(tester, find.byKey(const ValueKey('lock-password')));
      await tester.pump();
      await tester.enterText(
        find.byKey(const ValueKey('lock-password-1')),
        'correct horse',
      );
      await tester.enterText(
        find.byKey(const ValueKey('lock-password-2')),
        'correct horsX',
      );
      await tester.pump();
      expect(
        find.text('Les deux mots de passe ne sont pas identiques.'),
        findsOne,
      );
      await tester.enterText(
        find.byKey(const ValueKey('lock-password-2')),
        'correct horse',
      );
      await tester.pump();
      await tapVisible(tester, find.text('J’ai compris'));
      await tester.pump();
      await tapVisible(
        tester,
        find.widgetWithText(FilledButton, 'Verrouiller'),
      );
      await tester.pumpAndSettle();

      final request = api.locked!;
      expect(request.mode, LockMode.duringSlots);
      expect(request.freezeBefore, const Duration(minutes: 30));
      expect(request.password, 'correct horse');
      expect(request.until, isNull);
      expect(request.duration, isNull);
    });

    testWidgets('mode A on an always active block is refused early', (
      tester,
    ) async {
      await open(tester, view(testBlock()));

      await tapVisible(tester, find.byKey(const ValueKey('lock-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pendant les créneaux'));
      await tester.pumpAndSettle();
      await tapVisible(tester, find.text('J’ai compris'));
      await tester.pump();

      final lock = find.widgetWithText(FilledButton, 'Verrouiller');
      expect(tester.widget<FilledButton>(lock).onPressed, isNull);
    });

    testWidgets('a disabled block can only get a scheduled lock', (
      tester,
    ) async {
      await open(tester, view(testBlock(enabled: false)));

      await tapVisible(tester, find.byKey(const ValueKey('lock-button')));
      await tester.pumpAndSettle();

      final startLater = tester.widget<CheckboxListTile>(
        find.byKey(const ValueKey('lock-start-later')),
      );
      expect(startLater.value, isTrue);
      expect(startLater.onChanged, isNull);
      expect(find.widgetWithText(FilledButton, 'Programmer'), findsOne);
    });
  });

  group('lock dialog, terms', () {
    final button = find.widgetWithText(FilledButton, 'Verrouiller');
    final understood = find.text('J’ai compris');

    testWidgets('the end follows the time while the dialog is open', (
      tester,
    ) async {
      var now = engineNow;
      await pumpPage(
        tester,
        LockDialog(blockName: 'x', now: () => now, hasTrustedTime: true),
        api: api,
        events: events,
      );
      const length = kVerrouDev ? Duration(minutes: 5) : Duration(hours: 1);
      now = engineNow.add(const Duration(minutes: 30));
      await tester.pump(const Duration(seconds: 1));
      expect(
        find.text('Fin du verrou : ${formatDateTime(now.add(length))}.'),
        findsOne,
      );
    });

    testWidgets('« J’ai compris » is asked again when the terms change', (
      tester,
    ) async {
      await pumpPage(
        tester,
        LockDialog(blockName: 'x', now: () => engineNow, hasTrustedTime: true),
        api: api,
        events: events,
      );
      await tapVisible(tester, understood);
      await tester.pump();
      expect(tester.widget<FilledButton>(button).onPressed, isNotNull);
      await tester.enterText(
        find.widgetWithText(TextField, 'Minutes').first,
        '7',
      );
      await tester.pump();
      expect(tester.widget<FilledButton>(button).onPressed, isNull);
      await tapVisible(tester, understood);
      await tester.pump();
      expect(tester.widget<FilledButton>(button).onPressed, isNotNull);
    });

    testWidgets('pushing back the end of a lock without exit says so', (
      tester,
    ) async {
      final block = testBlock(
        lock: lockUntil(
          engineNow.add(const Duration(hours: 1)),
          exitPolicy: ExitPolicy.none(),
        ),
      );
      await open(tester, view(block));
      await tapVisible(tester, find.text('Repousser la fin…'));
      await tester.pumpAndSettle();
      expect(find.textContaining('rien ne lèvera ce verrou'), findsOne);
    });

    testWidgets('the dialogs fit in the smallest window, text x2', (
      tester,
    ) async {
      await open(tester, view(testBlock(schedule: mornings)));
      tester.view.physicalSize = const Size(640, 480);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(BlockEditorPage));
      for (final show in <void Function()>[
        () => showFreezeDialog(context, current: Duration.zero, inForce: true),
        () => showExtendLockDialog(
          context,
          currentEnd: engineNow,
          allowsExit: false,
        ),
        () => showExitPasswordDialog(context),
      ]) {
        show();
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOne);
        expect(tester.takeException(), isNull);
        Navigator.of(context).pop();
        await tester.pumpAndSettle();
      }
    });
  });

  group('suspended lock during the time ranges', () {
    BlockView suspended() => view(
      testBlock(schedule: mornings, lock: lockDuringSlots()),
      lockInForce: false,
      lockPhaseChangeAt: DateTime.utc(2026, 12, 14, 8),
    );

    testWidgets('the block can be changed, and the lock removed', (
      tester,
    ) async {
      await open(tester, suspended());

      expect(find.text('Verrou suspendu'), findsOne);
      expect(find.byKey(const ValueKey('block-timeline')), findsOne);
      // Removing a domain is allowed while suspended.
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('domain-ytimg.com')),
          matching: find.byTooltip('Retirer'),
        ),
      );
      await tester.pump();
      final save = find.byKey(const ValueKey('block-save'));
      expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
      // No exit while suspended: removing is enough.
      expect(find.byKey(const ValueKey('exit-button')), findsNothing);

      await tapVisible(
        tester,
        find.byKey(const ValueKey('remove-lock-button')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Retirer le verrou'));
      await tester.pumpAndSettle();

      expect(api.calls, contains('removeLock youtube'));
      expect(find.text('Verrou retiré.'), findsOne);
    });

    testWidgets('in force: hardening only, no removal', (tester) async {
      await open(
        tester,
        view(
          testBlock(schedule: mornings, lock: lockDuringSlots()),
          lockInForce: true,
        ),
      );

      expect(find.text('Verrouillé'), findsOne);
      expect(find.byKey(const ValueKey('remove-lock-button')), findsNothing);
      expect(find.byKey(const ValueKey('exit-button')), findsOne);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('domain-ytimg.com')),
          matching: find.byTooltip('Retirer'),
        ),
        findsNothing,
      );
      final enabled = find.byKey(const ValueKey('block-enabled'));
      expect(tester.widget<SwitchListTile>(enabled).onChanged, isNull);
    });

    testWidgets('the freeze can be lengthened while in force', (tester) async {
      await open(
        tester,
        view(
          testBlock(
            schedule: mornings,
            lock: lockDuringSlots(freeze: const Duration(minutes: 30)),
          ),
          lockInForce: true,
        ),
      );

      await tapVisible(tester, find.byKey(const ValueKey('freeze-button')));
      await tester.pumpAndSettle();
      final shorter = tester.widget<ChoiceChip>(
        find.byKey(const ValueKey('freeze-change-0')),
      );
      expect(shorter.onSelected, isNull);
      await tester.tap(find.byKey(const ValueKey('freeze-change-60')));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Changer le gel'));
      await tester.pumpAndSettle();

      expect(api.extended?.freezeBefore, const Duration(hours: 1));
    });
  });

  group('scheduled starts', () {
    testWidgets('a scheduled lock is shown and can be cancelled', (
      tester,
    ) async {
      final startsAt = engineNow.add(const Duration(hours: 2));
      await open(
        tester,
        view(
          testBlock().withPendingLock(
            PendingLock(
              startsAt: startsAt,
              lock: lockUntil(startsAt.add(const Duration(hours: 1))),
            ),
          ),
        ),
      );

      expect(find.text('Verrou programmé'), findsOne);
      await tapVisible(
        tester,
        find.byKey(const ValueKey('cancel-pending-lock-button')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Annuler le verrou'));
      await tester.pumpAndSettle();

      expect(api.calls, contains('removeLock youtube'));
    });

    testWidgets('a disabled block shows its scheduled start, which can be '
        'cancelled', (tester) async {
      final at = engineNow.add(const Duration(hours: 3));
      await open(
        tester,
        view(testBlock(enabled: false).copyWith(enableAt: at)),
      );

      expect(find.textContaining('Démarrage programmé :'), findsOne);
      await tapVisible(tester, find.byKey(const ValueKey('enable-at-clear')));
      await tester.pump();
      await tapVisible(tester, find.byKey(const ValueKey('block-save')));
      await tester.pumpAndSettle();

      expect(api.updated?.clearEnableAt, isTrue);
    });
  });

  group('exit with the password', () {
    testWidgets('the password is asked, then sent with the exit', (
      tester,
    ) async {
      api.exitAnswer = const ExitLockLifted();
      await open(
        tester,
        view(
          testBlock(
            lock: lockUntil(
              engineNow.add(const Duration(hours: 2)),
              exitPolicy: ExitPolicy.none().withPassword(
                ExitPassword.redactedMarker(),
              ),
            ),
          ),
        ),
      );

      expect(find.textContaining('mot de passe du tiers'), findsWidgets);
      await tapVisible(tester, find.byKey(const ValueKey('exit-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Commencer'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('exit-password')),
        'correct horse',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('exit-password-submit')));
      await tester.pumpAndSettle();

      expect(api.calls, contains('startExit youtube'));
      expect(api.exitPassword, 'correct horse');
      expect(find.text('Verrou levé.'), findsOne);
    });
  });

  group('notifications', () {
    testWidgets('a change within the lead is shown on every screen, once', (
      tester,
    ) async {
      final at = engineNow.add(const Duration(minutes: 10));
      api.currentBlocks = [
        view(
          testBlock(schedule: mornings, lock: lockDuringSlots()),
          lockInForce: false,
          upcoming: [UpcomingTransition(TransitionKind.lockEngages, at)],
        ),
      ];
      await pumpApp(tester, api: api, events: events);
      await tester.pumpAndSettle();

      expect(find.textContaining('le verrou entre en vigueur'), findsOne);
      await goTo(tester, 'Blocs');
      expect(find.textContaining('le verrou entre en vigueur'), findsOne);
      // The block editor is a route of its own: the warning stays on top.
      await tester.tap(find.text(api.currentBlocks.single.block.name));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('block-timeline')), findsOne);
      expect(find.textContaining('le verrou entre en vigueur'), findsOne);
      await tester.tap(find.widgetWithText(TextButton, 'OK'));
      await tester.pump();
      expect(find.textContaining('le verrou entre en vigueur'), findsNothing);
    });

    testWidgets('the time left goes down', (tester) async {
      var elapsed = Duration.zero;
      api.currentBlocks = [
        view(
          testBlock(),
          upcoming: [
            UpcomingTransition(
              TransitionKind.lockEngages,
              engineNow.add(const Duration(minutes: 15)),
            ),
          ],
        ),
      ];
      await pumpApp(tester, api: api, events: events, monotonic: () => elapsed);
      await tester.pumpAndSettle();
      expect(find.textContaining('dans 15 min'), findsOne);
      elapsed = const Duration(minutes: 13);
      await tester.pump(const Duration(seconds: 1));
      expect(find.textContaining('dans 2 min'), findsOne);
    });

    testWidgets('the settings choose the lead and the kinds', (tester) async {
      final store = MemoryNotificationSettingsStore();
      await pumpApp(
        tester,
        api: api,
        events: events,
        notificationSettings: store,
      );
      await goTo(tester, 'Réglages');

      await tapVisible(
        tester,
        find.byKey(const ValueKey('notification-lead-60')),
      );
      await tester.pump();
      await tapVisible(
        tester,
        find.byKey(const ValueKey('notification-kind-lockSuspends')),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('notification-lead-60')), findsOne);
      final chip = tester.widget<ChoiceChip>(
        find.byKey(const ValueKey('notification-lead-60')),
      );
      expect(chip.selected, isTrue);
      final kind = tester.widget<CheckboxListTile>(
        find.byKey(const ValueKey('notification-kind-lockSuspends')),
      );
      expect(kind.value, isFalse);
      expect(store.settings.lead, const Duration(hours: 1));
      expect(
        store.settings.kinds,
        isNot(contains(TransitionKind.lockSuspends)),
      );
    });
  });
}
