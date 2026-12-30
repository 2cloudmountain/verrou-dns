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

  Future<EngineStatus> status() async =>
      EngineStatus.fromJson((await _send('GET', 'status'))!);

  /// The « Mon VPN » setting.
  Future<VpnView> vpn() async => VpnView.fromJson((await _send('GET', 'vpn'))!);

  Future<VpnView> setVpn(SetVpnRequest request) async =>
      VpnView.fromJson((await _send('PUT', 'vpn', request.toJson()))!);

  Future<VpnView> cancelVpnChange() async =>
      VpnView.fromJson((await _send('DELETE', 'vpn'))!);

  Future<List<BlockTemplate>> templates() async =>
      templateListFromJson((await _send('GET', 'templates'))!);

  Future<List<BlockView>> blocks() async =>
      blockListFromJson((await _send('GET', 'blocks'))!);

  Future<BlockView> block(String id) async =>
      BlockView.fromJson((await _send('GET', 'blocks/${_id(id)}'))!);

  Future<BlockView> createBlock(CreateBlockRequest request) async =>
      BlockView.fromJson((await _send('POST', 'blocks', request.toJson()))!);

  Future<BlockView> updateBlock(String id, UpdateBlockRequest request) async =>
      BlockView.fromJson(
        (await _send('PATCH', 'blocks/${_id(id)}', request.toJson()))!,
      );

  Future<void> deleteBlock(String id) => _send('DELETE', 'blocks/${_id(id)}');

  Future<BlockExportBundle> exportBlocks() async =>
      BlockExportBundle.fromEngine(await _send('GET', 'export/blocks'));

  Future<BlockImportResult> importBlocks(BlockImportRequest request) async =>
      BlockImportResult.fromJson(
        (await _send('POST', 'import/blocks', request.toJson()))!,
      );

  Future<BlockView> lock(String id, LockRequest request) async =>
      BlockView.fromJson(
        (await _send('POST', 'blocks/${_id(id)}/lock', request.toJson()))!,
      );

  Future<BlockView> extendLock(String id, ExtendLockRequest request) async =>
      BlockView.fromJson(
        (await _send('PATCH', 'blocks/${_id(id)}/lock', request.toJson()))!,
      );

  /// `DELETE /v1/blocks/{id}/lock`: removes a suspended mode A lock, or
  /// cancels a pending lock.
  Future<BlockView> removeLock(String id) async =>
      BlockView.fromJson((await _send('DELETE', 'blocks/${_id(id)}/lock'))!);

  /// `POST /v1/uninstall`: the engine checks the administrators' token
  /// ([adminToken], from `admin.token`) and the locks, answers, then
  /// uninstalls itself.
  Future<EngineStatus> uninstall({
    required String adminToken,
    bool force = false,
  }) async => EngineStatus.fromJson(
    (await _send('POST', 'uninstall', UninstallRequest(force: force).toJson(), {
      kAdminTokenHeader: adminToken,
    }))!,
  );

  /// `POST /v1/update` (decision 018), with the administrators' token.
  Future<EngineStatus> requestUpdate(
    UpdateRequest request, {
    required String adminToken,
  }) async => EngineStatus.fromJson(
    (await _send('POST', 'update', request.toJson(), {
      kAdminTokenHeader: adminToken,
    }))!,
  );

  /// `DELETE /v1/update`: drops the queued update.
  Future<void> cancelUpdate({required String adminToken}) =>
      _send('DELETE', 'update', null, {kAdminTokenHeader: adminToken});

  void close() => _http.close(force: true);

  static String _id(String id) => Uri.encodeComponent(id);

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
    final json = text.isEmpty ? null : asJsonMap(jsonDecode(text), 'reply');
    if (status >= 200 && status < 300) return json;
    throw ApiException(
      status,
      json != null && json['error'] != null
          ? ApiError.fromJson(json)
          : ApiError(ErrorCodes.internalError, 'Réponse HTTP $status.'),
    );
  }
}
