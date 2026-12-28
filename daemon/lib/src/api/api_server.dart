import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/engine/engine.dart';
import 'package:verroudns_daemon/src/storage/client_token.dart';

/// The local API (PLAN §6, decision 006 §6): JSON over HTTP on 127.0.0.1,
/// plus the WebSocket `/v1/events`.
///
/// Every request must carry the bearer token, no `Origin` header (so web
/// pages cannot call it) and `Host: 127.0.0.1:<port>`.
final class ApiServer {
  ApiServer._(
    this._listener,
    this._server,
    this.engine,
    this._token,
    this._adminToken,
    this._log,
  );

  /// Listens on 127.0.0.1:[port] (0: a free port, for tests).
  ///
  /// [adminToken] (`admin.token`) is asked, in the [kAdminTokenHeader]
  /// header, before uninstalling (decision 015, F5). [onLost] is called if
  /// the listening socket closes by itself.
  static Future<ApiServer> bind({
    required Engine engine,
    required String token,
    required String adminToken,
    int port = kApiPort,
    void Function(String message)? log,
    void Function()? onLost,
  }) async {
    final listener = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      port,
    );
    late final HttpServer server;
    server = HttpServer.listenOn(
      _GatedServerSocket(
        listener,
        () => server.connectionsInfo().total < maxOpenConnections,
      ),
    );
    final api = ApiServer._(
      listener,
      server,
      engine,
      token,
      adminToken,
      log ?? (_) {},
    );
    server.listen(
      (request) => unawaited(api._handle(request)),
      // Never fatal: the API must keep serving the other clients.
      onError: (Object e) => api._log('API : erreur du serveur HTTP : $e'),
      // dart:io closes a listening socket after an error on it.
      onDone: () {
        if (!api._closed) onLost?.call();
      },
    );
    return api;
  }

  /// HTTP connections open at once, idle ones included; beyond, `503`
  /// (decision 015, F15). Upgraded WebSockets are counted apart.
  static const int maxHttpConnections = 64;

  /// Connections accepted at once, silent ones included; beyond, closed at
  /// once. The `503` above only answers a request: a local program could
  /// open connections without a word until the engine had no descriptor left.
  static const int maxOpenConnections = 2 * maxHttpConnections;

  /// WebSocket connections open at once; beyond, `503` (decision 015, F15).
  static const int maxWebSockets = 8;

  /// Largest WebSocket message; a larger one closes its socket with code
  /// 1009 (decision 015, §5.7).
  static const int maxWebSocketMessageBytes = 64 * 1024;

  static const int _maxBodyBytes = 1 << 20;

  /// Closed by [close]: `HttpServer.listenOn` leaves it to its owner.
  final ServerSocket _listener;
  final HttpServer _server;
  final Engine engine;
  final String _token;
  final String _adminToken;
  final void Function(String message) _log;
  final _sockets = <WebSocket>{};
  bool _closed = false;

  /// WebSockets open or being opened (counted before the upgrade, so
  /// concurrent upgrades cannot exceed [maxWebSockets]).
  int _webSocketCount = 0;

  int get port => _server.port;

  Future<void> close() async {
    _closed = true;
    for (final socket in _sockets.toList()) {
      await socket.close();
    }
    await _listener.close();
    await _server.close(force: true);
  }

  /// Nothing escapes from here: an unhandled error would stop the whole
  /// daemon, and every other connection with it (decision 015, §5.4).
  Future<void> _handle(HttpRequest request) async {
    try {
      if (_server.connectionsInfo().total > maxHttpConnections) {
        request.response.persistentConnection = false;
        throw _HttpError(
          HttpStatus.serviceUnavailable,
          ApiError(
            ErrorCodes.tooManyConnections,
            'Trop de connexions ouvertes vers le moteur : réessayez dans '
            'un instant.',
          ),
        );
      }
      _checkAccess(request);
      final path = request.uri.path;
      if (path == kEventsPath) {
        await _serveEvents(request);
        return;
      }
      final (status, body) = await _route(request);
      await _reply(request.response, status, body);
    } on _HttpError catch (e) {
      await _reply(request.response, e.status, e.error.toJson());
    } on RuleViolationException catch (e) {
      await _reply(
        request.response,
        _statusFor(e.codes.first),
        ApiError.fromViolations(e.violations).toJson(),
      );
    } on FormatException catch (e) {
      await _reply(
        request.response,
        HttpStatus.badRequest,
        ApiError(
          ErrorCodes.badRequest,
          'Requête invalide : ${e.message}',
        ).toJson(),
      );
    } on Object catch (e, stack) {
      _log('API : erreur inattendue sur ${request.uri.path} : $e\n$stack');
      await _reply(
        request.response,
        HttpStatus.internalServerError,
        ApiError(
          ErrorCodes.internalError,
          'Erreur interne du moteur (voir son journal).',
        ).toJson(),
      );
    }
  }

  void _checkAccess(HttpRequest request) {
    final headers = request.headers;
    // `value` throws on a repeated header: a repeated Authorization is
    // simply not valid (it used to end in a 500). dart:io keeps the last
    // Host header only.
    String? single(String name) => switch (headers[name]) {
      [final value] => value,
      _ => null,
    };
    if (headers['origin'] != null ||
        single(HttpHeaders.hostHeader) != '127.0.0.1:$port') {
      throw _HttpError(
        HttpStatus.forbidden,
        ApiError(
          ErrorCodes.forbiddenRequest,
          'Requête refusée : l’API locale n’accepte que les clients de '
          'VerrouDNS sur 127.0.0.1.',
        ),
      );
    }
    final auth = single(HttpHeaders.authorizationHeader) ?? '';
    const prefix = 'Bearer ';
    if (!auth.startsWith(prefix) ||
        !tokensEqual(auth.substring(prefix.length), _token)) {
      throw _HttpError(
        HttpStatus.unauthorized,
        ApiError(
          ErrorCodes.unauthorized,
          'Jeton d’accès absent ou invalide (fichier client.token).',
        ),
      );
    }
  }

  /// The uninstallation is for the administrators (PLAN §5.5): the client
  /// token is readable by every user, the admin token is not (decision 015,
  /// F5).
  void _checkAdmin(
    HttpRequest request, {
    String what = 'Désinstallation',
    String command = 'verroudns uninstall',
  }) {
    final values = request.headers[kAdminTokenHeader];
    final given = values != null && values.length == 1 ? values.single : '';
    if (!tokensEqual(given, _adminToken)) {
      throw _HttpError(
        HttpStatus.forbidden,
        ApiError(
          ErrorCodes.adminTokenRequired,
          '$what réservée aux administrateurs : utilisez '
          '« $command » dans un terminal administrateur.',
        ),
      );
    }
  }

  Future<(int, JsonMap?)> _route(HttpRequest request) async {
    final segments = request.uri.pathSegments;
    if (segments.length < 2 || segments.first != 'v1') throw _notFound();
    final method = request.method;
    final rest = segments.sublist(1);

    switch (rest) {
      case ['status']:
        _allow(method, ['GET']);
        return (HttpStatus.ok, engine.status().toJson());
      case ['templates']:
        _allow(method, ['GET']);
        return (HttpStatus.ok, templateListToJson(engine.templates));
      case ['setup'] || ['fallback']:
        // Asked by the clients older than the local filtering.
        _allow(method, ['POST']);
        throw _HttpError(
          HttpStatus.gone,
          ApiError(
            ErrorCodes.featureRemoved,
            'VerrouDNS n’utilise plus NextDNS : ni clé API ni mode secours. '
            'Mettez l’application à jour.',
          ),
        );
      case ['vpn']:
        // The rules of `core` decide: no admin token, like the blocks.
        _allow(method, ['GET', 'PUT', 'DELETE']);
        switch (method) {
          case 'GET':
            return (HttpStatus.ok, engine.vpnView().toJson());
          case 'PUT':
            final body = SetVpnRequest.fromJson(await _body(request));
            return (HttpStatus.ok, (await engine.setVpn(body)).toJson());
          default:
            return (HttpStatus.ok, (await engine.cancelVpnChange()).toJson());
        }
      case ['uninstall']:
        _allow(method, ['POST']);
        _checkAdmin(request);
        final body = UninstallRequest.fromJson(await _body(request));
        await engine.uninstall(body);
        return (HttpStatus.accepted, engine.status().toJson());
      case ['update']:
        // Locked update (decision 018): like the uninstallation, for the
        // administrators only.
        _allow(method, ['POST', 'DELETE']);
        _checkAdmin(request, what: 'Mise à jour', command: 'verroudns update');
        if (method == 'DELETE') {
          await engine.cancelUpdate();
          return (HttpStatus.ok, engine.status().toJson());
        }
        final body = UpdateRequest.fromJson(await _body(request));
        await engine.requestUpdate(body);
        return (HttpStatus.accepted, engine.status().toJson());
      case ['blocks']:
        _allow(method, ['GET', 'POST']);
        if (method == 'GET') {
          return (HttpStatus.ok, blockListToJson(engine.blockViews()));
        }
        final body = CreateBlockRequest.fromJson(await _body(request));
        return (HttpStatus.created, (await engine.createBlock(body)).toJson());
      // Not under `blocks/`: a block may have the id « export ».
      case ['export', 'blocks']:
        _allow(method, ['GET']);
        return (HttpStatus.ok, engine.exportBlocks().toJson());
      case ['import', 'blocks']:
        _allow(method, ['POST']);
        final body = BlockImportRequest.fromJson(
          await _body(
            request,
            // Room for what surrounds the bundle.
            maxBytes: kMaxImportBytes + 1024,
            tooLarge: importTooLarge,
          ),
        );
        return (HttpStatus.ok, (await engine.importBlocks(body)).toJson());
      case ['blocks', final id]:
        _allow(method, ['GET', 'PATCH', 'DELETE']);
        switch (method) {
          case 'GET':
            return (HttpStatus.ok, engine.blockView(id).toJson());
          case 'PATCH':
            final body = UpdateBlockRequest.fromJson(await _body(request));
            return (
              HttpStatus.ok,
              (await engine.updateBlock(id, body)).toJson(),
            );
          default:
            await engine.deleteBlock(id);
            return (HttpStatus.noContent, null);
        }
      case ['blocks', final id, 'lock']:
        _allow(method, ['POST', 'PATCH', 'DELETE']);
        if (method == 'POST') {
          final body = LockRequest.fromJson(await _body(request));
          return (HttpStatus.ok, (await engine.lockBlock(id, body)).toJson());
        }
        if (method == 'DELETE') {
          return (HttpStatus.ok, (await engine.removeLock(id)).toJson());
        }
        final body = ExtendLockRequest.fromJson(await _body(request));
        return (HttpStatus.ok, (await engine.extendLock(id, body)).toJson());
      case ['blocks', final id, 'exit']:
        _allow(method, ['POST', 'DELETE']);
        if (method == 'POST') {
          final body = ExitRequest.fromJson(await _body(request));
          final started = await engine.startExit(id, password: body.password);
          return (HttpStatus.ok, started.toJson());
        }
        await engine.cancelExit(id);
        return (HttpStatus.noContent, null);
      default:
        throw _notFound();
    }
  }

  Future<void> _serveEvents(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      throw _HttpError(
        HttpStatus.badRequest,
        ApiError(ErrorCodes.badRequest, 'WebSocket attendu sur $kEventsPath.'),
      );
    }
    if (_webSocketCount >= maxWebSockets) {
      request.response.persistentConnection = false;
      throw _HttpError(
        HttpStatus.serviceUnavailable,
        ApiError(
          ErrorCodes.tooManyConnections,
          'Trop de connexions WebSocket ouvertes vers le moteur : fermez '
          'une fenêtre de VerrouDNS ou réessayez dans un instant.',
        ),
      );
    }
    _webSocketCount++;
    try {
      // No compression: a small compressed frame could inflate into a huge
      // message before its size is checked.
      final socket = await WebSocketTransformer.upgrade(
        request,
        compression: CompressionOptions.compressionOff,
      );
      // From here the response belongs to the WebSocket: no error may go
      // back to `_handle`, which would try to answer over HTTP.
      await _serveSocket(socket);
    } finally {
      _webSocketCount--;
    }
  }

  Future<void> _serveSocket(WebSocket socket) async {
    _sockets.add(socket);
    void send(EngineEvent event) {
      try {
        socket.add(jsonEncode(event.toJson()));
      } on Object catch (e) {
        // Socket already closing: the loop below ends by itself.
        _log('WebSocket : envoi impossible : $e');
      }
    }

    StreamSubscription<EngineEvent>? subscription;
    try {
      subscription = engine.events.listen(send);
      send(StateChanged(engine.status()));
      // One message at a time: keystrokes must be handled in order.
      await for (final message in socket) {
        if (_messageSize(message) > maxWebSocketMessageBytes) {
          _log(
            'WebSocket : message de plus de $maxWebSocketMessageBytes '
            'octets, connexion fermée.',
          );
          await socket.close(
            WebSocketStatus.messageTooBig,
            'Message trop long.',
          );
          break;
        }
        (await _onMessage(message)).forEach(send);
      }
    } on Object catch (e) {
      _log('WebSocket : $e');
    } finally {
      await subscription?.cancel();
      _sockets.remove(socket);
      // Ends the connection if the loop stopped on an error.
      try {
        await socket.close();
      } on Object {
        // Already closed.
      }
    }
  }

  /// Size in bytes of a WebSocket message (UTF-8 for text).
  static int _messageSize(Object? message) => switch (message) {
    // A UTF-16 code unit takes 1 to 3 UTF-8 bytes: encode only when
    // the code units alone do not settle it.
    final String text when text.length > maxWebSocketMessageBytes =>
      text.length,
    final String text when text.length * 3 <= maxWebSocketMessageBytes =>
      text.length,
    final String text => utf8.encode(text).length,
    final List<int> bytes => bytes.length,
    _ => 0,
  };

  /// Never throws: an unexpected error answers `INTERNAL_ERROR` and the
  /// connection goes on (decision 015, §5.4).
  Future<List<EngineEvent>> _onMessage(Object? message) async {
    try {
      if (message is! String) throw const FormatException('text expected');
      final command = ChallengeCommand.fromJson(
        asJsonMap(jsonDecode(message), 'message'),
      );
      return await engine.handleChallenge(command);
    } on FormatException catch (e) {
      return [
        ErrorEvent(
          ApiError(ErrorCodes.badRequest, 'Message invalide : ${e.message}'),
        ),
      ];
    } on RuleViolationException catch (e) {
      return [ErrorEvent(ApiError.fromViolations(e.violations))];
    } on Object catch (e, stack) {
      _log('WebSocket : erreur inattendue sur un message : $e\n$stack');
      return [
        ErrorEvent(
          ApiError(
            ErrorCodes.internalError,
            'Erreur interne du moteur (voir son journal).',
          ),
        ),
      ];
    }
  }

  static Future<JsonMap> _body(
    HttpRequest request, {
    int maxBytes = _maxBodyBytes,
    Exception Function()? tooLarge,
  }) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in request) {
      bytes.add(chunk);
      if (bytes.length > maxBytes) {
        throw tooLarge?.call() ?? const FormatException('body too large');
      }
    }
    final text = utf8.decode(bytes.takeBytes());
    return asJsonMap(jsonDecode(text.isEmpty ? '{}' : text), 'body');
  }

  /// Never throws: the client may be gone, or the headers already sent.
  Future<void> _reply(HttpResponse response, int status, JsonMap? body) async {
    try {
      response.statusCode = status;
      if (body != null) {
        response.headers.contentType = ContentType.json;
        response.write(jsonEncode(body));
      }
    } on Object catch (e) {
      _log('API : réponse $status impossible : $e');
    }
    try {
      await response.close();
    } on Object {
      // Client gone: nothing to do.
    }
  }

  static void _allow(String method, List<String> allowed) {
    if (!allowed.contains(method)) {
      throw _HttpError(
        HttpStatus.methodNotAllowed,
        ApiError(ErrorCodes.methodNotAllowed, 'Méthode $method non permise.'),
      );
    }
  }

  static _HttpError _notFound() => _HttpError(
    HttpStatus.notFound,
    ApiError(ErrorCodes.notFound, 'Point d’accès inconnu.'),
  );

  /// 404 for missing things, 400 for invalid input, 409 for refusals.
  static int _statusFor(String code) {
    if (const {
      ErrorCodes.blockNotFound,
      ErrorCodes.templateNotFound,
    }.contains(code)) {
      return HttpStatus.notFound;
    }
    if (code.startsWith('INVALID_') || code == ErrorCodes.emptyUpdate) {
      return HttpStatus.badRequest;
    }
    return HttpStatus.conflict;
  }
}

final class _HttpError implements Exception {
  _HttpError(this.status, this.error);

  final int status;
  final ApiError error;
}

/// A [ServerSocket] that closes at once the connections its `accept` refuses.
final class _GatedServerSocket extends StreamView<Socket>
    implements ServerSocket {
  _GatedServerSocket(this._inner, bool Function() accept)
    : super(
        _inner.where((socket) {
          if (accept()) return true;
          socket.destroy();
          return false;
        }),
      );

  final ServerSocket _inner;

  @override
  InternetAddress get address => _inner.address;

  @override
  int get port => _inner.port;

  @override
  Future<ServerSocket> close() async {
    await _inner.close();
    return this;
  }
}
