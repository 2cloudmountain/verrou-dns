import 'dart:async';
import 'dart:io';

import 'package:tray_manager/tray_manager.dart';
import 'package:verroudns_app/src/state/providers.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// `VerrouDNS`, or `VerrouDNS (dev)` in development builds.
const String appTitle = kVerrouDev ? 'VerrouDNS (dev)' : 'VerrouDNS';

/// What the tray icon says, in its tooltip and on the first (disabled) line
/// of its menu.
String trayStatusLine(StatusSnapshot snapshot) {
  final status = snapshot.status;
  if (snapshot.isLoading) return _connecting;
  if (!snapshot.isReachable || status == null) return 'Moteur injoignable';
  final active = status.activeBlockCount;
  final locked = status.lockedBlockCount;
  final lockedText = locked > 0
      ? ', $locked ${plural(locked, 'verrouillé', 'verrouillés')}'
      : '';
  return '${modeLabel(status.mode)} · '
      '$active ${plural(active, 'bloc actif', 'blocs actifs')}$lockedText';
}

const _connecting = 'Connexion au moteur…';

/// The tray icon (notification area on Windows, menu bar on macOS).
abstract interface class TrayIcon {
  Future<void> start({
    required void Function() onOpen,
    required void Function() onQuit,
  });

  /// [notice]: the soonest warning (see `notifications.dart`), shown on a
  /// line of its own.
  Future<void> update(String statusLine, {String? notice});

  Future<void> dispose();
}

/// [TrayIcon] with `tray_manager`.
final class SystemTrayIcon with TrayListener implements TrayIcon {
  void Function()? _onOpen;
  void Function()? _onQuit;
  String? _shown;
  String? _shownNotice;

  @override
  Future<void> start({
    required void Function() onOpen,
    required void Function() onQuit,
  }) async {
    _onOpen = onOpen;
    _onQuit = onQuit;
    trayManager.addListener(this);
    await trayManager.setIcon(
      Platform.isWindows
          ? 'assets/tray/tray_icon.ico'
          : 'assets/tray/tray_icon_template.png',
      isTemplate: true,
    );
    await update(_connecting);
  }

  @override
  Future<void> update(String statusLine, {String? notice}) async {
    if (statusLine == _shown && notice == _shownNotice) return;
    _shown = statusLine;
    _shownNotice = notice;
    // The tooltip is not shown by every macOS version: the menu says it too.
    // Windows cuts tooltips at 127 characters.
    final tooltip = '$appTitle — ${notice ?? statusLine}';
    await trayManager.setToolTip(
      tooltip.length > 127 ? '${tooltip.substring(0, 126)}…' : tooltip,
    );
    await trayManager.setContextMenu(
      Menu(
        items: [
          MenuItem(key: 'status', label: statusLine, disabled: true),
          if (notice != null)
            MenuItem(key: 'notice', label: notice, disabled: true),
          MenuItem.separator(),
          MenuItem(key: 'open', label: 'Ouvrir $appTitle'),
          MenuItem.separator(),
          MenuItem(key: 'quit', label: 'Quitter l’app (le blocage continue)'),
        ],
      ),
    );
  }

  @override
  void onTrayIconMouseDown() {
    // Windows: a click opens the window. macOS: the menu, as usual there.
    if (Platform.isWindows) {
      _onOpen?.call();
    } else {
      unawaited(trayManager.popUpContextMenu());
    }
  }

  @override
  void onTrayIconRightMouseDown() => unawaited(trayManager.popUpContextMenu());

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'open':
        _onOpen?.call();
      case 'quit':
        _onQuit?.call();
    }
  }

  @override
  Future<void> dispose() async {
    trayManager.removeListener(this);
    await trayManager.destroy();
  }
}
