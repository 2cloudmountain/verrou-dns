import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/state/providers.dart';
import 'package:verroudns_app/src/ui/block_editor_page.dart';
import 'package:verroudns_app/src/ui/challenge_page.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

ChoiceChip chip(WidgetTester tester, String vpn) =>
    tester.widget(find.byKey(ValueKey('vpn-$vpn')));

void main() {
  late FakeApi api;
  late FakeEvents events;

  setUp(() {
    api = FakeApi();
    events = FakeEvents();
  });

  group('status', () {
    testWidgets('shows the mode, the DNS server and the trusted time', (
      tester,
    ) async {
      api.currentStatus = engineStatus(
        blockCount: 3,
        activeBlockCount: 2,
        bypassList: BypassListStatus(domainCount: 15458, updatedAt: engineNow),
      );
      await pumpApp(tester, api: api, events: events);

      expect(find.text('Mode : Normal'), findsOneWidget);
      expect(find.text('Cloudflare'), findsOneWidget);
      expect(find.textContaining('15458 domaines'), findsOneWidget);
      expect(find.textContaining('décembre 2026'), findsWidgets);
    });

    testWidgets('an outage of the DNS servers and a list problem are said', (
      tester,
    ) async {
      api.currentStatus = engineStatus(
        dnsReachable: false,
        bypassList: const BypassListStatus(
          domainCount: 0,
          updatedAt: null,
          warning: 'Liste absente pour l’essai.',
        ),
      );
      await pumpApp(tester, api: api, events: events);

      expect(
        find.textContaining('Aucun serveur DNS ne répond'),
        findsOneWidget,
      );
      expect(find.textContaining('Aucun ne répond depuis'), findsOneWidget);
      expect(find.text('Liste absente pour l’essai.'), findsOneWidget);
      expect(find.text('Absente'), findsOneWidget);
    });

    testWidgets('an unreachable engine is said on every screen', (
      tester,
    ) async {
      api.statusError = ApiException(
        0,
        ApiError(ErrorCodes.daemonUnreachable, 'Le moteur ne répond pas.'),
      );
      await pumpApp(tester, api: api, events: events);

      expect(find.textContaining('Moteur injoignable'), findsOneWidget);
      await goTo(tester, 'Blocs');
      expect(find.textContaining('Moteur injoignable'), findsOneWidget);
    });

    testWidgets('a state.changed event updates the screen', (tester) async {
      await pumpApp(tester, api: api, events: events);

      events.emit(StateChanged(engineStatus(mode: EngineMode.degraded)));
      await tester.pump();

      expect(find.text('Mode : Mode dégradé'), findsOneWidget);
    });

    testWidgets('a build mismatch is pointed out', (tester) async {
      api.currentStatus = engineStatus(buildMode: kVerrouDev ? 'final' : 'dev');
      await pumpApp(tester, api: api, events: events);

      expect(find.textContaining('VERROU_DEV'), findsOneWidget);
    });
  });

  group('blocks', () {
    testWidgets('lists the blocks, active and locked', (tester) async {
      api.currentBlocks = [
        view(
          testBlock(lock: lockUntil(engineNow.add(const Duration(hours: 2)))),
        ),
        view(testBlock(id: 'x', name: 'X', enabled: false), active: false),
      ];
      await pumpApp(tester, api: api, events: events);
      await goTo(tester, 'Blocs');

      expect(find.text('YouTube'), findsOneWidget);
      expect(find.textContaining('verrouillé jusqu’au'), findsOneWidget);
      expect(find.textContaining('désactivé'), findsOneWidget);
      expect(find.text('Actif'), findsOneWidget);
      expect(find.text('Inactif'), findsOneWidget);
    });

    testWidgets('a list that failed once comes back with the next status', (
      tester,
    ) async {
      api
        ..currentBlocks = [view(testBlock())]
        ..blocksError = ApiException(
          503,
          ApiError(ErrorCodes.internalError, 'Occupé.'),
        );
      await pumpApp(tester, api: api, events: events);
      await goTo(tester, 'Blocs');
      expect(find.text('Occupé.'), findsOneWidget);

      api.blocksError = null;
      await ProviderScope.containerOf(
        tester.element(find.byType(NavigationRail)),
      ).read(statusProvider.notifier).refresh();
      await tester.pumpAndSettle();
      expect(find.text('YouTube'), findsOneWidget);
    });

    testWidgets('categories and services are two groups', (tester) async {
      await pumpApp(tester, api: api, events: events);
      await goTo(tester, 'Blocs');
      await tester.tap(find.text('Nouveau bloc'));
      await tester.pumpAndSettle();

      final tops = [
        for (final text in [
          'Catégories',
          'Actualités',
          'Sites et applications',
          'Reddit',
        ])
          tester.getTopLeft(find.text(text)).dy,
      ];
      expect(tops, [...tops]..sort());
    });

    testWidgets('a new block from a template is filled, then created', (
      tester,
    ) async {
      await pumpApp(tester, api: api, events: events);
      await goTo(tester, 'Blocs');
      await tester.tap(find.text('Nouveau bloc'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Reddit'));
      await tester.pumpAndSettle();

      expect(find.text('reddit.com'), findsOneWidget);
      await tapVisible(tester, find.text('Créer le bloc'));
      await tester.pumpAndSettle();

      expect(api.created?.name, 'Reddit');
      expect(api.created?.domains, ['redd.it', 'reddit.com']);
      expect(find.text('Verrouiller…'), findsOneWidget);
    });
  });

  group('editor of an unlocked block', () {
    Future<void> open(WidgetTester tester, Block block) async {
      api.currentBlocks = [view(block)];
      await pumpPage(
        tester,
        BlockEditorPage(initial: view(block)),
        api: api,
        events: events,
      );
    }

    testWidgets('domains can be removed and added, then saved', (tester) async {
      await open(tester, testBlock());

      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('domain-ytimg.com')),
          matching: find.byTooltip('Retirer'),
        ),
      );
      await tester.pump();
      await tester.enterText(
        find.byKey(const ValueKey('domain-input')),
        'https://youtu.be/xyz',
      );
      await tester.tap(find.text('Ajouter'));
      await tester.pump();
      await tapVisible(tester, find.byKey(const ValueKey('block-save')));
      await tester.pumpAndSettle();

      expect(api.updated?.toJson(), {
        'addDomains': ['youtu.be'],
        'removeDomains': ['ytimg.com'],
      });
      expect(api.updated?.name, isNull);
    });

    testWidgets('the lock dialog sends the chosen lock', (tester) async {
      api.currentStatus = engineStatus();
      await open(tester, testBlock());
      await tester.pump();

      await tapVisible(tester, find.byKey(const ValueKey('lock-button')));
      await tester.pumpAndSettle();
      final lockButton = find.widgetWithText(FilledButton, 'Verrouiller');
      expect(tester.widget<FilledButton>(lockButton).onPressed, isNull);
      final end = engineNow.add(
        kVerrouDev ? const Duration(minutes: 5) : const Duration(hours: 1),
      );
      expect(find.text('Fin du verrou : ${formatDateTime(end)}.'), findsOne);
      expect(
        find.byKey(const ValueKey('no-trusted-time-warning')),
        findsNothing,
      );

      await tester.tap(find.text('J’ai compris'));
      await tester.pump();
      await tester.tap(lockButton);
      await tester.pumpAndSettle();

      final request = api.locked!;
      expect(
        request.duration,
        kVerrouDev ? const Duration(minutes: 5) : const Duration(hours: 1),
      );
      expect(request.exitPolicy.randomTextLength, kVerrouDev ? 20 : 200);
      expect(find.text('Verrouillé'), findsOneWidget);
    });

    testWidgets('without trusted time the lock dialog warns that the end '
        'follows the computer clock', (tester) async {
      api.currentStatus = engineStatus(hasTrustedTime: false);
      await open(tester, testBlock());
      await tester.pump();

      await tapVisible(tester, find.byKey(const ValueKey('lock-button')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('no-trusted-time-warning')),
        findsOneWidget,
      );
      expect(find.textContaining('Heure fiable indisponible'), findsOneWidget);

      // Locking stays possible: it is a warning, not a refusal.
      await tapVisible(tester, find.text('J’ai compris'));
      await tester.pump();
      await tapVisible(
        tester,
        find.widgetWithText(FilledButton, 'Verrouiller'),
      );
      await tester.pumpAndSettle();
      expect(api.locked, isNotNull);
    });

    testWidgets('no lock dialog while the engine does not answer, even with '
        'a status still shown', (tester) async {
      await open(tester, testBlock());
      await tester.pump();
      api.statusError = ApiException(
        0,
        ApiError(ErrorCodes.daemonUnreachable, 'Le moteur ne répond pas.'),
      );
      await ProviderScope.containerOf(
        tester.element(find.byType(BlockEditorPage)),
      ).read(statusProvider.notifier).refresh();
      await tester.pump();

      await tapVisible(tester, find.byKey(const ValueKey('lock-button')));
      await tester.pump();

      expect(find.text('J’ai compris'), findsNothing);
      expect(find.textContaining('Moteur injoignable'), findsOneWidget);
      expect(api.locked, isNull);
    });

    testWidgets('a refusal of the engine is shown', (tester) async {
      await open(tester, testBlock());
      api.nextError = ApiException(
        409,
        ApiError(ErrorCodes.tooManyDomains, 'Trop de domaines.'),
      );
      await tester.enterText(find.byKey(const ValueKey('block-name')), 'YT');
      await tester.pump();
      await tapVisible(tester, find.byKey(const ValueKey('block-save')));
      await tester.pump();

      expect(find.text('Trop de domaines.'), findsOneWidget);
    });
  });

  group('editor of a locked block mirrors the hardening rules', () {
    final locked = testBlock(
      lock: lockUntil(engineNow.add(const Duration(hours: 2))),
    );

    Future<void> open(WidgetTester tester, [Block? block]) async {
      api.currentBlocks = [view(block ?? locked)];
      await pumpPage(
        tester,
        BlockEditorPage(initial: view(block ?? locked)),
        api: api,
        events: events,
      );
    }

    testWidgets('no delete, no disable, no removal of a domain', (
      tester,
    ) async {
      await open(tester);

      final delete = find.widgetWithIcon(IconButton, Icons.delete_outline);
      expect(tester.widget<IconButton>(delete).onPressed, isNull);
      final enabled = find.byKey(const ValueKey('block-enabled'));
      expect(tester.widget<SwitchListTile>(enabled).onChanged, isNull);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('domain-youtube.com')),
          matching: find.byTooltip('Retirer'),
        ),
        findsNothing,
      );
      expect(find.textContaining('encore 2 h 00 min'), findsOneWidget);
    });

    testWidgets('a domain can be added and saved', (tester) async {
      await open(tester);

      await tester.enterText(
        find.byKey(const ValueKey('domain-input')),
        'youtu.be',
      );
      await tester.tap(find.text('Ajouter'));
      await tester.pump();
      await tapVisible(tester, find.byKey(const ValueKey('block-save')));
      await tester.pumpAndSettle();

      expect(api.updated?.toJson(), {
        'addDomains': ['youtu.be'],
      });
    });

    testWidgets('pushing back the end keeps the unsaved edits', (tester) async {
      await open(tester);
      await tester.enterText(
        find.byKey(const ValueKey('domain-input')),
        'youtu.be',
      );
      await tester.tap(find.text('Ajouter'));
      await tester.pump();

      await tapVisible(tester, find.text('Repousser la fin…'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Repousser'));
      await tester.pumpAndSettle();

      expect(api.extended, isNotNull);
      expect(find.byKey(const ValueKey('domain-youtu.be')), findsOneWidget);
      final save = find.byKey(const ValueKey('block-save'));
      expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
    });

    testWidgets('reducing the schedule is refused before asking the engine', (
      tester,
    ) async {
      await open(tester);

      await tapVisible(tester, find.text('Selon un planning'));
      await tester.pump();
      final save = find.byKey(const ValueKey('block-save'));
      await tester.scrollUntilVisible(
        save,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('seulement être élargi, pas'), findsOneWidget);
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
    });

    testWidgets('the exit starts the challenge of the engine', (tester) async {
      await open(tester);

      await tapVisible(tester, find.byKey(const ValueKey('exit-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Commencer'));
      await tester.pumpAndSettle();

      expect(api.calls, contains('startExit youtube'));
      expect(find.byType(ChallengePage), findsOneWidget);
    });

    testWidgets('no exit button when the policy allows none', (tester) async {
      await open(
        tester,
        testBlock(
          lock: lockUntil(
            engineNow.add(const Duration(hours: 2)),
            exitPolicy: ExitPolicy.none(),
          ),
        ),
      );

      expect(find.byKey(const ValueKey('exit-button')), findsNothing);
      expect(find.text('Aucune sortie avant la fin du verrou'), findsOneWidget);
    });

    testWidgets('a running countdown can be cancelled', (tester) async {
      await open(
        tester,
        testBlock(
          lock: lockUntil(
            engineNow.add(const Duration(hours: 2)),
            exitState: CountdownRunning(
              engineNow.add(const Duration(minutes: 10)),
            ),
          ),
        ),
      );

      expect(find.textContaining('encore 10 min'), findsOneWidget);
      await tapVisible(tester, find.text('Annuler la sortie'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Annuler la sortie'));
      await tester.pumpAndSettle();

      expect(api.calls, contains('cancelExit youtube'));
    });
  });

  group('settings', () {
    testWidgets('Mon VPN: without a lock, a choice applies at once', (
      tester,
    ) async {
      await pumpApp(tester, api: api, events: events);
      await goTo(tester, 'Réglages');
      expect(chip(tester, 'surfshark').selected, isTrue);

      await tapVisible(tester, find.byKey(const ValueKey('vpn-mullvad')));
      await tester.pumpAndSettle();

      expect(api.calls, contains('setVpn mullvad'));
      expect(chip(tester, 'mullvad').selected, isTrue);
      expect(chip(tester, 'surfshark').selected, isFalse);
      expect(find.byKey(const ValueKey('vpn-cancel')), findsNothing);
    });

    testWidgets('Mon VPN: under a lock, the change is confirmed, waits and '
        'can be cancelled', (tester) async {
      api
        ..currentStatus = engineStatus(blockCount: 1, lockedBlockCount: 1)
        ..vpnWaits = true;
      await pumpApp(tester, api: api, events: events);
      await goTo(tester, 'Réglages');

      await tapVisible(tester, find.byKey(const ValueKey('vpn-mullvad')));
      await tester.pumpAndSettle();
      expect(
        find.textContaining(formatDuration(kLockedVpnChangeDelay)),
        findsOneWidget,
      );
      await tester.tap(find.text('Retour'));
      await tester.pumpAndSettle();
      expect(api.calls, isNot(contains('setVpn mullvad')));

      await tapVisible(tester, find.byKey(const ValueKey('vpn-mullvad')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('vpn-confirm')));
      await tester.pumpAndSettle();
      expect(api.calls, contains('setVpn mullvad'));
      expect(chip(tester, 'surfshark').selected, isTrue);
      expect(find.textContaining('Mullvad'), findsWidgets);
      expect(find.textContaining('sera autorisé le'), findsOneWidget);

      await tapVisible(tester, find.byKey(const ValueKey('vpn-cancel')));
      await tester.pumpAndSettle();
      expect(api.calls, contains('cancelVpnChange'));
      expect(find.textContaining('sera autorisé le'), findsNothing);
    });

    testWidgets('Mon VPN: a refusal is shown, a degraded engine is '
        'read-only', (tester) async {
      await pumpApp(tester, api: api, events: events);
      await goTo(tester, 'Réglages');
      api.nextError = ApiException(
        409,
        ApiError(ErrorCodes.invalidVpn, 'VPN refusé pour l’essai.'),
      );
      await tapVisible(tester, find.byKey(const ValueKey('vpn-mullvad')));
      await tester.pumpAndSettle();
      expect(find.textContaining('VPN refusé'), findsOneWidget);

      events.emit(StateChanged(engineStatus(mode: EngineMode.degraded)));
      await tester.pumpAndSettle();
      expect(chip(tester, 'mullvad').onSelected, isNull);
    });

    testWidgets('the launch at login is switched on', (tester) async {
      final login = FakeLoginItem();
      await pumpApp(tester, api: api, events: events, loginItem: login);
      await goTo(tester, 'Réglages');

      await tapVisible(tester, find.byKey(const ValueKey('login-item')));
      await tester.pumpAndSettle();

      expect(login.enabled, isTrue);
      final tile = find.byKey(const ValueKey('login-item'));
      expect(tester.widget<SwitchListTile>(tile).value, isTrue);
    });
  });
}
