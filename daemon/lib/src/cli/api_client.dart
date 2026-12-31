import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';

/// HTTP client of the local API (PLAN §6). Used by the CLI; the Flutter app
/// gets its own on the same DTOs (M7).
final class ApiClient {
  ApiClient({
    required this.port,
    required this._token,
    this.timeout = const Duration(seconds: 60),
  }) : _http = HttpClient()
         ..userAgent = 'VerrouDNS-CLI/$kVerrouVersion'
         // Never through a proxy from HTTP_PROXY: it would see the token.
         ..findProxy = ((_) => 'DIRECT');

  final int port;
  final String _token;
  final Duration timeout;
  final HttpClient _http;

  Future<EngineStatus> status() =>
      _json(EngineStatus.fromJson, 'GET', 'status');

  /// The « Mon VPN » setting.
  Future<VpnView> vpn() => _json(VpnView.fromJson, 'GET', 'vpn');

  Future<VpnView> setVpn(SetVpnRequest request) =>
      _json(VpnView.fromJson, 'PUT', 'vpn', request.toJson());

  Future<VpnView> cancelVpnChange() => _json(VpnView.fromJson, 'DELETE', 'vpn');

  Future<List<BlockTemplate>> templates() =>
      _json(templateListFromJson, 'GET', 'templates');

  Future<List<BlockView>> blocks() => _json(blockListFromJson, 'GET', 'blocks');

  Future<BlockView> block(String id) =>
      _json(BlockView.fromJson, 'GET', 'blocks/${_id(id)}');

  Future<BlockView> createBlock(CreateBlockRequest request) =>
      _json(BlockView.fromJson, 'POST', 'blocks', request.toJson());

  Future<BlockView> updateBlock(String id, UpdateBlockRequest request) =>
      _json(BlockView.fromJson, 'PATCH', 'blocks/${_id(id)}', request.toJson());

  Future<void> deleteBlock(String id) => _send('DELETE', 'blocks/${_id(id)}');

  Future<BlockExportBundle> exportBlocks() =>
      _json(BlockExportBundle.fromEngine, 'GET', 'export/blocks');

  Future<BlockImportResult> importBlocks(BlockImportRequest request) => _json(
    BlockImportResult.fromJson,
    'POST',
    'import/blocks',
    request.toJson(),
  );

  Future<BlockView> lock(String id, LockRequest request) => _json(
    BlockView.fromJson,
    'POST',
    'blocks/${_id(id)}/lock',
    request.toJson(),
  );

  Future<BlockView> extendLock(String id, ExtendLockRequest request) => _json(
    BlockView.fromJson,
    'PATCH',
    'blocks/${_id(id)}/lock',
    request.toJson(),
  );

  /// `DELETE /v1/blocks/{id}/lock`: removes a suspended mode A lock, or
  /// cancels a pending lock.
  Future<BlockView> removeLock(String id) =>
      _json(BlockView.fromJson, 'DELETE', 'blocks/${_id(id)}/lock');

  /// `POST /v1/uninstall`: the engine checks the administrators' token
  /// ([adminToken], from `admin.token`) and the locks, answers, then
  /// uninstalls itself.
  Future<EngineStatus> uninstall({
    required String adminToken,
    bool force = false,
  }) => _json(
    EngineStatus.fromJson,
    'POST',
    'uninstall',
    UninstallRequest(force: force).toJson(),
    {kAdminTokenHeader: adminToken},
  );

  /// `POST /v1/update` (decision 018), with the administrators' token.
  Future<EngineStatus> requestUpdate(
    UpdateRequest request, {
    required String adminToken,
  }) => _json(EngineStatus.fromJson, 'POST', 'update', request.toJson(), {
    kAdminTokenHeader: adminToken,
  });

  /// `DELETE /v1/update`: drops the queued update.
  Future<void> cancelUpdate({required String adminToken}) =>
      _send('DELETE', 'update', null, {kAdminTokenHeader: adminToken});

  void close() => _http.close(force: true);

  static String _id(String id) => Uri.encodeComponent(id);

  /// The reply read by [parse]. An unexpected shape (another program on the
  /// port, another version of the engine) is a failure like the others.
  Future<T> _json<T>(
    T Function(JsonMap json) parse,
    String method,
    String path, [
    JsonMap? body,
    Map<String, String> headers = const {},
  ]) async {
    final json = await _send(method, path, body, headers);
    if (json == null) throw _unreadable(0);
    try {
      return parse(json);
    } on FormatException {
      throw _unreadable(0);
    }
  }

  static ApiException _unreadable(int status) => ApiException(
    status,
    ApiError(ErrorCodes.internalError, 'Réponse illisible du moteur.'),
  );

  Future<JsonMap?> _send(
    String method,
    String path, [
    JsonMap? body,
    Map<String, String> headers = const {},
  ]) async {
    final url = Uri.parse('http://127.0.0.1:$port$kApiPrefix/$path');
    final int status;
    final String text;
    try {
      final request = await _http.openUrl(method, url).timeout(timeout);
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      headers.forEach(request.headers.set);
      if (body != null) {
        final bytes = utf8.encode(jsonEncode(body));
        request.headers.contentType = ContentType.json;
        request
          ..contentLength = bytes.length
          ..add(bytes);
      }
      final response = await request.close().timeout(timeout);
      status = response.statusCode;
      text = await utf8.decodeStream(response).timeout(timeout);
    } on Object catch (e) {
      throw ApiException(
        0,
        ApiError(
          ErrorCodes.daemonUnreachable,
          'Le moteur VerrouDNS ne répond pas sur 127.0.0.1:$port '
          '(est-il lancé ?). Détail : $e',
        ),
      );
    }
    final JsonMap? json;
    final ApiError error;
    try {
      json = text.isEmpty ? null : asJsonMap(jsonDecode(text), 'reply');
      if (status >= 200 && status < 300) return json;
      error = json != null && json['error'] != null
          ? ApiError.fromJson(json)
          : ApiError(ErrorCodes.internalError, 'Réponse HTTP $status.');
    } on FormatException {
      throw _unreadable(status);
    }
    throw ApiException(status, error);
  }
}
