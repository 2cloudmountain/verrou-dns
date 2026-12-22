import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/storage/data_paths.dart';

/// The two launchd jobs (PLAN §5.3, decision 011 §2).
enum LaunchdJob {
  engine(['run', '--service']),
  guardian(['guardian']);

  LaunchdJob(this.arguments);

  /// Arguments after the executable.
  final List<String> arguments;
}

/// Where VerrouDNS lives on macOS, and the names it uses (decision 011 §1).
/// Development and final builds never share anything.
final class MacLayout {
  /// [root] prefixes every absolute path (a temporary folder in tests).
  MacLayout({this.root = '', this.dev = kVerrouDev});

  final String root;
  final bool dev;

  /// `VerrouDNS-dev` or `VerrouDNS`: folder names.
  String get baseName => dataFolderName(dev: dev);

  /// `verroudns-dev` or `verroudns`: the executable and the command.
  String get executableName => dev ? 'verroudns-dev' : 'verroudns';

  String label(LaunchdJob job) => switch (job) {
    LaunchdJob.engine =>
      dev ? 'com.verroudns.dev.daemon' : 'com.verroudns.daemon',
    LaunchdJob.guardian =>
      dev ? 'com.verroudns.dev.guardian' : 'com.verroudns.guardian',
  };

  /// `/Library/LaunchDaemons/<label>.plist`.
  String plistPath(LaunchdJob job) =>
      '$root/Library/LaunchDaemons/${label(job)}.plist';

  /// `/Library/Application Support/VerrouDNS-dev`.
  String get dataDir => '$root/Library/Application Support/$baseName';

  DataPaths get dataPaths => DataPaths(Directory(dataDir));

  /// `/private/var/db/VerrouDNS-dev`: spare copy of the state (decision
  /// 024, D7), away from the data folder. Only root writes in `/var/db`.
  String get stateCopyDir => '$root/private/var/db/$baseName';

  /// The executable launchd starts.
  String get installedExecutable =>
      '$root/Library/PrivilegedHelperTools/$executableName';

  /// Spare copy for the guardian, in the data folder.
  String get spareExecutable => '${dataPaths.bin.path}/$executableName';

  /// Link for the owner's commands (`verroudns-dev status`).
  String get commandLink => '$root/usr/local/bin/$executableName';

  /// Standard output and error of a job, in the logs folder.
  String jobLog(LaunchdJob job) => '${dataPaths.logs.path}/${job.name}.log';

  /// The system hosts file (decision 015, F10, F12).
  File get hostsFile => File('$root/etc/hosts');

  /// Per-domain resolvers (`man 5 resolver`, decision 015, F10).
  Directory get resolverDirectory => Directory('$root/etc/resolver');

  /// `pf` anchor under Apple's `com.apple/*` point (decision 010 §1).
  String get pfAnchor =>
      dev ? 'com.apple/verroudns-dev' : 'com.apple/verroudns';

  /// `/Library/Application Support/VerrouDNS-dev-archive-<stamp>`.
  String archiveDir(String stamp) =>
      '$root/Library/Application Support/$baseName-archive-$stamp';
}
