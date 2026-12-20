import 'dart:math';

import 'package:meta/meta.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/net/bootstrap_connector.dart';
import 'package:verroudns_daemon/src/net/io_http_transport.dart';

/// The engine's access to the NextDNS API (injectable for tests).
abstract interface class NextDnsGateway {
  bool get hasApiKey;

  /// Sets the key used from now on (`null`: none).
  void useApiKey(String? apiKey);

  /// Checks that [apiKey] is accepted. Throws [NextDnsException]
  /// ([NextDnsAccessDenied] for a wrong key, [NextDnsNetworkError] when the
  /// API cannot be reached).
  Future<void> verifyKey(String apiKey);

  /// One reconciliation cycle (see [ProfileSync.sync]).
  Future<SyncOutcome> sync({
    required String? profileId,
    required Map<String, bool> desired,
  });

  /// Whether the API gives any HTTP answer (401/403 included): proof that
  /// Internet is reachable (option 3).
  Future<bool> probe();

  /// Addresses of `api.nextdns.io`, resolved through the DoH tunnel.
  void useApiAddresses(List<String> addresses);

  void close();
}

/// Real gateway: `api.nextdns.io` reached by IP with SNI (decision 004),
/// never through the system DNS.
final class NextDnsApiGateway implements NextDnsGateway {
  NextDnsApiGateway({
    required this.profileName,
    this.onServerTime,
    Random? random,
    this.debugLog,
    HttpTransport? transport,
    @visibleForTesting this._transportFactory,
  }) : _random = random ?? Random(),
       _injectedTransport = transport;

  static const apiHost = 'api.nextdns.io';

  final String profileName;
  final void Function(DateTime serverTime)? onServerTime;

  /// Optional debug sink for per-request HTTP traces (method, path, status and
  /// duration; never keys, headers or bodies).
  final void Function(String message)? debugLog;
  final Random _random;
  final HttpTransport? _injectedTransport;
  final ClosableHttpTransport Function(List<String> addresses)?
  _transportFactory;

  String? _apiKey;
  List<String> _addresses = const [];
  ClosableHttpTransport? _transport;

  @override
  bool get hasApiKey => _apiKey != null;

  @override
  void useApiKey(String? apiKey) => _apiKey = apiKey;

  @override
  void useApiAddresses(List<String> addresses) {
    if (addresses.isEmpty || _sameList(addresses, _addresses)) return;
    _addresses = List.unmodifiable(addresses);
    // Not forced: a request in flight (the key check of `setup`, right after
    // the install refreshed the addresses) must finish, not fail with
    // "connection cancelled" (seen on a real Mac on 2026-12-16).
    _transport?.close(force: false);
    _transport = null;
  }

  @override
  Future<void> verifyKey(String apiKey) async {
    await _client(apiKey, RetryPolicy.none).listProfiles();
  }

  @override
  Future<SyncOutcome> sync({
    required String? profileId,
    required Map<String, bool> desired,
  }) async {
    final key = _apiKey;
    if (key == null) throw StateError('No NextDNS API key');
    return await ProfileSync(
      _client(key, const RetryPolicy()),
      profileName: profileName,
    ).sync(profileId: profileId, desired: desired);
  }

  @override
  Future<bool> probe() async {
    // Any key works for a probe: a wrong one still gets an HTTP answer.
    try {
      await _client(_apiKey ?? 'probe', RetryPolicy.none).listProfiles();
      return true;
    } on NextDnsNetworkError {
      return false;
    } on NextDnsException {
      return true;
    }
  }

  NextDnsClient _client(String apiKey, RetryPolicy retryPolicy) =>
      NextDnsClient(
        transport: _ensureTransport(),
        apiKey: apiKey,
        retryPolicy: retryPolicy,
        random: _random,
        onServerTime: onServerTime,
      );

  HttpTransport _ensureTransport() {
    final HttpTransport base;
    if (_injectedTransport case final injected?) {
      base = injected;
    } else {
      if (_addresses.isEmpty) {
        throw NextDnsNetworkError('No known address for $apiHost yet');
      }
      // Picked again at each request: a client that outlives an address
      // change (a sync sends several requests) must not reuse the closed
      // transport ("Bad state: Client is closed", CI on 2026-12-16).
      base = _CurrentTransport(_currentTransport);
    }
    final log = debugLog;
    return log == null ? base : _LoggingHttpTransport(base, log);
  }

  ClosableHttpTransport _currentTransport() =>
      _transport ??= (_transportFactory ?? _bootstrapTransport)(_addresses);

  ClosableHttpTransport _bootstrapTransport(List<String> addresses) =>
      IoHttpTransport(
        connectionFactory: BootstrapConnector(
          addresses: addresses,
          debugLog: debugLog,
        ).call,
      );

  @override
  void close() {
    _transport?.close();
    _transport = null;
  }

  static bool _sameList(List<String> a, List<String> b) =>
      a.length == b.length &&
      [for (var i = 0; i < a.length; i++) a[i] == b[i]].every((x) => x);
}

/// Sends each request through the gateway's transport of the moment.
final class _CurrentTransport implements HttpTransport {
  _CurrentTransport(this._current);

  final HttpTransport Function() _current;

  @override
  Future<HttpReply> send(HttpCall call) => _current().send(call);
}

/// Emits one debug line per HTTP request without ever logging keys, headers,
/// query strings or bodies.
final class _LoggingHttpTransport implements HttpTransport {
  _LoggingHttpTransport(this._inner, this._debugLog);

  final HttpTransport _inner;
  final void Function(String message) _debugLog;

  @override
  Future<HttpReply> send(HttpCall call) async {
    final watch = Stopwatch()..start();
    try {
      final reply = await _inner.send(call);
      watch.stop();
      _debugLog(
        '${call.method} ${call.url.path} -> ${reply.statusCode} '
        '(${watch.elapsedMilliseconds} ms)',
      );
      return reply;
    } on Object catch (e) {
      watch.stop();
      final detail = e is TransportException ? e.message : '$e';
      _debugLog(
        '${call.method} ${call.url.path} failed '
        '(${watch.elapsedMilliseconds} ms): ${e.runtimeType}: $detail',
      );
      rethrow;
    }
  }
}
