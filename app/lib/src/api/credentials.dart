import 'dart:io';

import 'package:meta/meta.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// Where and how to reach the engine: the port and the bearer token.
@immutable
final class ApiCredentials {
  const ApiCredentials({
    required this.port,
    required this.token,
    required this.tokenPath,
  });

  final int port;
  final String token;

  /// File the token was read from (shown in the settings).
  final String tokenPath;

  @override
  String toString() => 'ApiCredentials(port: $port, token: <hidden>)';
}

/// Finds the bearer token like the CLI does (PLAN §6): the installed
/// engine's `client.token` first, then the one of `verroudns run --dry-run`.
/// Read again at each connection: an installation regenerates it.
final class CredentialsSource {
  CredentialsSource({
    required this.port,
    required this.candidateFiles,
    String? Function(String path)? readFile,
    bool Function(String path)? exists,
  }) : _readFile = readFile ?? _readTextFile,
       _exists = exists ?? ((path) => File(path).existsSync());

  /// From the launch options: `--data-dir` replaces the usual folders.
  factory CredentialsSource.forPlatform({
    int? port,
    String? dataDir,
    String? operatingSystem,
    Map<String, String>? environment,
    String? Function(String path)? readFile,
  }) {
    final os = operatingSystem ?? Platform.operatingSystem;
    final directories = dataDir != null
        ? [dataDir]
        : clientDataDirectories(
            operatingSystem: os,
            environment: environment ?? Platform.environment,
          );
    return CredentialsSource(
      port: port ?? kApiPort,
      candidateFiles: [
        for (final d in directories) clientTokenPath(d, operatingSystem: os),
      ],
      readFile: readFile,
    );
  }

  final int port;

  /// `client.token` files, most preferred first.
  final List<String> candidateFiles;
  final String? Function(String path) _readFile;
  final bool Function(String path) _exists;

  /// The token file the next request will likely use, found without
  /// reading the secret (for display); `null` when there is none.
  String? get tokenFile => candidateFiles.where(_exists).firstOrNull;

  /// The first token found, or an [ApiException] that says where it looked.
  ApiCredentials read() {
    for (final path in candidateFiles) {
      final String? text;
      try {
        text = _readFile(path);
      } on FileSystemException {
        continue;
      }
      final token = text?.trim();
      if (token != null && token.isNotEmpty) {
        return ApiCredentials(port: port, token: token, tokenPath: path);
      }
    }
    throw ApiException(
      0,
      ApiError(
        ErrorCodes.daemonUnreachable,
        'Jeton d’accès introuvable (${candidateFiles.join(' ; ')}). Le '
        'moteur est-il installé, ou lancé avec « verroudns run --dry-run » ?',
      ),
    );
  }

  static String? _readTextFile(String path) {
    final file = File(path);
    return file.existsSync() ? file.readAsStringSync() : null;
  }
}
