import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// A [Socket] over a [RawSocket] (in practice a [RawSecureSocket]).
///
/// Why: `SecureSocket.secure` detaches the raw socket from its [Socket], so
/// a TLS handshake that never completes (a peer that accepts TCP and stays
/// silent, decision 006 §8) can no longer be closed: `Socket.destroy` does
/// nothing and the descriptor leaks for good (2026-12-21, the engine ran out
/// of descriptors). `BootstrapConnector` does the handshake itself with
/// [RawSecureSocket.secure], keeps the [RawSocket] to close it on timeout,
/// and hands this adapter to `HttpClient`, which accepts any [Socket].
///
/// Mirrors what `dart:io` does for its own sockets: one `read()` per read
/// event, reads paused with the listener, writes buffered until the next
/// write event.
final class RawSocketAdapter extends Stream<Uint8List> implements Socket {
  RawSocketAdapter(this._raw) {
    _incoming = StreamController<Uint8List>(
      sync: true,
      onPause: () => _setReading(enabled: false),
      onResume: () => _setReading(enabled: true),
      onCancel: () => _setReading(enabled: false),
    );
    // Nothing is read until someone listens: no data is lost.
    _raw.readEventsEnabled = false;
    _raw.writeEventsEnabled = false;
    _events = _raw.listen(
      _onEvent,
      onError: _onError,
      onDone: _onClosed,
      cancelOnError: true,
    );
    _sink = IOSink(_RawConsumer(this));
  }

  final RawSocket _raw;
  late final StreamController<Uint8List> _incoming;
  late final StreamSubscription<RawSocketEvent> _events;
  late final IOSink _sink;
  bool _listened = false;
  bool _destroyed = false;

  /// Bytes waiting for the next write event, and who waits for them.
  Uint8List? _pending;
  int _pendingOffset = 0;
  Completer<void>? _drained;

  // --- Incoming bytes -----------------------------------------------------

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final subscription = _incoming.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
    _listened = true;
    _setReading(enabled: true);
    return subscription;
  }

  void _setReading({required bool enabled}) {
    if (_destroyed) return;
    _raw.readEventsEnabled = enabled && _listened && !_incoming.isPaused;
  }

  void _onEvent(RawSocketEvent event) {
    switch (event) {
      case RawSocketEvent.read:
        final data = _raw.read();
        if (data != null && !_incoming.isClosed) _incoming.add(data);
      case RawSocketEvent.write:
        _writePending();
      case RawSocketEvent.readClosed:
        if (!_incoming.isClosed) unawaited(_incoming.close());
      case RawSocketEvent.closed:
        _onClosed();
    }
  }

  void _onError(Object error, StackTrace stackTrace) {
    if (!_incoming.isClosed) {
      _incoming.addError(error, stackTrace);
      unawaited(_incoming.close());
    }
    _failWrites(error, stackTrace);
    destroy();
  }

  void _onClosed() {
    if (!_incoming.isClosed) unawaited(_incoming.close());
    _failWrites(const SocketException.closed(), StackTrace.current);
  }

  // --- Outgoing bytes -----------------------------------------------------

  /// Writes [data]; completes once the socket took all of it.
  Future<void> _write(List<int> data) {
    if (_destroyed) return Future.error(const SocketException.closed());
    final bytes = data is Uint8List ? data : Uint8List.fromList(data);
    final written = _raw.write(bytes);
    if (written == bytes.length) return Future.value();
    _pending = bytes;
    _pendingOffset = written;
    _raw.writeEventsEnabled = true;
    return (_drained = Completer<void>()).future;
  }

  void _writePending() {
    final pending = _pending;
    if (pending == null || _destroyed) return;
    _pendingOffset += _raw.write(pending, _pendingOffset);
    if (_pendingOffset < pending.length) {
      _raw.writeEventsEnabled = true;
      return;
    }
    _pending = null;
    final drained = _drained;
    _drained = null;
    drained?.complete();
  }

  void _failWrites(Object error, StackTrace stackTrace) {
    _pending = null;
    final drained = _drained;
    _drained = null;
    if (drained != null && !drained.isCompleted) {
      drained.completeError(error, stackTrace);
    }
  }

  /// End of the outgoing stream: half-close, as `Socket.close` does.
  void _closeWrite() {
    if (_destroyed) return;
    try {
      _raw.shutdown(SocketDirection.send);
    } on Object {
      // Already closed.
    }
  }

  @override
  void destroy() {
    if (_destroyed) return;
    _destroyed = true;
    _failWrites(const SocketException.closed(), StackTrace.current);
    unawaited(_events.cancel());
    unawaited(_raw.close().then((_) {}, onError: (Object _) {}));
    if (!_incoming.isClosed) unawaited(_incoming.close());
  }

  // --- Socket -------------------------------------------------------------

  @override
  InternetAddress get address => _raw.address;

  @override
  int get port => _raw.port;

  @override
  InternetAddress get remoteAddress => _raw.remoteAddress;

  @override
  int get remotePort => _raw.remotePort;

  @override
  bool setOption(SocketOption option, bool enabled) =>
      _raw.setOption(option, enabled);

  @override
  Uint8List getRawOption(RawSocketOption option) => _raw.getRawOption(option);

  @override
  void setRawOption(RawSocketOption option) => _raw.setRawOption(option);

  // --- IOSink, delegated --------------------------------------------------

  @override
  Encoding get encoding => _sink.encoding;

  @override
  set encoding(Encoding value) => _sink.encoding = value;

  @override
  void add(List<int> data) => _sink.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _sink.addError(error, stackTrace);

  @override
  Future<void> addStream(Stream<List<int>> stream) => _sink.addStream(stream);

  @override
  Future<void> flush() => _sink.flush();

  @override
  Future<void> close() => _sink.close();

  @override
  Future<void> get done => _sink.done;

  @override
  void write(Object? object) => _sink.write(object);

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _sink.writeAll(objects, separator);

  @override
  void writeln([Object? object = '']) => _sink.writeln(object);

  @override
  void writeCharCode(int charCode) => _sink.writeCharCode(charCode);
}

/// What the [IOSink] of a [RawSocketAdapter] writes to.
final class _RawConsumer implements StreamConsumer<List<int>> {
  _RawConsumer(this._socket);

  final RawSocketAdapter _socket;

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      await _socket._write(chunk);
    }
  }

  @override
  Future<void> close() async => _socket._closeWrite();
}
