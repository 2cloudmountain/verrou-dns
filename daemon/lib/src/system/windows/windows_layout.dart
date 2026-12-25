import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/storage/data_paths.dart';

/// Where VerrouDNS lives on Windows, and the names it uses (decision 009
/// §1). Development and final builds never share anything.
final class WindowsLayout {
  WindowsLayout({
    required this.programFiles,
    required this.programData,
    this.dev = kVerrouDev,
  });

  /// From `%ProgramFiles%` and `%ProgramData%` ([environment] for tests).
  factory WindowsLayout.fromEnvironment([Map<String, String>? environment]) {
    final env = environment ?? Platform.environment;
    String read(String name, String fallback) {
      final value = env[name];
      return value == null || value.isEmpty ? fallback : value;
    }

    return WindowsLayout(
      programFiles: read('ProgramFiles', r'C:\Program Files'),
      programData: read('ProgramData', r'C:\ProgramData'),
    );
  }

  final String programFiles;
  final String programData;
  final bool dev;

  /// `VerrouDNS-dev` or `VerrouDNS`: folders and prefix of every name.
  String get baseName => dataFolderName(dev: dev);

  String get engineService => baseName;

  String get guardianService =>
      dev ? 'VerrouDNS-dev-Guardian' : 'VerrouDNSGuardian';

  /// `C:\Program Files\VerrouDNS-dev`.
  String get installDir => _join(programFiles, baseName);

  /// `C:\ProgramData\VerrouDNS-dev`.
  String get dataDir => _join(programData, baseName);

  DataPaths get dataPaths => DataPaths(Directory(dataDir));

  /// `C:\ProgramData\VerrouDNS-dev-secours`: spare copy of the state
  /// (decision 024, D7). No space in it: see
  /// `WindowsInstaller._deleteAsSystem`.
  String get stateCopyDir => _join(programData, '$baseName-secours');

  /// `C:\ProgramData\VerrouDNS-archive-<stamp>` (no `-dev`: the stamp tells
  /// them apart, and the archive is only for the owner to read).
  String archiveDir(String stamp) =>
      _join(programData, '$baseName-archive-$stamp');

  String get executableName => 'verroudns.exe';

  /// `verroudns.exe` in [installDir].
  String get installedExecutable => _join(installDir, executableName);

  /// WinSW copy named after the service (WinSW v2 reads `<name>.xml`).
  String wrapperExe(String service) => _join(installDir, '$service.exe');

  String wrapperXml(String service) => _join(installDir, '$service.xml');

  /// Prefix of the firewall rules (`VerrouDNS-dev-…` or `VerrouDNS-…`).
  String get firewallRulePrefix => '$baseName-';

  /// Name of the WinSW binary shipped next to `verroudns.exe`.
  static const winswFileName = 'WinSW-x64.exe';

  static String _join(String a, String b) =>
      a.endsWith(r'\') ? '$a$b' : '$a\\$b';
}
