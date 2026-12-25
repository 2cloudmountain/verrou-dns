import 'dart:io';

import 'package:verroudns_daemon/src/storage/data_paths.dart';

/// Files of the versions with NextDNS: its API key, the profile and the
/// known addresses. Useless to this version, but the previous one needs them
/// until the update is confirmed (decision 024, D9 and D10).
List<File> nextDnsFiles(DataPaths paths) => [
  for (final name in [
    'api_key',
    'api_key.dpapi',
    'profile.json',
    'bootstrap.json',
  ])
    for (final suffix in ['', '.tmp'])
      File('${paths.directory.path}${Platform.pathSeparator}$name$suffix'),
];
