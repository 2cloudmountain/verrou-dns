import 'dart:async';
import 'dart:io';

import 'package:verroudns_daemon/src/net/raw_socket_adapter.dart';

/// Connects to a server by IP address, without any DNS lookup (decision 004).
///
/// Used as `HttpClient.connectionFactory`: for an `https` URL it opens TCP to
/// one of [addresses] and then TLS with the URL host as SNI, so the
/// certificate is checked against the host name, not the IP. Addresses are
/// tried in order; the last one that worked is tried first next time, and
/// addresses that fail or time out are rotated to the back so they do not
/// starve later addresses across queries.
///
/// Plain `http` URLs (tests only) get a plain TCP socket.
final class BootstrapConnector {
  BootstrapConnector({
    required Iterable<String> addresses,
    this.timeoutPerAddress = const Duration(seconds: 2),
    SecurityContext? securityContext,
    this.debugLog,
  }) : _addresses = addresses.map(_parse).toList(),
       _context = securityContext {
    if (_addresses.isEmpty) {
      throw ArgumentError.value(addresses, 'addresses', 'is empty');
    }
  }

  final List<InternetAddress> _addresses;
  final SecurityContext? _context;

  /// Combined TCP + TLS timeout budget for each address attempt.
  final Duration timeoutPerAddress;

  /// Optional debug sink for connection attempts and results.
  final void Function(String message)? debugLog;

  /// Addresses in the order they will be tried.
  List<InternetAddress> get addresses => List.unmodifiable(_addresses);

  /// `HttpClient.connectionFactory` signature. The proxy is ignored.
  Future<ConnectionTask<Socket>> call(
    Uri url,
    String? proxyHost,
    int? proxyPort,
  ) async {
    var cancelled = false;
    void Function()? abortAttempt;
    final socket = _connect(
      url,
      () => cancelled,
      (abort) => abortAttempt = abort,
    );
    return ConnectionTask.fromSocket(socket, () {
      cancelled = true;
      abortAttempt?.call();
    });
  }

  /// Tries each address in turn. The TLS handshake runs on a [RawSocket]
  /// kept here, so a handshake that times out or is cancelled really closes
  /// its socket: with `SecureSocket.secure` it could not be closed and
  /// leaked for good (a peer that accepts TCP and stays silent, 2026-12-21).
  Future<Socket> _connect(
    Uri url,
    bool Function() isCancelled,
    void Function(void Function() abort) onAttempt,
  ) async {
    // Short error -> addresses that failed with it: one readable line in the
    // engine log, even with every address down (2026-12-14).
    final errors = <String, List<String>>{};
    for (final address in List.of(_addresses)) {
      if (isCancelled()) break;
      RawSocket? raw;
      try {
        final attemptWatch = Stopwatch()..start();
        final task = await RawSocket.startConnect(address, url.port);
        onAttempt(task.cancel);
        raw = await task.socket.timeout(
          timeoutPerAddress,
          onTimeout: () {
            task.cancel();
            throw TimeoutException('connect', timeoutPerAddress);
          },
        );
        final connected = raw;
        // Closing the socket frees it, but the handshake future then never
        // completes: the handshake also races this cancellation.
        final abandoned = Completer<RawSocket>();
        // Nobody listens over plain HTTP, or once connected.
        abandoned.future.ignore();
        onAttempt(() {
          unawaited(_closeQuietly(connected));
          if (!abandoned.isCompleted) {
            abandoned.completeError(
              const SocketException('connection cancelled'),
            );
          }
        });
        if (isCancelled()) throw const SocketException('connection cancelled');
        final remaining = timeoutPerAddress - attemptWatch.elapsed;
        if (url.scheme == 'https' && remaining <= Duration.zero) {
          throw TimeoutException('tls', timeoutPerAddress);
        }
        final ready = url.scheme == 'https'
            ? await Future.any<RawSocket>([
                RawSecureSocket.secure(
                  raw,
                  host: url.host,
                  context: _context,
                ).timeout(remaining),
                abandoned.future,
              ])
            : raw;
        if (isCancelled()) throw const SocketException('connection cancelled');
        _prefer(address);
        debugLog?.call(
          'connected ${address.address}:${url.port} (SNI ${url.host}) '
          'in ${attemptWatch.elapsedMilliseconds} ms',
        );
        return RawSocketAdapter(ready);
      } on Object catch (e) {
        if (raw != null) await _closeQuietly(raw);
        if (isCancelled()) break;
        _demote(address);
        debugLog?.call(
          'connect ${address.address}:${url.port} (SNI ${url.host}) '
          'failed: $e',
        );
        (errors[shortConnectError(e)] ??= []).add(address.address);
      }
    }
    final summary = [
      for (final MapEntry(key: error, value: failed) in errors.entries)
        '${failed.join(', ')}: $error',
    ].join('; ');
    throw SocketException(
      isCancelled()
          ? 'connection cancelled'
          : 'no bootstrap address reachable for ${url.host} ($summary)',
    );
  }

  /// Closes the TCP socket under a handshake in progress, which ends it.
  static Future<void> _closeQuietly(RawSocket raw) async {
    try {
      await raw.close();
    } on Object {
      // Already closed.
    }
  }

  void _prefer(InternetAddress address) {
    if (_addresses.first == address) return;
    _addresses
      ..remove(address)
      ..insert(0, address);
  }

  void _demote(InternetAddress address) {
    if (_addresses.length <= 1 || _addresses.last == address) return;
    _addresses
      ..remove(address)
      ..add(address);
  }

  static InternetAddress _parse(String ip) {
    final address = InternetAddress.tryParse(ip);
    if (address == null) {
      throw ArgumentError.value(ip, 'addresses', 'not an IP address');
    }
    return address;
  }
}

/// A connection error without the details repeated for every address
/// (`SocketException: ..., address = ..., port = ...`).
String shortConnectError(Object error) {
  String clean(String text) => text
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAll(RegExp(r'\.$'), '');
  return switch (error) {
    TimeoutException(:final message) => 'timeout ${message ?? ''}'.trim(),
    SocketException(:final osError?) when osError.message.trim().isNotEmpty =>
      '${clean(osError.message)} (${osError.errorCode})',
    SocketException(:final osError?) => 'OS error ${osError.errorCode}',
    SocketException(:final message) => clean(message),
    TlsException(:final type, :final message, :final osError) =>
      '$type: ${clean(message)}'
          '${osError == null ? '' : ' (${clean(osError.message)})'}',
    _ => clean('$error'),
  };
}
