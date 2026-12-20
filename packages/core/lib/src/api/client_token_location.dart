import 'package:verroudns_core/src/build_mode.dart';

// Where the clients of the local API (CLI, Flutter app) find the bearer
// token (PLAN §6, decision 006). Pure: the caller gives the operating system
// and the environment, then reads the files itself.

/// Name of the token file in the engine's data folder.
const String kClientTokenFileName = 'client.token';

/// Name of the administrators' token file, next to `client.token` but
/// readable by the administrators only (decision 015, F5). The engine asks
/// for it, in the [kAdminTokenHeader] header, before uninstalling itself.
const String kAdminTokenFileName = 'admin.token';

/// Header of the local API that carries the administrators' token.
const String kAdminTokenHeader = 'x-verrou-admin';

/// Data folders that may hold `client.token`, most preferred first: the
/// installed engine's (readable by the users, PLAN §5.2, §5.3), then the
/// user folder of `verroudns run --dry-run` (M4). Folders the environment
/// cannot tell are left out.
///
/// [operatingSystem] is a `Platform.operatingSystem` value. The installed
/// folder must match the daemon's install layouts (checked by a daemon
/// test).
List<String> clientDataDirectories({
  required String operatingSystem,
  required Map<String, String> environment,
  bool dev = kVerrouDev,
}) {
  final folder = dataFolderName(dev: dev);
  final programData = _read(environment, 'ProgramData') ?? r'C:\ProgramData';
  return [
    switch (operatingSystem) {
      'windows' => '$programData\\$folder',
      'macos' => '/Library/Application Support/$folder',
      _ => null,
    },
    userDataDirectory(
      operatingSystem: operatingSystem,
      environment: environment,
      dev: dev,
    ),
  ].nonNulls.toList();
}

/// The user's own data folder, the one of `verroudns run --dry-run` (M4):
/// `null` when the environment does not tell where.
String? userDataDirectory({
  required String operatingSystem,
  required Map<String, String> environment,
  bool dev = kVerrouDev,
}) {
  final folder = dataFolderName(dev: dev);
  final home = _read(environment, 'HOME');
  switch (operatingSystem) {
    case 'windows':
      final local = _read(environment, 'LOCALAPPDATA');
      return local == null ? null : '$local\\$folder';
    case 'macos':
      return home == null ? null : '$home/Library/Application Support/$folder';
    default:
      final xdg = _read(environment, 'XDG_DATA_HOME');
      if (xdg != null) return '$xdg/$folder';
      return home == null ? null : '$home/.local/share/$folder';
  }
}

/// Name of the data folders, installed or not: `VerrouDNS`, or
/// `VerrouDNS-dev` in development builds.
String dataFolderName({bool dev = kVerrouDev}) =>
    dev ? 'VerrouDNS-dev' : 'VerrouDNS';

String? _read(Map<String, String> environment, String name) {
  final value = environment[name];
  return value == null || value.isEmpty ? null : value;
}

/// Path of `client.token` in [dataDirectory] (`\` on Windows).
String clientTokenPath(
  String dataDirectory, {
  required String operatingSystem,
}) =>
    '$dataDirectory${operatingSystem == 'windows' ? r'\' : '/'}'
    '$kClientTokenFileName';
