import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';

/// One app at a time for each user: the first one listens on a loopback
/// port; a second one asks it to show its window (unless it was itself
/// launched hidden), then quits. Several tray icons would be confusing
/// (manual launch after the one at login).
///
/// Loopback ports are shared by every session of the machine (fast user
/// switching): the port depends on the user, and the messages carry the
/// user, so the app of another user never answers.
final class SingleInstance {
  SingleInstance._(this._server);

  /// Port of the first instance of [user] (not the API's).
  static int portFor(String user) =>
      (kVerrouDev ? 49400 : 48900) + int.parse(user, radix: 16) % 500;

  /// The current user, as a short stable key: FNV-1a of the home folder.
  static String currentUser([Map<String, String>? environment]) {
    final env = environment ?? Platform.environment;
    final home = env['USERPROFILE'] ?? env['HOME'] ?? '';
    var hash = 0x811c9dc5;
    for (final unit in home.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16);
  }

  static String _showRequest(String user) => 'verroudns-app:show $user';

  /// From a second instance launched hidden (`--hidden`, at login): the
  /// first one is told about it but its window stays as it is (macOS may
  /// have reopened the app itself before the login item ran).
  static String _presentRequest(String user) => 'verroudns-app:present $user';
  static String _reply(String user) => 'verroudns-app:ok $user';

  /// `null` when the port belongs to another program.
  final ServerSocket? _server;

  /// Becomes the first instance, or returns `null` when another one
  /// answered (it was asked to show its window, unless [hidden]). When the
  /// port is taken by something else, the app runs anyway (returns an
  /// instance that does not listen).
  static Future<SingleInstance?> acquire({
    required void Function() onShowRequested,
    bool hidden = false,
    String? user,
    int? port,
  }) async {
    final me = user ?? currentUser();
    final at = port ?? portFor(me);
    try {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, at);
      server.listen((socket) => unawaited(_serve(socket, me, onShowRequested)));
      return SingleInstance._(server);
    } on SocketException {
      final request = hidden ? _presentRequest(me) : _showRequest(me);
      if (await _askFirstInstance(at, request, _reply(me))) return null;
      return SingleInstance._(null);
    }
  }

  Future<void> release() async {
    await _server?.close();
  }

  static Future<void> _serve(
    Socket socket,
    String user,
    void Function() onShow,
  ) async {
    try {
      final line = await utf8.decoder
          .bind(socket)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 2));
      if (line == _showRequest(user) || line == _presentRequest(user)) {
        socket.writeln(_reply(user));
        await socket.flush();
        if (line == _showRequest(user)) onShow();
      }
    } on Object {
      // Not one of ours: ignore.
    } finally {
      socket.destroy();
    }
  }

  static Future<bool> _askFirstInstance(
    int port,
    String request,
    String reply,
  ) async {
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(seconds: 2),
      );
      try {
        socket.writeln(request);
        await socket.flush();
        final line = await utf8.decoder
            .bind(socket)
            .transform(const LineSplitter())
            .first
            .timeout(const Duration(seconds: 2));
        return line == reply;
      } finally {
        socket.destroy();
      }
    } on Object {
      return false;
    }
  }
}
