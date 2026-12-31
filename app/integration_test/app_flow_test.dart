// The app's system test (checklist `docs/checklists/app.md`, part D): the
// real app, in a real window, against a real engine started in DryRun on a
// throwaway data folder. Launched by `dart run tool/app_e2e.dart`, which
// builds the engine and passes its path.
//
// Not covered (manual): the tray icon, the single instance, the launch at
// login, drag and drop from another app, a passed text challenge (its text
// is only an image, PLAN invariant), and how the screens read.
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/api/api_client.dart';
import 'package:verroudns_app/src/api/credentials.dart';
import 'package:verroudns_app/src/app.dart';
import 'package:verroudns_app/src/launch_options.dart';
import 'package:verroudns_app/src/state/notifications.dart';
import 'package:verroudns_app/src/state/providers.dart';
import 'package:verroudns_app/src/ui/block_editor_page.dart';
import 'package:verroudns_app/src/ui/challenge_page.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/driver.dart';
import 'support/engine_process.dart';

const _engineExecutable = String.fromEnvironment('VERROU_E2E_ENGINE');
const _reportDir = String.fromEnvironment('VERROU_E2E_REPORT_DIR');

const _block = 'Essai';
const _countdownBlock = 'Essai compte à rebours';
const _slotsBlock = 'Essai créneaux';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late EngineProcess engine;
  late VerrouApi api;

  setUpAll(() async {
    if (!kVerrouDev) {
      fail('Lancer avec --dart-define=VERROU_DEV=true (tool/app_e2e.dart).');
    }
    if (_engineExecutable.isEmpty) {
      fail('VERROU_E2E_ENGINE manquant : lancer tool/app_e2e.dart.');
    }
    final reports = _reportDir.isEmpty ? Directory.systemTemp.path : _reportDir;
    engine = await EngineProcess.create(
      executable: _engineExecutable,
      logFile: File('$reports${Platform.pathSeparator}moteur.log'),
    );
    await engine.start();
    api = HttpVerrouApi(
      CredentialsSource.forPlatform(
        dataDir: engine.dataDir.path,
        port: engine.apiPort,
      ),
    );
  });

  tearDownAll(() async {
    (api as HttpVerrouApi).close();
    await engine.dispose();
  });

  Future<void> openApp(WidgetTester tester) async {
    // Tall enough for every editor section without scrolling.
    tester.view.physicalSize = const Size(1400, 2200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        key: UniqueKey(),
        retry: (_, _) => null,
        overrides: [
          launchOptionsProvider.overrideWithValue(
            LaunchOptions(dataDir: engine.dataDir.path, port: engine.apiPort),
          ),
          statusPollIntervalProvider.overrideWithValue(
            const Duration(seconds: 2),
          ),
          // Never write a login item, nor the user's settings, from a test.
          loginItemProvider.overrideWithValue(null),
          notificationSettingsStoreProvider.overrideWithValue(
            MemoryNotificationSettingsStore(),
          ),
        ],
        child: const VerrouApp(),
      ),
    );
    await waitFor(
      tester,
      find.textContaining('Mode : '),
      what: 'le statut du moteur',
    );
  }

  Future<void> goTo(WidgetTester tester, String tab) async {
    await tapAndPump(
      tester,
      find.descendant(
        of: find.byType(NavigationRail),
        matching: find.text(tab),
      ),
    );
  }

  Future<void> openBlock(WidgetTester tester, String name) async {
    await goTo(tester, 'Blocs');
    await waitFor(tester, find.text(name), what: 'le bloc « $name »');
    await tapAndPump(tester, find.text(name));
    await waitFor(
      tester,
      find.text('Bloc « $name »'),
      what: 'l’éditeur du bloc « $name »',
    );
  }

  /// The lock dialog, filled: [minutes] of lock, a text challenge or not,
  /// and [countdown] minutes (`null`: no countdown).
  Future<void> lock(
    WidgetTester tester, {
    required int minutes,
    bool text = true,
    String? countdown = '1',
  }) async {
    await tapAndPump(tester, find.byKey(const ValueKey('lock-button')));
    await waitFor(
      tester,
      find.text('J’ai compris'),
      what: 'la fenêtre de verrouillage',
    );
    await typeIn(tester, field('Minutes'), '$minutes');
    if (!text) {
      await tapAndPump(tester, find.text('Recopier un texte aléatoire'));
    }
    if (countdown == null) {
      await tapAndPump(tester, find.text('Puis attendre un compte à rebours'));
    } else {
      await typeIn(tester, field('Minutes', index: 1), countdown);
    }
    await tapAndPump(tester, find.text('J’ai compris'));
    await tapAndPump(tester, inDialog('Verrouiller'));
    await waitGone(
      tester,
      find.text('J’ai compris'),
      what: 'la fenêtre de verrouillage',
    );
  }

  testWidgets('D1 · statut, réglages et « Mon VPN »', (tester) async {
    await openApp(tester);

    expect(find.textContaining('(dev)'), findsWidgets);
    expect(find.textContaining('DryRun'), findsWidgets);
    expect(find.text('Liste anti-contournement'), findsOneWidget);

    await goTo(tester, 'Réglages');
    await waitFor(
      tester,
      find.textContaining('127.0.0.1:${engine.apiPort}'),
      what: 'le port de l’API dans « Connexion au moteur »',
    );
    expect(find.textContaining('client.token'), findsWidgets);

    // No lock: a change of VPN applies at once.
    for (final vpn in ['mullvad', 'surfshark']) {
      final chip = find.byKey(ValueKey('vpn-$vpn'));
      await waitFor(tester, chip, what: 'le choix « $vpn »');
      await tapAndPump(tester, chip);
      await waitFor(
        tester,
        find.byWidgetPredicate(
          (w) => w is ChoiceChip && w.key == ValueKey('vpn-$vpn') && w.selected,
        ),
        what: 'le VPN « $vpn » choisi',
      );
      expect((await api.vpn()).current.id, vpn);
    }
  });

  testWidgets('D2 · blocs : modèle, bloc vide, planning', (tester) async {
    await openApp(tester);
    await goTo(tester, 'Blocs');

    // From a template.
    final templates = await api.templates();
    expect(templates, isNotEmpty, reason: 'modèles du moteur');
    final template = templates.firstWhere(
      (t) => t.name == 'Reddit',
      orElse: () => templates.first,
    );
    await tapAndPump(tester, find.byKey(const ValueKey('new-block')));
    await waitFor(
      tester,
      inDialog(template.name),
      what: 'le modèle « ${template.name} »',
    );
    await tapAndPump(tester, inDialog(template.name));
    await waitFor(
      tester,
      find.byKey(ValueKey('domain-${template.domains.first}')),
      what: 'les domaines du modèle',
    );
    await tapAndPump(tester, find.byKey(const ValueKey('block-save')));
    await waitBlock(
      tester,
      api,
      template.name,
      (v) => v.block.domains.containsAll(template.domains),
      what: 'le bloc créé depuis le modèle',
    );
    await goBack(tester);

    // An empty block, a pasted address, a weekly schedule.
    await tapAndPump(tester, find.byKey(const ValueKey('new-block')));
    await waitFor(
      tester,
      inDialog('Bloc vide'),
      what: 'le choix « Bloc vide »',
    );
    await tapAndPump(tester, inDialog('Bloc vide'));
    await waitFor(
      tester,
      find.byKey(const ValueKey('block-name')),
      what: 'l’éditeur de bloc',
    );
    await typeIn(tester, find.byKey(const ValueKey('block-name')), _block);
    final domainInput = find.byKey(const ValueKey('domain-input'));
    await typeIn(tester, domainInput, 'example.org');
    await tapAndPump(tester, find.text('Ajouter'));
    await typeIn(tester, domainInput, 'https://www.example.net/page');
    await waitFor(
      tester,
      find.text('https://www.example.net/page'),
      what: 'l’adresse saisie dans le champ',
    );
    await tapAndPump(tester, find.text('Ajouter'));
    await waitFor(
      tester,
      find.byKey(const ValueKey('domain-example.org')),
      what: 'le domaine example.org ajouté',
    );
    await waitFor(
      tester,
      find.byKey(const ValueKey('domain-www.example.net')),
      what: 'l’adresse collée réduite au domaine www.example.net',
    );

    await tapAndPump(tester, find.text('Selon un planning'));
    await tapAndPump(tester, find.byTooltip('Ajouter une plage le lundi'));
    await waitFor(
      tester,
      find.byKey(const ValueKey('range-start')),
      what: 'la fenêtre « Nouvelle plage »',
    );
    await typeIn(tester, find.byKey(const ValueKey('range-start')), '22:00');
    await typeIn(tester, find.byKey(const ValueKey('range-end')), '02:00');
    await tapAndPump(tester, inDialog('Ajouter'));
    await waitFor(tester, find.text('22:00–02:00'), what: 'la plage du lundi');
    await tapAndPump(
      tester,
      find.byTooltip('Copier les plages du lundi sur tous les jours'),
    );
    expect(find.text('22:00–02:00'), findsNWidgets(7));

    await tapAndPump(tester, find.byKey(const ValueKey('block-save')));
    await waitBlock(
      tester,
      api,
      _block,
      (v) =>
          v.block.domains.length == 2 &&
          v.block.domains.contains('www.example.net') &&
          v.block.schedule is WeeklySchedule &&
          (v.block.schedule as WeeklySchedule).days.length == 7,
      what: '« $_block » avec 2 domaines et une plage chaque jour',
    );
    await goBack(tester);
    await waitFor(
      tester,
      find.textContaining('lundi 22:00–02:00'),
      what: 'le résumé du planning dans la liste',
    );

    // Back to always, disable, enable, rename: no lock, all accepted.
    await openBlock(tester, _block);
    await tapAndPump(tester, find.text('Toujours bloqué'));
    await tapAndPump(tester, find.byKey(const ValueKey('block-save')));
    await waitBlock(
      tester,
      api,
      _block,
      (v) => v.block.schedule is AlwaysSchedule,
      what: '« $_block » toujours actif',
    );
    await tapAndPump(tester, find.byKey(const ValueKey('block-enabled')));
    await tapAndPump(tester, find.byKey(const ValueKey('block-save')));
    await waitBlock(
      tester,
      api,
      _block,
      (v) => !v.block.enabled,
      what: '« $_block » désactivé',
    );
    await tapAndPump(tester, find.byKey(const ValueKey('block-enabled')));
    await typeIn(tester, find.byKey(const ValueKey('block-name')), 'Renommé');
    await tapAndPump(tester, find.byKey(const ValueKey('block-save')));
    await waitBlock(
      tester,
      api,
      'Renommé',
      (v) => v.block.enabled,
      what: 'le bloc réactivé et renommé',
    );
    await typeIn(tester, find.byKey(const ValueKey('block-name')), _block);
    await tapAndPump(tester, find.byKey(const ValueKey('block-save')));
    await waitBlock(tester, api, _block, (_) => true, what: 'le nom rendu');
  });

  testWidgets('D3 · verrouillage, durcissement seul, fin du verrou', (
    tester,
  ) async {
    await openApp(tester);
    await openBlock(tester, _block);

    // More than 10 min is refused in a dev build.
    await tapAndPump(tester, find.byKey(const ValueKey('lock-button')));
    await waitFor(
      tester,
      find.text('J’ai compris'),
      what: 'la fenêtre de verrouillage',
    );
    expect(find.text('Pendant'), findsOneWidget);
    expect(find.text('Jusqu’à'), findsOneWidget);
    await typeIn(tester, field('Minutes'), '20');
    await tapAndPump(tester, find.text('J’ai compris'));
    expect(
      find.text('Build de développement : un verrou dure au plus 10 min.'),
      findsOneWidget,
    );
    expect(buttonOf(tester, inDialog('Verrouiller')).onPressed, isNull);
    await tapAndPump(tester, inDialog('Annuler'));

    // A one-minute lock.
    await lock(tester, minutes: 1);
    final locked = await waitBlock(
      tester,
      api,
      _block,
      (v) => v.block.lock != null,
      what: '« $_block » verrouillé',
    );
    await waitFor(
      tester,
      find.text('Verrouillé'),
      what: 'la section « Verrouillé »',
    );

    final chip = tester.widget<InputChip>(
      find.byKey(const ValueKey('domain-example.org')),
    );
    expect(
      chip.onDeleted,
      isNull,
      reason: 'domaine verrouillé : pas de retrait',
    );
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(const ValueKey('block-enabled')))
          .onChanged,
      isNull,
      reason: 'interrupteur « Activé » désactivé',
    );
    expect(
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.delete_outline),
          )
          .onPressed,
      isNull,
      reason: 'Supprimer désactivé',
    );

    // Hardening is still allowed: add a domain.
    await typeIn(
      tester,
      find.byKey(const ValueKey('domain-input')),
      'example.com',
    );
    await tapAndPump(tester, find.text('Ajouter'));
    await tapAndPump(tester, find.byKey(const ValueKey('block-save')));
    await waitBlock(
      tester,
      api,
      _block,
      (v) => v.block.domains.contains('example.com'),
      what: 'le domaine ajouté pendant le verrou',
    );

    // Narrowing the schedule is refused before asking the engine.
    await tapAndPump(tester, find.text('Selon un planning'));
    expect(
      buttonOf(tester, find.text('Enregistrer')).onPressed,
      isNull,
      reason: 'planning réduit : Enregistrer désactivé',
    );
    await tapAndPump(tester, find.text('Annuler les modifications'));

    // Push the end back by one minute; shortening is never offered.
    expect(find.textContaining('Raccourcir'), findsNothing);
    await tapAndPump(tester, find.text('Repousser la fin…'));
    await waitFor(
      tester,
      find.text('Repousser la fin du verrou'),
      what: 'la fenêtre « Repousser »',
    );
    await typeIn(tester, field('Minutes'), '1');
    await tapAndPump(tester, inDialog('Repousser'));
    final until = locked.block.lock!.until!;
    await waitBlock(
      tester,
      api,
      _block,
      (v) => v.block.lock?.until == until.add(const Duration(minutes: 1)),
      what: 'la fin du verrou repoussée d’1 min',
    );

    // The lock ends by itself; the screen follows without any action.
    await waitFor(
      tester,
      find.byKey(const ValueKey('lock-button')),
      what: 'la fin du verrou à l’écran',
      timeout: const Duration(minutes: 4),
    );
    expect((await findBlock(api, _block))!.block.lock, isNull);
    expect(
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.delete_outline),
          )
          .onPressed,
      isNotNull,
      reason: 'bloc de nouveau supprimable',
    );
  });

  testWidgets('D4 · défi texte : image, frappe, collage, refus', (
    tester,
  ) async {
    await openApp(tester);
    await openBlock(tester, _block);
    await lock(tester, minutes: 10);
    await waitBlock(
      tester,
      api,
      _block,
      (v) => v.block.lock != null,
      what: '« $_block » verrouillé 10 min',
    );

    await waitFor(
      tester,
      find.byKey(const ValueKey('exit-button')),
      what: 'le bouton « Sortie de secours… »',
    );
    await tapAndPump(tester, find.byKey(const ValueKey('exit-button')));
    await waitFor(tester, inDialog('Commencer'), what: 'la confirmation');
    await tapAndPump(tester, inDialog('Commencer'));
    await waitFor(
      tester,
      find.textContaining('0 / 20 caractères'),
      what: 'la page du défi, champ actif',
    );

    // The text is an image only.
    int generation() =>
        (tester.widget<Image>(find.byType(Image)).key! as ValueKey<int>).value;
    expect(find.byType(Image), findsOneWidget);
    // The editor stays mounted below: only the challenge page counts.
    expect(
      find.descendant(
        of: find.byType(ChallengePage),
        matching: find.byType(EditableText),
      ),
      findsNothing,
      reason: 'aucun champ de texte (ni collage, ni correction)',
    );

    // Typing is echoed, Backspace erases.
    await pressLetters(tester, 3, gap: const Duration(milliseconds: 150));
    await waitFor(tester, find.textContaining('3 / 20'), what: '3 caractères');
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await waitFor(
      tester,
      find.textContaining('2 / 20'),
      what: 'retour arrière',
    );

    // Pastes are intercepted: a new text each time.
    for (final (modifier, key, name) in [
      (LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyV, 'Ctrl+V'),
      (LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyV, 'Cmd+V'),
      (LogicalKeyboardKey.shiftLeft, LogicalKeyboardKey.insert, 'Maj+Inser'),
    ]) {
      await pressLetters(tester, 1);
      final before = generation();
      await pressWith(tester, modifier, key);
      await waitFor(
        tester,
        find.textContaining('Collage détecté'),
        what: '$name signalé comme collage',
      );
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (generation() == before) {
        if (DateTime.now().isAfter(deadline)) {
          fail('$name : pas de nouveau texte');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
      }
      expect(find.textContaining('0 / 20'), findsOneWidget);
    }

    // A right click opens no menu.
    await tester.tap(
      find.textContaining('/ 20 caractères'),
      buttons: kSecondaryButton,
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Coller'), findsNothing);
    expect(find.byType(AdaptiveTextSelectionToolbar), findsNothing);

    // Too fast for a human.
    await pressLetters(tester, 20);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await waitFor(
      tester,
      find.textContaining('Frappe trop rapide'),
      what: 'la frappe trop rapide refusée',
    );

    // Human speed, wrong text.
    await pressLetters(tester, 20, gap: const Duration(milliseconds: 130));
    await waitFor(
      tester,
      find.textContaining('20 / 20'),
      what: '20 caractères',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await waitFor(
      tester,
      find.textContaining('Texte incorrect'),
      what: 'le texte faux refusé',
    );

    await tapAndPump(tester, find.text('Abandonner'));
    final view = await findBlock(api, _block);
    expect(view!.block.lock, isNotNull, reason: 'le verrou reste entier');
    expect(view.block.lock!.exitState, isA<ExitIdle>());
  });

  testWidgets('D4 · sortie par compte à rebours : annuler, puis aboutir', (
    tester,
  ) async {
    await openApp(tester);
    await goTo(tester, 'Blocs');
    await tapAndPump(tester, find.byKey(const ValueKey('new-block')));
    await waitFor(
      tester,
      inDialog('Bloc vide'),
      what: 'le choix « Bloc vide »',
    );
    await tapAndPump(tester, inDialog('Bloc vide'));
    await waitFor(
      tester,
      find.byKey(const ValueKey('block-name')),
      what: 'l’éditeur de bloc',
    );
    await typeIn(
      tester,
      find.byKey(const ValueKey('block-name')),
      _countdownBlock,
    );
    await typeIn(
      tester,
      find.byKey(const ValueKey('domain-input')),
      'example.edu',
    );
    await tapAndPump(tester, find.text('Ajouter'));
    await tapAndPump(tester, find.byKey(const ValueKey('block-save')));
    await waitBlock(
      tester,
      api,
      _countdownBlock,
      (_) => true,
      what: '« $_countdownBlock » créé',
    );
    await waitFor(
      tester,
      find.byKey(const ValueKey('lock-button')),
      what: 'le bouton « Verrouiller… »',
    );

    // No text, a 30 s countdown (the dev minimum).
    await lock(tester, minutes: 10, text: false, countdown: '0,5');
    await waitBlock(
      tester,
      api,
      _countdownBlock,
      (v) => v.block.lock != null,
      what: '« $_countdownBlock » verrouillé',
    );

    Future<void> startExit() async {
      await waitFor(
        tester,
        find.byKey(const ValueKey('exit-button')),
        what: 'le bouton « Sortie de secours… »',
      );
      await tapAndPump(tester, find.byKey(const ValueKey('exit-button')));
      await waitFor(tester, inDialog('Commencer'), what: 'la confirmation');
      await tapAndPump(tester, inDialog('Commencer'));
      await waitBlock(
        tester,
        api,
        _countdownBlock,
        (v) => v.block.lock?.exitState is CountdownRunning,
        what: 'le compte à rebours démarré',
      );
      await waitFor(
        tester,
        find.text('Annuler la sortie'),
        what: 'le bouton « Annuler la sortie »',
      );
    }

    await startExit();
    // Shown after the snackbars still queued (« Bloc … créé »).
    await waitFor(
      tester,
      find.textContaining('Compte à rebours démarré'),
      what: 'le message « Compte à rebours démarré »',
    );
    await tapAndPump(tester, find.text('Annuler la sortie'));
    await waitFor(
      tester,
      find.text('Annuler la sortie ?'),
      what: 'la confirmation d’annulation',
    );
    await tapAndPump(tester, inDialog('Annuler la sortie'));
    await waitBlock(
      tester,
      api,
      _countdownBlock,
      (v) => v.block.lock != null && v.block.lock!.exitState is ExitIdle,
      what: 'la sortie annulée, verrou entier',
    );

    await startExit();
    await waitFor(
      tester,
      find.byKey(const ValueKey('lock-button')),
      what: 'le verrou levé à la fin du compte à rebours',
      timeout: const Duration(seconds: 90),
    );
    expect((await findBlock(api, _countdownBlock))!.block.lock, isNull);
  });

  testWidgets('D6 · moteur arrêté puis relancé', (tester) async {
    await openApp(tester);

    await engine.stop();
    await waitFor(
      tester,
      find.textContaining('Moteur injoignable'),
      what: 'le bandeau « Moteur injoignable »',
    );
    expect(find.text('Réessayer'), findsOneWidget);

    // The lock dialog refuses to open (an editor opened before, unlocked
    // block: its last known status is still on screen).
    await engine.start();
    await waitGone(
      tester,
      find.textContaining('Moteur injoignable'),
      what: 'le moteur relancé',
      timeout: const Duration(seconds: 30),
    );
    await openBlock(tester, _countdownBlock);
    await waitFor(
      tester,
      find.byKey(const ValueKey('lock-button')),
      what: 'le bouton « Verrouiller… »',
    );
    await engine.stop();
    // The banner is on the home page, hidden below the editor: ask the
    // app's state instead.
    final container = ProviderScope.containerOf(
      tester.element(find.byType(BlockEditorPage)),
    );
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (container.read(statusProvider).isReachable) {
      if (DateTime.now().isAfter(deadline)) {
        fail('L’app voit toujours le moteur joignable 20 s après son arrêt.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await tester.pump();
    }
    await tapAndPump(tester, find.byKey(const ValueKey('lock-button')));
    await waitFor(
      tester,
      find.textContaining('réessayez dans un instant'),
      what: 'le refus d’ouvrir la fenêtre de verrouillage',
    );
    expect(find.text('J’ai compris'), findsNothing);
    await goBack(tester);

    await engine.start();
    await waitGone(
      tester,
      find.textContaining('Moteur injoignable'),
      what: 'la reconnexion seule, sans redémarrer l’app',
      timeout: const Duration(seconds: 30),
    );
    await goTo(tester, 'Statut');
    await waitFor(tester, find.textContaining('Mode : '), what: 'le statut');
  });

  testWidgets('D7 · options de verrou : créneaux, gel, mot de passe, verrou '
      'programmé, notification', (tester) async {
    String two(int n) => n.toString().padLeft(2, '0');
    String hhmm(DateTime t) => '${two(t.hour)}:${two(t.minute)}';
    (Weekday, TimeRange) rangeFrom(DateTime start, Duration length) => (
      Weekday.values[start.weekday - 1],
      TimeRange.parse(hhmm(start), hhmm(start.add(length))),
    );
    WeeklySchedule scheduleOf(List<(Weekday, TimeRange)> ranges) {
      final days = <Weekday, List<TimeRange>>{};
      for (final (day, range) in ranges) {
        (days[day] ??= []).add(range);
      }
      return WeeklySchedule(days);
    }

    // The computer's local time, like the engine's schedule (test code: the
    // app itself never reads the system clock for a rule).
    final local = DateTime.now();
    final later = rangeFrom(
      local.add(const Duration(hours: 3)),
      const Duration(hours: 1),
    );
    final created = await api.createBlock(
      CreateBlockRequest(
        name: _slotsBlock,
        domains: const ['example.net', 'example.edu'],
        schedule: scheduleOf([later]),
      ),
    );
    final id = created.block.id;

    await openApp(tester);
    await openBlock(tester, _slotsBlock);
    expect(find.byKey(const ValueKey('block-timeline')), findsOneWidget);

    Future<void> lockDuringSlots() async {
      await tapAndPump(tester, find.byKey(const ValueKey('lock-button')));
      await waitFor(
        tester,
        find.text('J’ai compris'),
        what: 'la fenêtre de verrouillage',
      );
      await tapAndPump(tester, find.text('Pendant les créneaux'));
      await tapAndPump(tester, find.byKey(const ValueKey('freeze-2')));
      expect(
        find.byKey(const ValueKey('lock-dialog-timeline')),
        findsOneWidget,
      );
      await tapAndPump(tester, find.text('Recopier un texte aléatoire'));
      await tapAndPump(tester, find.text('Puis attendre un compte à rebours'));
      await tapAndPump(tester, find.byKey(const ValueKey('lock-password')));
      await typeIn(
        tester,
        find.byKey(const ValueKey('lock-password-1')),
        'abcd1234',
      );
      await typeIn(
        tester,
        find.byKey(const ValueKey('lock-password-2')),
        'abcd1234',
      );
      await tapAndPump(tester, find.text('J’ai compris'));
      expect(
        buttonOf(tester, inDialog('Verrouiller')).onPressed,
        isNotNull,
        reason: 'verrou « pendant les créneaux » accepté\n${screenTexts()}',
      );
      await tapAndPump(tester, inDialog('Verrouiller'));
      await waitGone(
        tester,
        find.text('J’ai compris'),
        what: 'la fenêtre de verrouillage',
      );
    }

    // Mode A, suspended now: the block stays changeable, the lock removable.
    await lockDuringSlots();
    final suspended = await waitBlock(
      tester,
      api,
      _slotsBlock,
      (v) => v.block.lock?.isDuringSlots ?? false,
      what: 'le verrou « pendant les créneaux »',
    );
    expect(suspended.lockInForce, isFalse, reason: 'créneau dans 3 h');
    expect(suspended.block.lock!.freezeBefore, const Duration(minutes: 2));
    expect(
      suspended.block.lock!.exitPolicy.password,
      isNotNull,
      reason: 'mot de passe posé (seul un marqueur sort du moteur)',
    );
    await waitFor(
      tester,
      find.text('Verrou suspendu'),
      what: 'la section « Verrou suspendu »',
    );
    expect(
      tester
          .widget<InputChip>(find.byKey(const ValueKey('domain-example.edu')))
          .onDeleted,
      isNotNull,
      reason: 'verrou suspendu : retrait permis',
    );
    await tapAndPump(tester, find.byKey(const ValueKey('remove-lock-button')));
    await waitFor(
      tester,
      inDialog('Retirer le verrou'),
      what: 'la confirmation du retrait',
    );
    await tapAndPump(tester, inDialog('Retirer le verrou'));
    await waitBlock(
      tester,
      api,
      _slotsBlock,
      (v) => v.block.lock == null,
      what: 'le verrou retiré',
    );

    // Locked again, then a time range now: the lock comes into force.
    await waitFor(
      tester,
      find.byKey(const ValueKey('lock-button')),
      what: 'le bouton « Verrouiller… »',
    );
    await lockDuringSlots();
    await waitBlock(
      tester,
      api,
      _slotsBlock,
      (v) => v.block.lock != null,
      what: 'le second verrou',
    );
    await api.updateBlock(
      id,
      UpdateBlockRequest(
        schedule: scheduleOf([
          later,
          rangeFrom(
            local.subtract(const Duration(minutes: 30)),
            const Duration(hours: 1),
          ),
        ]),
      ),
    );
    await waitBlock(
      tester,
      api,
      _slotsBlock,
      (v) => v.lockInForce,
      what: 'le verrou en vigueur pendant le créneau',
    );
    await waitFor(
      tester,
      find.byKey(const ValueKey('exit-button')),
      what: 'la section « Verrouillé » et sa sortie',
    );
    expect(find.byKey(const ValueKey('remove-lock-button')), findsNothing);
    expect(
      tester
          .widget<InputChip>(find.byKey(const ValueKey('domain-example.edu')))
          .onDeleted,
      isNull,
      reason: 'verrou en vigueur : pas de retrait',
    );

    // Exit with the third party's password: a wrong one, then the right one.
    Future<void> exitWith(String password) async {
      await tapAndPump(tester, find.byKey(const ValueKey('exit-button')));
      await waitFor(tester, inDialog('Commencer'), what: 'la sortie');
      await tapAndPump(tester, inDialog('Commencer'));
      await waitFor(
        tester,
        find.byKey(const ValueKey('exit-password')),
        what: 'la demande du mot de passe',
      );
      await typeIn(
        tester,
        find.byKey(const ValueKey('exit-password')),
        password,
      );
      await tapAndPump(
        tester,
        find.byKey(const ValueKey('exit-password-submit')),
      );
    }

    await exitWith('mauvais1');
    await waitFor(
      tester,
      find.textContaining('Mot de passe incorrect'),
      what: 'le refus du mauvais mot de passe',
      timeout: const Duration(seconds: 30),
    );
    expect((await findBlock(api, _slotsBlock))!.block.lock, isNotNull);
    await exitWith('abcd1234');
    await waitFor(
      tester,
      find.text('Verrou levé.'),
      what: 'le verrou levé par le mot de passe',
      timeout: const Duration(seconds: 30),
    );
    await waitBlock(
      tester,
      api,
      _slotsBlock,
      (v) => v.block.lock == null,
      what: 'plus de verrou après le bon mot de passe',
    );

    // A lock that starts by itself in 1 min: a notification first, then
    // the lock, then its end.
    final engineNow = (await api.status()).now;
    await api.lock(
      id,
      LockRequest(
        duration: const Duration(minutes: 1),
        startsAt: engineNow.add(const Duration(minutes: 1)),
        exitPolicy: ExitPolicy.none(),
      ),
    );
    await waitFor(
      tester,
      find.text('Verrou programmé'),
      what: 'la section « Verrou programmé »',
    );
    await waitFor(
      tester,
      find.textContaining('le verrou programmé démarre'),
      what: 'la notification du verrou programmé',
      timeout: const Duration(seconds: 40),
    );
    await waitBlock(
      tester,
      api,
      _slotsBlock,
      (v) => v.block.lock != null && v.block.pendingLock == null,
      what: 'le verrou programmé démarré',
      timeout: const Duration(minutes: 2),
    );
    await waitFor(
      tester,
      find.text('Verrouillé'),
      what: 'le verrou programmé à l’écran',
    );
    await waitFor(
      tester,
      find.byKey(const ValueKey('lock-button')),
      what: 'la fin du verrou programmé',
      timeout: const Duration(minutes: 3),
    );
    await api.deleteBlock(id);
  });

  testWidgets('D8 · export et import des blocs, un verrou en vigueur', (
    tester,
  ) async {
    const name = 'Essai import';
    final created = await api.createBlock(
      CreateBlockRequest(name: name, domains: const ['example.net']),
    );
    await api.lock(
      created.block.id,
      LockRequest(
        duration: const Duration(minutes: 1),
        exitPolicy: ExitPolicy.none(),
      ),
    );
    final before = {for (final v in await api.blocks()) v.block.id: v.block};
    expect(before[created.block.id]!.isLocked, isTrue);

    await openApp(tester);
    await goTo(tester, 'Blocs');
    await waitFor(tester, find.text(name), what: 'le bloc « $name »');
    await tapAndPump(tester, find.byKey(const ValueKey('export-blocks')));
    await waitFor(
      tester,
      find.byKey(const ValueKey('export-copy')),
      what: 'la fenêtre d’export',
    );
    await tapAndPump(tester, inDialog('Fermer'));
    await waitGone(
      tester,
      find.byKey(const ValueKey('export-copy')),
      what: 'la fenêtre d’export',
    );

    // The same name without its domain: it would soften the locked block if
    // the import touched it.
    final text = BlockExportBundle([
      ExportedBlock(
        name: name,
        domains: const ['example.edu'],
        schedule: const AlwaysSchedule(),
        enabled: false,
      ),
    ]).encode();
    await tapAndPump(tester, find.byKey(const ValueKey('import-blocks')));
    await waitFor(
      tester,
      find.byKey(const ValueKey('import-text')),
      what: 'la fenêtre d’import',
    );
    await typeIn(tester, find.byKey(const ValueKey('import-text')), text);
    await tapAndPump(tester, find.byKey(const ValueKey('import-preview')));
    await waitFor(
      tester,
      find.textContaining('« $name (2) »'),
      what: 'l’aperçu de l’import',
    );
    expect(await findBlock(api, '$name (2)'), isNull, reason: 'aperçu seul');
    await tapAndPump(tester, find.byKey(const ValueKey('import-confirm')));
    await waitFor(
      tester,
      find.text('Import terminé'),
      what: 'le résultat de l’import',
    );
    final imported = await waitBlock(
      tester,
      api,
      '$name (2)',
      (v) => !v.block.isLocked,
      what: 'le bloc importé, sans verrou',
    );
    for (final view in await api.blocks()) {
      if (view.block.id == imported.block.id) continue;
      final old = before[view.block.id];
      expect(view.block.domains, old?.domains);
      expect(view.block.enabled, old?.enabled);
      if (view.block.id == created.block.id) {
        expect(view.block, old, reason: 'le bloc verrouillé n’a pas changé');
      }
    }
    await tapAndPump(tester, inDialog('Fermer'));
    await api.deleteBlock(imported.block.id);
  });
}
