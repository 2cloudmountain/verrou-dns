import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/api/api_client.dart';
import 'package:verroudns_core/verroudns_core.dart';

// Helpers to drive the real app against a real engine: everything waits in
// real time (no fake clock), with a deadline and a French failure message.

/// Pumps until [finder] finds something whose route has finished its
/// transition, or fails after [timeout].
///
/// The route matters on macOS: pages slide in from the right, so a widget is
/// found while still off-screen and a tap right away would miss it.
Future<void> waitFor(
  WidgetTester tester,
  Finder finder, {
  required String what,
  Duration timeout = const Duration(seconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    await tester.pump();
    final found = finder.evaluate();
    if (found.isNotEmpty && !_inMovingRoute(found.first)) return;
    if (DateTime.now().isAfter(deadline)) {
      fail('Pas vu en ${timeout.inSeconds} s : $what\n${screenTexts()}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

/// Whether [element]'s route is still sliding in or out (pushed or popped,
/// or covered or uncovered by another page).
bool _inMovingRoute(Element element) {
  final route = ModalRoute.of(element);
  if (route == null) return false;
  return (route.animation?.isAnimating ?? false) ||
      (route.secondaryAnimation?.isAnimating ?? false);
}

/// Every text on screen, to tell what the app showed instead.
String screenTexts() {
  final texts = <String>[
    for (final element in find.byType(Text).evaluate())
      if ((element.widget as Text).data case final data?)
        if (data.trim().isNotEmpty) data.replaceAll('\n', ' '),
    for (final element in find.byType(EditableText).evaluate())
      '[champ : ${(element.widget as EditableText).controller.text}]',
  ];
  return 'À l’écran : ${texts.join(' | ')}';
}

/// Pumps until [finder] finds nothing, or fails after [timeout].
Future<void> waitGone(
  WidgetTester tester,
  Finder finder, {
  required String what,
  Duration timeout = const Duration(seconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    await tester.pump();
    if (finder.evaluate().isEmpty) return;
    if (DateTime.now().isAfter(deadline)) {
      fail('Toujours là après ${timeout.inSeconds} s : $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

/// Asks the engine until [check] holds for the block named [name] (the
/// engine is the authority: the screen is not enough).
Future<BlockView> waitBlock(
  WidgetTester tester,
  VerrouApi api,
  String name,
  bool Function(BlockView view) check, {
  required String what,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    await tester.pump();
    final view = await findBlock(api, name);
    if (view != null && check(view)) return view;
    if (DateTime.now().isAfter(deadline)) {
      fail('Le moteur n’a pas en ${timeout.inSeconds} s : $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
}

Future<BlockView?> findBlock(VerrouApi api, String name) async {
  for (final view in await api.blocks()) {
    if (view.block.name == name) return view;
  }
  return null;
}

/// Scrolls to [finder] when it is in a scrollable (long dialogs), then taps.
Future<void> tapAndPump(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
}

/// Taps the app bar's back button (`material_ui`'s: `tester.pageBack()`
/// looks for the one of Flutter's own Material).
Future<void> goBack(WidgetTester tester) async {
  await tapAndPump(tester, find.byType(BackButton));
  await tester.pump(const Duration(milliseconds: 500));
}

/// The button whose label is [label] inside the open dialog.
Finder inDialog(String label) =>
    find.descendant(of: find.byType(Dialog), matching: find.text(label));

/// The [ButtonStyleButton] (filled, outlined, text button) around [label].
ButtonStyleButton buttonOf(WidgetTester tester, Finder label) =>
    tester.widget<ButtonStyleButton>(
      find
          .ancestor(
            of: label,
            matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
          )
          .first,
    );

/// The text field labelled [label] (the [index]th one).
Finder field(String label, {int index = 0}) =>
    find.widgetWithText(TextField, label).at(index);

/// Replaces the text of [finder].
///
/// Not `tester.enterText`: the integration binding does not register the
/// test text input, so it only reaches the first input connection. This
/// goes through the field like typing does (formatters, `onChanged`).
///
/// The real platform input stays attached and may send back the field's
/// previous value right after (seen on Windows): check, try again, then
/// drop the focus so nothing overwrites it later.
Future<void> typeIn(WidgetTester tester, Finder finder, String text) async {
  final editable = find.descendant(
    of: finder,
    matching: find.byType(EditableText),
    matchRoot: true,
  );
  for (var attempt = 0; attempt < 5; attempt++) {
    await tester.showKeyboard(finder);
    tester
        .state<EditableTextState>(editable)
        .userUpdateTextEditingValue(
          TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: text.length),
          ),
          SelectionChangedCause.keyboard,
        );
    await tester.pump();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await tester.pump();
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    final value = tester.widget<EditableText>(editable).controller.text;
    if (value == text) return;
  }
  fail('Impossible d’écrire « $text » dans le champ.\n${screenTexts()}');
}

const List<(LogicalKeyboardKey, String)> _letters = [
  (LogicalKeyboardKey.keyA, 'a'),
  (LogicalKeyboardKey.keyB, 'b'),
  (LogicalKeyboardKey.keyC, 'c'),
  (LogicalKeyboardKey.keyD, 'd'),
  (LogicalKeyboardKey.keyE, 'e'),
];

/// Presses [count] letter keys, [gap] apart (a human types ≥ 80 ms per
/// character on average; zero is a robot).
Future<void> pressLetters(
  WidgetTester tester,
  int count, {
  Duration gap = Duration.zero,
}) async {
  for (var i = 0; i < count; i++) {
    final (key, character) = _letters[i % _letters.length];
    await tester.sendKeyDownEvent(key, character: character);
    await tester.sendKeyUpEvent(key);
    if (gap > Duration.zero) await Future<void>.delayed(gap);
  }
  await tester.pump();
}

/// Presses [key] while [modifier] is held.
Future<void> pressWith(
  WidgetTester tester,
  LogicalKeyboardKey modifier,
  LogicalKeyboardKey key,
) async {
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(modifier);
  await tester.pump();
}
