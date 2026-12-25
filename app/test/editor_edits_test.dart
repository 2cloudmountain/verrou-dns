import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/ui/block_editor_page.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

/// What the editor keeps, sends and warns about.
void main() {
  late FakeApi api;
  late FakeEvents events;

  setUp(() {
    api = FakeApi();
    events = FakeEvents();
  });

  final mondays = WeeklySchedule({
    Weekday.monday: [TimeRange.parse('08:00', '12:00')],
  });

  final save = find.byKey(const ValueKey('block-save'));
  final name = find.byKey(const ValueKey('block-name'));
  final domainInput = find.byKey(const ValueKey('domain-input'));
  final enabled = find.byKey(const ValueKey('block-enabled'));

  bool canSave(WidgetTester tester) =>
      tester.widget<FilledButton>(save).onPressed != null;

  Future<void> open(WidgetTester tester, BlockView block) async {
    api.currentBlocks = [block];
    await pumpPage(
      tester,
      BlockEditorPage(initial: block),
      api: api,
      events: events,
    );
  }

  /// The engine (or another client) changes the block meanwhile.
  Future<void> engineChanges(WidgetTester tester, BlockView block) async {
    api.currentBlocks = [block];
    events.emit(StateChanged(engineStatus()));
    await tester.pumpAndSettle();
  }

  Future<void> rename(WidgetTester tester, String text) async {
    await tester.enterText(name, text);
    await tester.pump();
    await tapVisible(tester, save);
    await tester.pumpAndSettle();
  }

  group('a change of the engine while the editor is open', () {
    testWidgets('a block enabled by itself is not disabled by a new name', (
      tester,
    ) async {
      final block = testBlock(enabled: false)
          .copyWith(enableAt: engineNow.add(const Duration(minutes: 5)));
      await open(tester, view(block, active: false));

      await engineChanges(
        tester,
        view(
          testBlock(schedule: mondays, lock: lockDuringSlots()),
          lockInForce: false,
        ),
      );

      expect(tester.widget<SwitchListTile>(enabled).value, isTrue);
      expect(canSave(tester), isFalse, reason: 'nothing was edited');
      await rename(tester, 'YT');
      expect(api.updated!.toJson(), {'name': 'YT'});
    });

    testWidgets('a domain added elsewhere stays, with the edits', (
      tester,
    ) async {
      await open(tester, view(testBlock()));
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('domain-ytimg.com')),
          matching: find.byTooltip('Retirer'),
        ),
      );
      await tester.enterText(name, 'YT');
      await tester.pump();

      await engineChanges(
        tester,
        view(
          testBlock(
            name: 'Autre',
            domains: ['youtube.com', 'ytimg.com', 'youtu.be'],
          ),
        ),
      );

      expect(find.byKey(const ValueKey('domain-youtu.be')), findsOneWidget);
      expect(find.byKey(const ValueKey('domain-ytimg.com')), findsNothing);
      await tapVisible(tester, save);
      await tester.pumpAndSettle();
      expect(api.updated!.toJson(), {
        'name': 'YT',
        'removeDomains': ['ytimg.com'],
      });
    });

    testWidgets('disabling a suspended block says that its lock goes', (
      tester,
    ) async {
      await open(
        tester,
        view(
          testBlock(schedule: mondays, lock: lockDuringSlots()),
          lockInForce: false,
        ),
      );
      await tester.tap(enabled);
      await tester.pump();
      expect(find.textContaining('retirera son verrou'), findsOneWidget);
    });
  });

  group('a domain typed but not added', () {
    testWidgets('is not dropped by the save', (tester) async {
      await pumpPage(
        tester,
        const BlockEditorPage.create(),
        api: api,
        events: events,
      );
      expect(find.textContaining('ne bloquera rien'), findsOneWidget);
      await tester.enterText(name, 'Reddit');
      await tester.enterText(domainInput, 'reddit.com');
      await tester.pump();

      expect(find.textContaining('saisi mais pas ajouté'), findsOneWidget);
      expect(canSave(tester), isFalse);

      await tester.tap(find.text('Ajouter'));
      await tester.pump();
      await tapVisible(tester, save);
      await tester.pumpAndSettle();
      expect(api.created!.domains, ['reddit.com']);
    });

    testWidgets('survives a scroll, and blocks the lock', (tester) async {
      await open(tester, view(testBlock()));
      tester.view.physicalSize = const Size(1100, 500);
      await tester.pumpAndSettle();
      await tester.enterText(domainInput, 'reddit.com');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();

      final list = find.byType(Scrollable).first;
      await tester.drag(list, const Offset(0, -3000));
      await tester.pumpAndSettle();
      expect(domainInput, findsNothing);
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('lock-button')))
            .onPressed,
        isNull,
      );
      await tester.drag(list, const Offset(0, 3000));
      await tester.pumpAndSettle();
      expect(find.text('reddit.com'), findsOneWidget);
    });
  });

  group('back', () {
    Future<void> openFromList(WidgetTester tester) async {
      api.currentBlocks = [view(testBlock())];
      await pumpApp(tester, api: api, events: events);
      await goTo(tester, 'Blocs');
      await tester.tap(find.text('YouTube'));
      await tester.pumpAndSettle();
    }

    testWidgets('asks before losing edits', (tester) async {
      await openFromList(tester);
      await tester.enterText(name, 'ZZZ');
      await tester.pump();

      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Annuler'));
      await tester.pumpAndSettle();
      expect(find.text('ZZZ'), findsOneWidget);

      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Quitter'));
      await tester.pumpAndSettle();
      expect(find.byType(BlockEditorPage), findsNothing);
      expect(api.updated, isNull);
    });

    testWidgets('leaves at once without edits', (tester) async {
      await openFromList(tester);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.byType(BlockEditorPage), findsNothing);
    });

    testWidgets('a deletion leaves too, whatever was edited', (tester) async {
      await openFromList(tester);
      await tester.enterText(name, 'ZZZ');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.delete_outline));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Supprimer'));
      await tester.pumpAndSettle();
      expect(api.calls, contains('deleteBlock youtube'));
      expect(find.byType(BlockEditorPage), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
    });
  });

  testWidgets('« Toujours bloqué » and back keeps the time ranges', (
    tester,
  ) async {
    await open(tester, view(testBlock(schedule: mondays)));
    await tapVisible(tester, find.text('Toujours bloqué'));
    await tester.pump();
    expect(canSave(tester), isTrue);
    await tapVisible(tester, find.text('Selon un planning'));
    await tester.pump();
    expect(canSave(tester), isFalse);
  });
}
