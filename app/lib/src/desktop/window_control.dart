import 'package:flutter/services.dart';

/// The main window, driven through the runner's `verroudns/window` channel
/// (`windows/runner/flutter_window.cpp`, `macos/Runner/MainFlutterWindow.swift`).
/// Closing the window only hides it: the app lives on in the tray.
abstract interface class WindowControl {
  Future<void> show();
  Future<void> hide();

  /// Quits the app. The engine keeps blocking: the app is only a client.
  Future<void> quit();
}

final class ChannelWindowControl implements WindowControl {
  const ChannelWindowControl();

  static const _channel = MethodChannel('verroudns/window');

  @override
  Future<void> show() => _call('show');

  @override
  Future<void> hide() => _call('hide');

  @override
  Future<void> quit() => _call('quit');

  static Future<void> _call(String method) async {
    try {
      await _channel.invokeMethod<void>(method);
    } on MissingPluginException {
      // Runner without the channel (tests, other platforms): nothing to do.
    }
  }
}
