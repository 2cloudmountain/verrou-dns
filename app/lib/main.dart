import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/app.dart';
import 'package:verroudns_app/src/desktop/desktop_bridge.dart';
import 'package:verroudns_app/src/desktop/single_instance.dart';
import 'package:verroudns_app/src/desktop/tray.dart';
import 'package:verroudns_app/src/desktop/window_control.dart';
import 'package:verroudns_app/src/launch_options.dart';
import 'package:verroudns_app/src/state/providers.dart';

/// VerrouDNS desktop app: a client of the engine's local API (PLAN §2.2).
Future<void> main(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();
  final options = LaunchOptions.parse(
    arguments,
    environment: Platform.environment,
  );
  const window = ChannelWindowControl();

  // A second launch shows the first app's window, then quits. Launched
  // hidden (at login), it leaves that window as it is.
  final instance = await SingleInstance.acquire(
    onShowRequested: () => unawaited(window.show()),
    hidden: options.startHidden,
  );
  if (instance == null) exit(0);

  // macOS shows the window at launch: hide it here. The Windows runner reads
  // --hidden itself, so that the window is not shown after the first frame.
  if (options.startHidden) await window.hide();

  final desktop = Platform.isWindows || Platform.isMacOS;
  runApp(
    ProviderScope(
      // Providers report failures themselves; the status is polled anyway.
      retry: (_, _) => null,
      overrides: [launchOptionsProvider.overrideWithValue(options)],
      child: DesktopBridge(
        tray: desktop ? SystemTrayIcon() : null,
        child: const VerrouApp(),
      ),
    ),
  );
}
