import 'dart:async';
import 'dart:io';

/// A local server whose port may be taken by another program: the bind is
/// logged, reported to [onError] (shown in the status) and tried again every
/// [retryEvery], so that one busy port never stops the engine.
final class RetryingListener<S extends Object> {
  RetryingListener({
    required this.name,
    required this.port,
    required this.open,
    required this.shut,
    required this.log,
    required this.onError,
    this.retryEvery,
  });

  /// French name in the log and the status (« DNS local »).
  final String name;
  final int port;

  /// Binds the server; a [SocketException] means the port is not available.
  /// The server calls `lost` when its socket closed by itself: it is then
  /// opened again.
  final Future<S> Function(void Function() lost) open;
  final Future<void> Function(S server) shut;
  final void Function(String message) log;

  /// The current problem, `null` once the server listens.
  final void Function(String? error) onError;

  /// `null`: the first bind is the only one (dry run).
  final Duration? retryEvery;

  S? _server;
  Timer? _timer;
  bool _closed = false;
  String? _lastError;

  /// The running server, `null` while its port is taken.
  S? get server => _server;

  String? get lastError => _lastError;

  /// `false` when the bind failed and no retry is wanted.
  Future<bool> start() async {
    if (await _bind()) return true;
    if (retryEvery == null) return false;
    _retryLater();
    return true;
  }

  void _retryLater() {
    final delay = retryEvery;
    if (_closed || delay == null) return;
    _timer = Timer(delay, () async {
      if (!await _bind()) _retryLater();
    });
  }

  Future<bool> _bind() async {
    try {
      final server = await open(_onLost);
      if (_closed) {
        await shut(server);
        return true;
      }
      _server = server;
      if (_lastError != null) log('$name : port $port enfin disponible.');
      _lastError = null;
      onError(null);
      return true;
    } on SocketException catch (e) {
      final message =
          'port $port indisponible (${e.osError?.message ?? e.message})';
      if (message != _lastError) {
        final next = switch (retryEvery) {
          final delay? => ' ; nouvel essai toutes les ${delay.inSeconds} s',
          null => '',
        };
        log('$name : $message$next.');
      }
      _lastError = message;
      onError('$name : $message');
      return false;
    }
  }

  Future<void> _onLost() async {
    final lost = _server;
    if (_closed || lost == null) return;
    _server = null;
    log('$name : écoute interrompue par le système, réouverture.');
    await shut(lost);
    if (_closed) return;
    if (!await _bind()) _retryLater();
  }

  Future<void> close() async {
    _closed = true;
    _timer?.cancel();
    final server = _server;
    _server = null;
    if (server != null) await shut(server);
  }
}
