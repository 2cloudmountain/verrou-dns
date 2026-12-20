import 'dart:ffi';
import 'dart:io';

import 'package:verroudns_daemon/src/system/command_runner.dart';

// Small facts about the Mac, for `install`, `uninstall` and the service
// (decision 011 §6). Read-only, except [restrictUmask] (this process only).

final DynamicLibrary _libc = DynamicLibrary.process();

/// Whether the process runs as root (`geteuid() == 0`).
bool isRoot() =>
    _libc.lookupFunction<Uint32 Function(), int Function()>('geteuid')() == 0;

/// New files of this process are for root alone (`umask 077`): the engine's
/// state and secrets are `600` without any `chmod` (decision 011 §1). Files
/// meant for the users (`client.token`, `logs/`) get their mode explicitly.
void restrictUmask() {
  _libc.lookupFunction<Uint16 Function(Uint16), int Function(int)>('umask')(
    0x3f, // 077
  );
}

/// `EADDRINUSE` on macOS.
const int _addressInUse = 48;

/// `null` when UDP and TCP port 53 are free on `127.0.0.1` and `::1`;
/// otherwise who holds it (the `lsof` lines). Binding briefly is the test
/// (as root); nothing is changed.
Future<String?> macPort53Occupant(CommandRunner commands) async {
  final busy = <String>[];
  for (final address in [
    InternetAddress.loopbackIPv4,
    InternetAddress.loopbackIPv6,
  ]) {
    try {
      final udp = await RawDatagramSocket.bind(
        address,
        53,
        reuseAddress: false,
      );
      udp.close();
      final tcp = await ServerSocket.bind(address, 53);
      await tcp.close();
    } on SocketException catch (e) {
      if (e.osError?.errorCode != _addressInUse) rethrow;
      busy.add('${address.address} (${e.osError?.message ?? e.message})');
    }
  }
  if (busy.isEmpty) return null;
  return [busy.join(', '), ...await port53Listeners(commands)].join('\n    ');
}

/// The lines of `lsof` for port 53 (program, PID, address), header
/// excluded. Empty when `lsof` fails.
Future<List<String>> port53Listeners(CommandRunner commands) async {
  final result = await commands.run('/usr/sbin/lsof', [
    '-nP',
    '-iUDP:53',
    '-iTCP:53',
  ]);
  return parseLsof(result.stdout);
}

/// `lsof` lines without the header, squeezed for display.
List<String> parseLsof(String output) => [
  for (final line in output.split('\n').skip(1))
    if (line.trim().isNotEmpty) line.trim().replaceAll(RegExp(r'\s+'), ' '),
];

/// NextDNS tools that would compete with VerrouDNS (decision 010 §5).
Future<List<String>> nextDnsLeftovers(CommandRunner commands) async {
  final found = <String>[];
  if (File('/Library/LaunchDaemons/nextdns.plist').existsSync()) {
    found.add(
      '`nextdns run` est installé (/Library/LaunchDaemons/nextdns.plist) : '
      '« sudo nextdns uninstall » d’abord.',
    );
  }
  // Exact process names: `nextdns` (CLI) and `NextDNS` (the app).
  for (final name in ['nextdns', 'NextDNS']) {
    final pgrep = await commands.run('/usr/bin/pgrep', ['-x', name]);
    if (pgrep.ok && pgrep.stdout.trim().isNotEmpty) {
      found.add(
        'Programme « $name » en cours (PID ${pgrep.stdout.trim()}) : le '
        'quitter ou le désinstaller.',
      );
    }
  }
  return found;
}
