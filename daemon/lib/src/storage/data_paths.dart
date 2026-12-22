import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';

/// Files of the engine's data directory (decision 006).
final class DataPaths {
  DataPaths(this.directory);

  final Directory directory;

  /// Business state (`EngineState`), written atomically.
  File get state => _file('state.json');

  /// Previous versions of [state], most recent first (`state.json.bak1` to
  /// `.bak3`, decision 009 §7), tried in order when [state] is unreadable.
  List<File> get stateBackups => [
    for (var i = 1; i <= 3; i++) _file('state.json.bak$i'),
  ];

  /// Single backup written by M4, still read as a last resort.
  File get legacyStateBackup => _file('state.json.bak');

  /// Last known NextDNS profile id, kept apart from the state for the
  /// degraded mode (decision 009 §7).
  File get profile => _file('profile.json');

  /// Start of the degraded mode (trusted time).
  File get degradedSince => _file('degraded-since.json');

  /// Logs (readable by the users once installed, decision 009 §1).
  Directory get logs => _dir('logs');

  /// One line per entry into the degraded mode.
  File get degradedLog =>
      File('${logs.path}${Platform.pathSeparator}degraded.log');

  /// Copies of unreadable state files, one folder per occurrence.
  Directory get corrupt => _dir('corrupt');

  /// Spare copy of the binaries, for the guardian (decision 009 §1).
  Directory get bin => _dir('bin');

  /// Present during the uninstallation: the engine and the guardian stop
  /// repairing each other (PLAN §5.4).
  File get uninstalling => _file('uninstalling');

  /// DNS settings of every adapter before the installation.
  File get dnsBackup => _file('dns-backup.json');

  /// DNS addresses published by VPNs and others in the dynamic store,
  /// before VerrouDNS rewrote them (macOS, decision 011 §3).
  File get scutilBackup => _file('scutil-backup.json');

  /// The system hosts file as it was before VerrouDNS first removed an
  /// entry aimed at a locked domain (decision 015, F10, F12).
  File get hostsBackup => _file('hosts.original');

  /// Reference token of `pfctl -E`, released by `pfctl -X` (macOS).
  File get pfToken => _file('pf-token');

  /// NextDNS API key encrypted with machine DPAPI (Windows service).
  File get apiKeyDpapi => _file('api_key.dpapi');

  /// Known IP addresses of NextDNS hosts (a cache).
  File get bootstrap => _file('bootstrap.json');

  /// Last accepted anti-bypass list (a cache, decision 024).
  File get bypassList => _file('bypass-list.json');

  /// Optional owner settings (reference points, fallback DoH).
  File get config => _file('config.json');

  /// Bearer token of the local API, readable by the user's clients.
  File get clientToken => _file(kClientTokenFileName);

  /// Token asked before uninstalling, readable by the administrators only
  /// (decision 015, F5).
  File get adminToken => _file(kAdminTokenFileName);

  /// NextDNS API key (M4 user mode only, see `FileSecretStore`).
  File get apiKey => _file('api_key');

  File _file(String name) =>
      File('${directory.path}${Platform.pathSeparator}$name');

  Directory _dir(String name) =>
      Directory('${directory.path}${Platform.pathSeparator}$name');
}

/// Default data directory in M4 user mode (`null` when the environment does
/// not tell where): the user's application data folder, core's
/// [userDataDirectory]. The system folders of PLAN §5.2/§5.3 come with
/// `install` (M5, M6).
///
/// [environment] and [operatingSystem] are injectable for tests.
String? defaultUserDataDirectory({
  Map<String, String>? environment,
  String? operatingSystem,
}) => userDataDirectory(
  operatingSystem: operatingSystem ?? Platform.operatingSystem,
  environment: environment ?? Platform.environment,
);
