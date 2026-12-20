import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// The typing field of a text challenge (PLAN §3.4.1).
///
/// Not a `TextField`: it reads the keyboard directly, so there is no input
/// method, no autocorrection, no suggestions, no selection, no clipboard and
/// no context menu. Pasting is intercepted and reported:
/// - Ctrl+V, Cmd+V, Shift+Insert: [onPaste];
/// - the context menu: there is none (a right click does nothing);
/// - drag and drop: the field is not a drop target.
///
/// Each character goes to [onCharacter] (one key press, one character; held
/// keys do not repeat, backspace included, so they cannot look like a paste
/// or a robot).
class ChallengeInput extends StatelessWidget {
  const ChallengeInput({
    required this.typed,
    required this.length,
    required this.onCharacter,
    required this.onBackspace,
    required this.onPaste,
    required this.onSubmit,
    required this.focusNode,
    this.enabled = true,
    super.key,
  });

  /// What was typed so far (echoed in groups of 5, like the image).
  final String typed;

  /// Length of the text to type.
  final int length;
  final bool enabled;
  final void Function(String character) onCharacter;
  final VoidCallback onBackspace;
  final VoidCallback onPaste;
  final VoidCallback onSubmit;
  final FocusNode focusNode;

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (!enabled) return KeyEventResult.ignored;
    if (event is KeyUpEvent) return KeyEventResult.handled;
    final keyboard = HardwareKeyboard.instance;
    final key = event.logicalKey;
    final shortcut = keyboard.isControlPressed || keyboard.isMetaPressed;

    if ((shortcut && key == LogicalKeyboardKey.keyV) ||
        (keyboard.isShiftPressed && key == LogicalKeyboardKey.insert) ||
        key == LogicalKeyboardKey.paste) {
      if (event is KeyDownEvent) onPaste();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.backspace) {
      if (event is KeyDownEvent) onBackspace();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      if (event is KeyDownEvent) onSubmit();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.tab) return KeyEventResult.ignored;
    final character = event.character;
    // AltGr reads as Ctrl+Alt on Windows: it types characters.
    final altGr =
        keyboard.isControlPressed &&
        keyboard.isAltPressed &&
        character != null &&
        character.isNotEmpty;
    if (shortcut && !altGr) {
      // Other shortcuts (Ctrl+A, Cmd+C…): nothing to do here.
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent && character != null && _isPrintable(character)) {
      onCharacter(character);
    }
    return KeyEventResult.handled;
  }

  /// One visible character (letters, digits, symbols). Spaces are not sent:
  /// the echo groups the characters by 5 by itself.
  static bool _isPrintable(String character) {
    final runes = character.runes.toList();
    if (runes.length != 1) return false;
    final rune = runes.single;
    return rune > 0x20 && rune != 0x7f && !(rune >= 0x80 && rune < 0xa0);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const charsPerLine = 5 * kChallengeGroupsPerLine;
    final groups = StringBuffer();
    for (var i = 0; i < typed.length; i++) {
      if (i > 0 && i % 5 == 0) {
        groups.write(i % charsPerLine == 0 ? '\n' : ' ');
      }
      groups.write(typed[i]);
    }
    return Focus(
      focusNode: focusNode,
      autofocus: true,
      onKeyEvent: _onKey,
      child: ListenableBuilder(
        listenable: focusNode,
        builder: (context, _) {
          final focused = focusNode.hasFocus;
          return GestureDetector(
            onTap: focusNode.requestFocus,
            // No context menu: a right click only gives the focus.
            onSecondaryTap: focusNode.requestFocus,
            child: Container(
              width: double.infinity,
              constraints: const BoxConstraints(minHeight: 72),
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: enabled
                    ? theme.colorScheme.surfaceContainerHighest
                    : theme.disabledColor.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: focused && enabled
                      ? theme.colorScheme.primary
                      : theme.colorScheme.outline,
                  width: focused ? 2 : 1,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(text: groups.toString()),
                        if (focused && enabled)
                          TextSpan(
                            text: '▏',
                            style: TextStyle(color: theme.colorScheme.primary),
                          ),
                      ],
                    ),
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontFamilyFallback: ['Menlo', 'Consolas', 'Courier New'],
                      fontSize: 20,
                      letterSpacing: 1.5,
                      height: 1.5,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    focused
                        ? '${typed.length} / $length caractères'
                        : 'Cliquez ici pour saisir le texte.',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
