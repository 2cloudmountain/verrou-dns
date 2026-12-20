import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/desktop/tray.dart';
import 'package:verroudns_app/src/state/notifications.dart';
import 'package:verroudns_app/src/state/providers.dart';

/// Ties the tray icon to the window and to the engine's status. Renders
/// [child] only.
class DesktopBridge extends ConsumerStatefulWidget {
  const DesktopBridge({required this.child, this.tray, super.key});

  /// `null`: no tray icon (tests, unsupported systems).
  final TrayIcon? tray;
  final Widget child;

  @override
  ConsumerState<DesktopBridge> createState() => _DesktopBridgeState();
}

class _DesktopBridgeState extends ConsumerState<DesktopBridge> {
  @override
  void initState() {
    super.initState();
    final tray = widget.tray;
    if (tray == null) return;
    final window = ref.read(windowControlProvider);
    unawaited(
      tray.start(
        onOpen: () => unawaited(window.show()),
        onQuit: () => unawaited(_quit(tray)),
      ),
    );
    void update() {
      final notifications = ref.read(notificationsProvider);
      unawaited(
        tray.update(
          trayStatusLine(ref.read(statusProvider)),
          notice: notifications.isEmpty
              ? null
              : trayNotice(notifications.first),
        ),
      );
    }

    ref
      ..listenManual(statusProvider, (_, _) => update(), fireImmediately: true)
      ..listenManual(notificationsProvider, (_, _) => update());
  }

  Future<void> _quit(TrayIcon tray) async {
    await tray.dispose();
    await ref.read(windowControlProvider).quit();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
