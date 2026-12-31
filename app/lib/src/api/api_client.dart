import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:verroudns_app/src/api/credentials.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// The local API of the engine (PLAN §6), as the app sees it. The app never
/// touches the system or the state files: everything goes through here.
/// Every failure is an [ApiException] (status 0: engine unreachable).
abstract interface class VerrouApi {
  Future<EngineStatus> status();
  Future<List<BlockTemplate>> templates();
  Future<List<BlockView>> blocks();
  Future<BlockView> createBlock(CreateBlockRequest request);
  Future<BlockView> updateBlock(String id, UpdateBlockRequest request);
  Future<void> deleteBlock(String id);

  /// Every block, without its lock.
  Future<BlockExportBundle> exportBlocks();

  /// Adds the blocks of an export; the existing ones never change. With
  /// `dryRun`, only answers what it would do.
  Future<BlockImportResult> importBlocks(BlockImportRequest request);

  Future<BlockView> lock(String id, LockRequest request);
  Future<BlockView> extendLock(String id, ExtendLockRequest request);

  /// Removes a suspended "during the time ranges" lock, or cancels a
  /// scheduled one.
  Future<void> removeLock(String id);

  /// Starts the early exit of a locked block: the third party's [password]
  /// first when the lock has one, then a text challenge or the countdown.
  Future<ExitStarted> startExit(String id, {String? password});

  /// Cancels the running exit countdown.
  Future<void> cancelExit(String id);

  /// The « Mon VPN » setting.
  Future<VpnView> vpn();

  /// Allows another VPN: at once, or after a delay while a block is locked.
  Future<VpnView> setVpn(SetVpnRequest request);

  /// Drops the waiting change of VPN.
  Future<VpnView> cancelVpnChange();

  void close();
}

/// [VerrouApi] over HTTP on 127.0.0.1, with `dart:io` (no `Origin` header,
/// `Host: 127.0.0.1:<port>`, as the engine requires).
final class HttpVerrouApi implements VerrouApi {
  HttpVerrouApi(this._credentials, {this.timeout = const Duration(seconds: 30)})
    : _http = HttpClient()
        ..userAgent = 'VerrouDNS-App/$kVerrouVersion'
        // Never through a proxy from HTTP_PROXY: it would see the token.
        ..findProxy = ((_) => 'DIRECT');

  final CredentialsSource _credentials;
  final Duration timeout;
  final HttpClient _http;

  @override
  Future<EngineStatus> status() =>
      _json(EngineStatus.fromJson, 'GET', 'status');

  @override
  Future<List<BlockTemplate>> templates() =>
      _json(templateListFromJson, 'GET', 'templates');

  @override
  Future<List<BlockView>> blocks() => _json(blockListFromJson, 'GET', 'blocks');

  @override
  Future<BlockView> createBlock(CreateBlockRequest request) =>
      _json(BlockView.fromJson, 'POST', 'blocks', request.toJson());

  @override
  Future<BlockView> updateBlock(String id, UpdateBlockRequest request) =>
      _json(BlockView.fromJson, 'PATCH', 'blocks/${_id(id)}', request.toJson());

  @override
  Future<void> deleteBlock(String id) => _send('DELETE', 'blocks/${_id(id)}');

  @override
  Future<BlockExportBundle> exportBlocks() =>
      _json(BlockExportBundle.fromEngine, 'GET', 'export/blocks');

  @override
  Future<BlockImportResult> importBlocks(BlockImportRequest request) => _json(
    BlockImportResult.fromJson,
    'POST',
    'import/blocks',
    request.toJson(),
  );

  @override
  Future<BlockView> lock(String id, LockRequest request) => _json(
    BlockView.fromJson,
    'POST',
    'blocks/${_id(id)}/lock',
    request.toJson(),
  );

  @override
  Future<BlockView> extendLock(String id, ExtendLockRequest request) => _json(
    BlockView.fromJson,
    'PATCH',
    'blocks/${_id(id)}/lock',
    request.toJson(),
  );

  @override
  Future<void> removeLock(String id) =>
      _send('DELETE', 'blocks/${_id(id)}/lock');

  @override
  Future<ExitStarted> startExit(String id, {String? password}) => _json(
    ExitStarted.fromJson,
    'POST',
    'blocks/${_id(id)}/exit',
    password == null ? null : ExitRequest(password: password).toJson(),
  );

  @override
  Future<void> cancelExit(String id) =>
      _send('DELETE', 'blocks/${_id(id)}/exit');

  @override
  Future<VpnView> vpn() => _json(VpnView.fromJson, 'GET', 'vpn');

  @override
  Future<VpnView> setVpn(SetVpnRequest request) =>
      _json(VpnView.fromJson, 'PUT', 'vpn', request.toJson());

  @override
  Future<VpnView> cancelVpnChange() => _json(VpnView.fromJson, 'DELETE', 'vpn');

  @override
  void close() => _http.close(force: true);

  static String _id(String id) => Uri.encodeComponent(id);

  /// The reply read by [parse]. An unexpected shape (another version of the
  /// engine, another program on the port) is a failure like the others.
  Future<T> _json<T>(
    T Function(JsonMap json) parse,
    String method,
    String path, [
    JsonMap? body,
  ]) async {
    final json = await _send(method, path, body);
    if (json == null) {
      throw ApiException(
        0,
        ApiError(ErrorCodes.internalError, 'Réponse vide du moteur.'),
      );
    }
    try {
      return parse(json);
    } on Exception {
      throw _unreadable(0);
    }
  }

  Future<JsonMap?> _send(String method, String path, [JsonMap? body]) async {
    final credentials = _credentials.read();
    final url = Uri.parse(
      'http://127.0.0.1:${credentials.port}$kApiPrefix/$path',
    );
    final int status;
    final String text;
    Future<HttpClientRequest>? opening;
    try {
      opening = _http.openUrl(method, url);
      final request = await opening.timeout(timeout);
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer ${credentials.token}',
      );
      if (body != null) {
        final bytes = utf8.encode(jsonEncode(body));
        request.headers.contentType = ContentType.json;
        request
          ..contentLength = bytes.length
          ..add(bytes);
      }
      final response = await request.close().timeout(timeout);
      status = response.statusCode;
      // The inner timeout cancels the stream, which closes the connection;
      // the outer one bounds the whole body.
      text = await utf8
          .decodeStream(response.timeout(timeout))
          .timeout(timeout);
    } on Object catch (e) {
      // Otherwise the request goes on waiting and keeps its socket, one more
      // at every refresh while the engine does not answer.
      opening?.then((request) => request.abort()).ignore();
      throw ApiException(
        0,
        ApiError(
          ErrorCodes.daemonUnreachable,
          'Le moteur VerrouDNS ne répond pas sur 127.0.0.1:${credentials.port} '
          '(est-il lancé ?). Détail : $e',
        ),
      );
    }
    final JsonMap? json;
    try {
      json = text.isEmpty ? null : asJsonMap(jsonDecode(text), 'reply');
    } on FormatException {
      throw _unreadable(status);
    }
    if (status >= 200 && status < 300) return json;
    final ApiError error;
    try {
      error = json != null && json['error'] != null
          ? ApiError.fromJson(json)
          : ApiError(ErrorCodes.internalError, 'Réponse HTTP $status.');
    } on Exception {
      throw _unreadable(status);
    }
    throw ApiException(status, error);
  }

  static ApiException _unreadable(int status) => ApiException(
    status,
    ApiError(ErrorCodes.internalError, 'Réponse illisible du moteur.'),
  );
}
