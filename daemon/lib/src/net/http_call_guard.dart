import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// Keeps the stray errors of an [HttpClient] away from the process.
///
/// `HttpClient` throws from its own socket callbacks when a server sends an
/// answer nobody asked for (a second answer, or `103 Early Hints` before the
/// real one). No caller can catch that: the error reaches the zone where the
/// connection was opened, and ends the process if it is the root zone. Every
/// use of one client therefore goes through [run].
final class HttpErrorZone {
  /// [onStrayError] is told about each of these errors. The connection it
  /// comes from can no longer be trusted, but is not known: stop using the
  /// client.
  HttpErrorZone(void Function(Object error) onStrayError)
    : _zone = runZonedGuarded(
        () => Zone.current,
        (error, _) => onStrayError(error),
      )!;

  final Zone _zone;

  /// Runs [body] inside the zone. Its result comes out through a completer:
  /// a future does not carry an error from one error zone to another.
  Future<T> run<T>(Future<T> Function() body) {
    final result = Completer<T>();
    _zone.run(
      () => unawaited(
        Future.sync(body).then(result.complete, onError: result.completeError),
      ),
    );
    return result.future;
  }
}

/// The request and the answer of one call, to give up on them at any moment:
/// even before the request exists, or in the middle of the body.
final class AbortableHttpCall {
  HttpClientRequest? _request;

  /// Cancelled by [_stopReading].
  // ignore: cancel_subscriptions
  StreamSubscription<List<int>>? _reading;
  late final _body = Completer<Uint8List>();
  bool _aborted = false;

  void started(HttpClientRequest request) {
    _request = request;
    if (_aborted) request.abort();
  }

  /// Reads the body of [response]. Throws the result of [tooLarge] as soon as
  /// it is longer than [maxBytes].
  Future<Uint8List> readBody(
    HttpClientResponse response, {
    required int? maxBytes,
    required Exception Function() tooLarge,
  }) {
    final bytes = BytesBuilder(copy: false);
    // Not `await for`: it could not be given up while waiting for a chunk.
    _reading = response.listen(
      (chunk) {
        if (_body.isCompleted) return;
        bytes.add(chunk);
        if (maxBytes != null && bytes.length > maxBytes) {
          bytes.clear();
          _stopReading(tooLarge());
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!_body.isCompleted) _body.completeError(error, stack);
      },
      onDone: () {
        if (!_body.isCompleted) _body.complete(bytes.takeBytes());
      },
      cancelOnError: true,
    );
    if (_aborted) abort();
    return _body.future;
  }

  /// Closes the connection of the call, unless it is already over.
  void abort() {
    _aborted = true;
    // Does nothing once the headers of the answer were received...
    _request?.abort();
    // ...then only this closes the socket.
    _stopReading(const HttpException('Request has been aborted'));
  }

  void _stopReading(Exception reason) {
    final reading = _reading;
    _reading = null;
    if (reading == null || _body.isCompleted) return;
    unawaited(reading.cancel().then((_) {}, onError: (Object _) {}));
    _body.completeError(reason);
  }
}
