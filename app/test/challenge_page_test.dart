import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/ui/challenge_page.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  late FakeApi api;
  late FakeEvents events;

  setUp(() {
    api = FakeApi();
    events = FakeEvents();
  });

  Future<void> open(WidgetTester tester, {int length = 5}) => pumpPage(
    tester,
    ChallengePage(
      title: 'Sortie de secours',
      explanation: 'Bloc « YouTube »',
      challenge: challengeImage(length: length),
    ),
    api: api,
    events: events,
  );

  Future<void> type(WidgetTester tester, String text) async {
    for (final character in text.split('')) {
      final key = LogicalKeyboardKey.findKeyByKeyId(
        character.toLowerCase().codeUnitAt(0),
      )!;
      await tester.sendKeyDownEvent(key, character: character);
      await tester.sendKeyUpEvent(key);
    }
    await tester.pump();
  }

  testWidgets('shows the image and sends each character over the WebSocket', (
    tester,
  ) async {
    await open(tester);
    expect(find.byType(Image), findsOneWidget);

    await type(tester, 'aB3');

    expect(events.sentKeys, 'aB3');
    expect(events.sent.every((c) => c.sessionId == 's1'), isTrue);
    expect(find.textContaining('3 / 5'), findsOneWidget);
  });

  testWidgets('backspace is sent and removes the last character', (
    tester,
  ) async {
    await open(tester);
    await type(tester, 'ab');
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();

    expect(events.sentTypes.last, 'challenge.backspace');
    expect(find.textContaining('1 / 5'), findsOneWidget);
  });

  testWidgets('a held backspace deletes once: no burst of events', (
    tester,
  ) async {
    await open(tester);
    await type(tester, 'abc');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.backspace);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.backspace);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.backspace);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.backspace);
    await tester.pump();

    expect(
      events.sentTypes.where((t) => t == 'challenge.backspace'),
      hasLength(1),
    );
    expect(find.textContaining('2 / 5'), findsOneWidget);
  });

  for (final (name, modifier) in [
    ('Ctrl+V', LogicalKeyboardKey.controlLeft),
    ('Cmd+V', LogicalKeyboardKey.metaLeft),
  ]) {
    testWidgets('$name is intercepted: a paste event, nothing typed', (
      tester,
    ) async {
      await open(tester);
      await type(tester, 'ab');
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV, character: 'v');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(modifier);
      await tester.pump();

      expect(events.sentTypes.last, 'challenge.paste');
      expect(events.sentKeys, 'ab');
      expect(find.textContaining('Collage intercepté'), findsOneWidget);
      expect(find.textContaining('0 / 5'), findsOneWidget);
    });
  }

  testWidgets('Shift+Insert is intercepted too', (tester) async {
    await open(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.insert);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();

    expect(events.sentTypes, ['challenge.paste']);
  });

  testWidgets('other shortcuts, held keys and spaces send nothing', (
    tester,
  ) async {
    await open(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA, character: 'a');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyX, character: 'x');
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyX, character: 'x');
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyX, character: 'x');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyX);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();

    expect(events.sentKeys, 'x');
  });

  testWidgets('no more characters than the text, then Enter submits', (
    tester,
  ) async {
    await open(tester, length: 3);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(events.sentTypes, isEmpty);
    expect(find.textContaining('Il manque 3'), findsOneWidget);

    await type(tester, 'abcd');
    expect(events.sentKeys, 'abc');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(events.sentTypes.last, 'challenge.submit');
  });

  testWidgets('a reset of the engine shows the new image and clears the '
      'field', (tester) async {
    await open(tester);
    await type(tester, 'abc');

    events.emit(
      ChallengeResetEvent(
        reason: ChallengeResetReason.typedTooFast,
        challenge: challengeImage(generation: 2),
      ),
    );
    await tester.pump();

    expect(find.textContaining('Frappe trop rapide'), findsOneWidget);
    expect(find.textContaining('0 / 5'), findsOneWidget);
    final image = tester.widget<Image>(find.byType(Image));
    expect(image.key, const ValueKey(2));
  });

  testWidgets('events of another session are ignored', (tester) async {
    await open(tester);
    await type(tester, 'abc');
    events.emit(
      ChallengeResetEvent(
        reason: ChallengeResetReason.wrongText,
        challenge: challengeImage(sessionId: 'other'),
      ),
    );
    await tester.pump();

    expect(find.textContaining('3 / 5'), findsOneWidget);
  });

  testWidgets('a passed challenge says what it did', (tester) async {
    await open(tester);
    events.emit(
      const ChallengePassedEvent(
        sessionId: 's1',
        result: ChallengeResult.lockLifted,
      ),
    );
    await tester.pump();

    expect(find.textContaining('le verrou est levé'), findsOneWidget);
    expect(find.text('Fermer'), findsOneWidget);
  });

  testWidgets('without the WebSocket nothing is echoed', (tester) async {
    await open(tester);
    events.disconnect();
    await tester.pump();
    await type(tester, 'ab');

    expect(events.sent, isEmpty);
    expect(find.textContaining('Connexion au moteur perdue'), findsOneWidget);
  });

  testWidgets('« Abandonner » asks before losing what is typed', (
    tester,
  ) async {
    await open(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA, character: 'a');
    await tester.pump();
    await tester.tap(find.text('Abandonner'));
    await tester.pumpAndSettle();
    expect(find.text('Abandonner le défi ?'), findsOneWidget);
    await tester.tap(find.text('Annuler'));
    await tester.pumpAndSettle();
    expect(find.byType(ChallengePage), findsOneWidget);
  });

  testWidgets('a right click opens no menu', (tester) async {
    await open(tester);
    await tester.tap(find.textContaining('/ 5'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();

    expect(find.text('Coller'), findsNothing);
    expect(find.byType(AdaptiveTextSelectionToolbar), findsNothing);
  });
}
