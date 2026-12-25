import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/desktop/tray.dart';
import 'package:verroudns_app/src/state/navigation.dart';
import 'package:verroudns_app/src/state/notifications.dart';
import 'package:verroudns_app/src/state/providers.dart';
import 'package:verroudns_app/src/ui/blocks_page.dart';
import 'package:verroudns_app/src/ui/settings_page.dart';
import 'package:verroudns_app/src/ui/status_page.dart';
import 'package:verroudns_app/src/ui/widgets.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// The app: French, light or dark like the system.
class VerrouApp extends StatelessWidget {
  const VerrouApp({super.key});

  static const _seed = Color(0xFF1F5F8B);

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: appTitle,
    debugShowCheckedModeBanner: false,
    locale: const Locale('fr', 'FR'),
    supportedLocales: const [Locale('fr', 'FR')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    theme: ThemeData(colorSchemeSeed: _seed),
    darkTheme: ThemeData(colorSchemeSeed: _seed, brightness: Brightness.dark),
    // The warnings sit above the navigator, so that they stay visible on
    // every route, the block editor included.
    builder: (context, child) => Column(
      children: [
        const Material(child: _NotificationBanner()),
        Expanded(child: child ?? const SizedBox.shrink()),
      ],
    ),
    home: const HomeShell(),
  );
}

/// Navigation rail and the selected screen.
class HomeShell extends ConsumerWidget {
  const HomeShell({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tab = ref.watch(homeTabProvider);
    return Scaffold(
      body: Row(
        children: [
          NavigationRail(
            selectedIndex: tab.index,
            labelType: NavigationRailLabelType.all,
            leading: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Icon(
                Icons.lock_outline,
                size: 32,
                color: Theme.of(context).colorScheme.primary,
              ),
            ),
            onDestinationSelected: (i) =>
                ref.read(homeTabProvider.notifier).select(HomeTab.values[i]),
            destinations: const [
              NavigationRailDestination(
                icon: Icon(Icons.monitor_heart_outlined),
                selectedIcon: Icon(Icons.monitor_heart),
                label: Text('Statut'),
              ),
              NavigationRailDestination(
                icon: Icon(Icons.block_outlined),
                selectedIcon: Icon(Icons.block),
                label: Text('Blocs'),
              ),
              NavigationRailDestination(
                icon: Icon(Icons.settings_outlined),
                selectedIcon: Icon(Icons.settings),
                label: Text('Réglages'),
              ),
            ],
          ),
          const VerticalDivider(width: 1),
          Expanded(
            child: Column(
              children: [
                const _EngineBanner(),
                Expanded(
                  child: switch (tab) {
                    HomeTab.status => const StatusPage(),
                    HomeTab.blocks => const BlocksPage(),
                    HomeTab.settings => const SettingsPage(),
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Problems every screen must show: engine unreachable, build mismatch.
class _EngineBanner extends ConsumerWidget {
  const _EngineBanner();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Only what the banner shows: not rebuilt at every status poll.
    final (:error, :known, :buildMode, :uninstalling) = ref.watch(
      statusProvider.select(
        (s) => (
          error: s.error?.message,
          known: s.status != null,
          buildMode: s.status?.buildMode,
          uninstalling: s.status?.uninstalling ?? false,
        ),
      ),
    );
    final notices = <Widget>[
      if (error != null)
        Notice(
          'Moteur injoignable : $error'
          '${known ? ' Dernier état connu affiché.' : ''}',
          kind: NoticeKind.error,
          action: TextButton(
            onPressed: () => ref.read(statusProvider.notifier).refresh(),
            child: const Text('Réessayer'),
          ),
        ),
      if (buildMode != null && buildMode != kBuildModeLabel)
        Notice(
          'Le moteur est un build « $buildMode » et l’app un build '
          '« $kBuildModeLabel ». Utilisez les mêmes (en développement : '
          '--dart-define=VERROU_DEV=true).',
          kind: NoticeKind.warning,
        ),
      if (uninstalling)
        const Notice('Le moteur se désinstalle.', kind: NoticeKind.warning),
    ];
    if (notices.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
      child: Column(children: notices),
    );
  }
}

/// The warnings before a change (proposal §3.5), on every screen and
/// route.
class _NotificationBanner extends ConsumerWidget {
  const _NotificationBanner();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notifications = ref.watch(notificationsProvider);
    if (notifications.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
      child: Column(
        children: [
          for (final n in notifications)
            // Ticking: the text says how long is left.
            Ticking(
              key: ValueKey('notification-${n.key}'),
              builder: (_) => Notice(
                notificationMessage(
                  n,
                  ref
                      .read(statusProvider)
                      .engineNow(ref.read(monotonicClockProvider)()),
                ),
                action: TextButton(
                  onPressed: () =>
                      ref.read(notificationsProvider.notifier).dismiss(n),
                  child: const Text('OK'),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
