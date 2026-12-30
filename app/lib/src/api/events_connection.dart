import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:verroudns_app/src/api/credentials.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// The WebSocket `/v1/events` (PLAN §6): engine events in, challenge
/// keystrokes out.
abstract interface class EngineEventsConnection {
  /// Every event of the engine (broadcast).
  Stream<EngineEvent> get events;

  /// `true` when connected, `false` when the link is lost (broadcast).
  Stream<bool> get connectionChanges;

  bool get isConnected;

  /// Sends one challenge event. Returns `false` when not connected: the
  /// event is dropped, and the caller must not echo the keystroke.
  bool send(ChallengeCommand command);

  /// Opens the link, and keeps opening it again when it drops.
  void start();

  Future<void> close();
}

/// [EngineEventsConnection] with `dart:io`, reconnecting with a growing
/// delay (1 s to [maxRetryDelay]).
final class WebSocketEventsConnection implements EngineEventsConnection {
  WebSocketEventsConnection(
    this._credentials, {
    this.maxRetryDelay = const Duration(seconds: 5),
    this.connectTimeout = const Duration(seconds: 10),
    void Function(String message)? log,
  }) : _log = log ?? ((_) {});

  final CredentialsSource _credentials;
  final Duration maxRetryDelay;
  final Duration connectTimeout;
  final void Function(String message) _log;

  /// Never through a proxy from HTTP_PROXY: it would see the token.
  final _http = HttpClient()..findProxy = ((_) => 'DIRECT');
  final _events = StreamController<EngineEvent>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  WebSocket? _socket;
  Timer? _retry;
  var _retryDelay = const Duration(seconds: 1);
  var _started = false;
  var _closed = false;

  @override
  Stream<EngineEvent> get events => _events.stream;

  @override
  Stream<bool> get connectionChanges => _connection.stream;

  @override
  bool get isConnected => _socket != null;

  @override
  void start() {
    if (_started || _closed) return;
    _started = true;
    unawaited(_connect());
  }

  @override
  bool send(ChallengeCommand command) {
    final socket = _socket;
    if (socket == null) return false;
    socket.add(jsonEncode(command.toJson()));
    return true;
  }

  Future<void> _connect() async {
    if (_closed) return;
    Future<WebSocket>? opening;
    try {
      final credentials = _credentials.read();
      opening = WebSocket.connect(
        'ws://127.0.0.1:${credentials.port}$kEventsPath',
        headers: {
          HttpHeaders.authorizationHeader: 'Bearer ${credentials.token}',
        },
        customClient: _http,
      );
      final socket = await opening.timeout(connectTimeout);
      if (_closed) {
        await socket.close();
        return;
      }
      _socket = socket;
      _retryDelay = const Duration(seconds: 1);
      _connection.add(true);
      socket.listen(
        _onMessage,
        onDone: _onLost,
        onError: (Object e) => _log('WebSocket : $e'),
        cancelOnError: false,
      );
    } on Object catch (e) {
      _log('WebSocket : connexion impossible ($e)');
      // Open after all, but too late: nobody would ever close it.
      opening?.then((socket) => socket.close()).ignore();
      _scheduleRetry();
    }
  }

  void _onMessage(Object? message) {
    // A message can still arrive while close() waits for the socket.
    if (_closed || message is! String) return;
    try {
      _events.add(
        EngineEvent.fromJson(asJsonMap(jsonDecode(message), 'event')),
      );
    } on FormatException catch (e) {
      _log('WebSocket : message illisible ($e)');
    }
  }

  void _onLost() {
    if (_socket == null) return;
    _socket = null;
    if (!_closed) _connection.add(false);
    _scheduleRetry();
  }

  void _scheduleRetry() {
    if (_closed) return;
    _retry?.cancel();
    _retry = Timer(_retryDelay, () => unawaited(_connect()));
    final doubled = _retryDelay * 2;
    _retryDelay = doubled > maxRetryDelay ? maxRetryDelay : doubled;
  }

  @override
  Future<void> close() async {
    _closed = true;
    _retry?.cancel();
    final socket = _socket;
    _socket = null;
    await socket?.close();
    _http.close(force: true);
    await _events.close();
    await _connection.close();
  }
}
