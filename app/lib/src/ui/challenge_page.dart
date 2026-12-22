import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/api/events_connection.dart';
import 'package:verroudns_app/src/state/providers.dart';
import 'package:verroudns_app/src/ui/challenge_input.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_app/src/ui/widgets.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// A text challenge (PLAN §3.4.1): the engine's PNG image, and a field
/// that sends each keystroke over the WebSocket. The text itself never
/// reaches the app; the engine checks everything and decides.
class ChallengePage extends ConsumerStatefulWidget {
  const ChallengePage({
    required this.title,
    required this.explanation,
    required this.challenge,
    super.key,
  });

  final String title;
  final String explanation;
  final ChallengeImage challenge;

  @override
  ConsumerState<ChallengePage> createState() => _ChallengePageState();
}

class _ChallengePageState extends ConsumerState<ChallengePage> {
  late ChallengeImage _challenge = widget.challenge;
  final _focusNode = FocusNode(debugLabel: 'défi');
  var _typed = '';
  String? _message;
  NoticeKind _messageKind = NoticeKind.info;
  ChallengePassedEvent? _passed;
  late bool _connected;
  late final StreamSubscription<EngineEvent> _events;
  late final StreamSubscription<bool> _link;

  EngineEventsConnection get _connection => ref.read(eventsProvider);

  @override
  void initState() {
    super.initState();
    _connected = _connection.isConnected;
    _events = _connection.events.listen(_onEvent);
    _link = _connection.connectionChanges.listen((connected) {
      setState(() {
        _connected = connected;
        if (!connected) {
          _say(
            'Connexion au moteur perdue : saisie suspendue. Si le texte ne '
            'correspond plus, la validation en générera un nouveau.',
            NoticeKind.warning,
          );
        } else {
          _message = null;
        }
      });
    });
  }

  @override
  void dispose() {
    unawaited(_events.cancel());
    unawaited(_link.cancel());
    _focusNode.dispose();
    super.dispose();
  }

  void _say(String message, NoticeKind kind) {
    _message = message;
    _messageKind = kind;
  }

  void _onEvent(EngineEvent event) {
    switch (event) {
      case ChallengeResetEvent(:final challenge, :final reason)
          when challenge.sessionId == _challenge.sessionId:
        setState(() {
          _challenge = challenge;
          _typed = '';
          _say(resetMessage(reason), NoticeKind.warning);
        });
      case ChallengePassedEvent(:final sessionId)
          when sessionId == _challenge.sessionId:
        setState(() {
          _passed = event;
          _message = null;
        });
      case ErrorEvent(:final error):
        setState(() => _say(error.message, NoticeKind.error));
      default:
        break;
    }
  }

  void _send(ChallengeCommand command, void Function() onSent) {
    if (_connection.send(command)) {
      setState(onSent);
    } else {
      setState(
        () => _say(
          'Moteur injoignable : la frappe n’a pas été transmise.',
          NoticeKind.error,
        ),
      );
    }
  }

  void _onCharacter(String character) {
    if (_typed.length >= _challenge.length) return;
    _send(
      ChallengeKey(_challenge.sessionId, character),
      () => _typed += character,
    );
  }

  void _onBackspace() {
    if (_typed.isEmpty) return;
    _send(
      ChallengeBackspace(_challenge.sessionId),
      () => _typed = _typed.substring(0, _typed.length - 1),
    );
  }

  void _onPaste() {
    _send(ChallengePaste(_challenge.sessionId), () {
      _typed = '';
      _say(
        'Collage intercepté : le moteur va générer un nouveau texte.',
        NoticeKind.warning,
      );
    });
  }

  void _onSubmit() {
    if (_typed.length != _challenge.length) {
      setState(
        () => _say(
          'Il manque ${_challenge.length - _typed.length} caractères.',
          NoticeKind.info,
        ),
      );
      return;
    }
    _send(ChallengeSubmit(_challenge.sessionId), () {
      _say('Vérification…', NoticeKind.info);
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final passed = _passed;
    if (passed != null) {
      return Scaffold(
        appBar: AppBar(title: Text(widget.title)),
        body: ListView(
          padding: const EdgeInsets.all(24),
          children: [_Passed(passed)],
        ),
      );
    }
    // Image and field scroll separately so both stay visible while typing.
    final imagePane = SingleChildScrollView(
      primary: false,
      child: Container(
        alignment: Alignment.topLeft,
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: theme.colorScheme.outlineVariant),
        ),
        child: Image.memory(
          _challenge.png,
          key: ValueKey(_challenge.generation),
          gaplessPlayback: true,
          fit: BoxFit.scaleDown,
          alignment: Alignment.topLeft,
          semanticLabel: 'Texte à recopier',
        ),
      ),
    );
    final inputPane = SingleChildScrollView(
      primary: false,
      reverse: true,
      child: ChallengeInput(
        typed: _typed,
        length: _challenge.length,
        enabled: _connected,
        focusNode: _focusNode,
        onCharacter: _onCharacter,
        onBackspace: _onBackspace,
        onPaste: _onPaste,
        onSubmit: _onSubmit,
      ),
    );
    return PopScope(
      canPop: _typed.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_confirmLeave());
      },
      child: Scaffold(
        appBar: AppBar(title: Text(widget.title)),
        body: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(widget.explanation, style: theme.textTheme.titleMedium),
              const SizedBox(height: 4),
              Text(
                'Recopiez les ${_challenge.length} caractères de l’image, en '
                'respectant les majuscules (les espaces entre les groupes '
                'sont ajoutés tout seuls). Le collage est interdit. Un '
                'collage, une frappe trop rapide ou un texte faux génèrent '
                'un nouveau texte.',
              ),
              const SizedBox(height: 12),
              if (_message case final message?)
                Notice(message, kind: _messageKind),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    if (constraints.maxWidth >= 1000) {
                      return Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(child: imagePane),
                          const SizedBox(width: 16),
                          Expanded(child: inputPane),
                        ],
                      );
                    }
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(flex: 3, child: imagePane),
                        const SizedBox(height: 12),
                        Expanded(
                          flex: 2,
                          child: Align(
                            alignment: Alignment.topCenter,
                            child: inputPane,
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  FilledButton(
                    onPressed: _connected && _typed.length == _challenge.length
                        ? _onSubmit
                        : null,
                    child: const Text('Valider'),
                  ),
                  const SizedBox(width: 12),
                  TextButton(
                    onPressed: () => Navigator.of(context).maybePop(),
                    child: const Text('Abandonner'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _confirmLeave() async {
    final ok = await confirm(
      context,
      title: 'Abandonner le défi ?',
      message:
          'Les ${_typed.length} caractères déjà tapés seront perdus. Il '
          'faudra recommencer avec un nouveau texte.',
      confirmLabel: 'Abandonner',
      destructive: true,
    );
    if (!mounted) return;
    if (ok) return Navigator.of(context).pop();
    _focusNode.requestFocus();
  }
}

/// Why the engine generated a new text (French).
String resetMessage(ChallengeResetReason reason) => switch (reason) {
  ChallengeResetReason.pasted =>
    'Collage détecté : un nouveau texte a été généré.',
  ChallengeResetReason.invalidKeyEvent =>
    'Saisie invalide : un nouveau texte a été généré.',
  ChallengeResetReason.typedTooFast =>
    'Frappe trop rapide pour être humaine : un nouveau texte a été généré.',
  ChallengeResetReason.wrongText =>
    'Texte incorrect : un nouveau texte a été généré.',
};

class _Passed extends StatelessWidget {
  const _Passed(this.event);

  final ChallengePassedEvent event;

  @override
  Widget build(BuildContext context) {
    final endsAt = event.countdownEndsAt;
    final endText = endsAt == null ? '' : ' (fin le ${formatDateTime(endsAt)})';
    final message = switch (event.result) {
      ChallengeResult.lockLifted =>
        'Défi réussi : le verrou est levé. Le bloc reste actif selon son '
            'planning et redevient modifiable.',
      ChallengeResult.countdownStarted =>
        'Défi réussi : le compte à rebours de sortie a démarré'
            '$endText. '
            'Le blocage continue pendant ce temps ; le verrou sera levé à la '
            'fin, sauf si vous annulez.',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Notice(message),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Fermer'),
        ),
      ],
    );
  }
}
