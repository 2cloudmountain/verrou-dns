import 'dart:ffi';
import 'dart:io';

import 'package:verroudns_daemon/src/system/windows/windows_api.dart';

// Small read-only facts about the machine, for `install` and `uninstall`.

/// Whether the process runs elevated (`IsUserAnAdmin`, shell32).
bool isElevated() {
  final shell32 = DynamicLibrary.open('shell32.dll');
  final isUserAnAdmin = shell32
      .lookupFunction<Int32 Function(), int Function()>('IsUserAnAdmin');
  return isUserAnAdmin() != 0;
}

/// `null` when UDP and TCP port 53 are free on `127.0.0.1` and `::1`;
/// otherwise who holds it (the `netstat -ano` lines, with the process
/// names). Binding briefly is the test; nothing is changed.
Future<String?> port53Occupant(CommandRunner commands) async {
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
      busy.add('${address.address} (${e.osError?.message ?? e.message})');
    }
  }
  if (busy.isEmpty) return null;
  return [busy.join(', '), ...await port53Listeners(commands)].join('\n    ');
}

/// A program listening on port 53 of the loopback, or of every address
/// (`0.0.0.0`, `[::]`), which includes the loopback.
typedef Port53Listener = ({String protocol, String address, int pid});

// `TCP 127.0.0.1:53 0.0.0.0:0 LISTENING 25584` or `UDP [::1]:53 *:* 25584`.
// The TCP state is not read (its word may depend on the language).
final _netstatLine = RegExp(
  r'^\s*(TCP|UDP)\s+(127\.0\.0\.1|\[::1\]|0\.0\.0\.0|\[::\]):53\s+(\S+)\s+'
  r'(?:\S+\s+)?(\d+)\s*$',
);

/// The port 53 listeners in the output of `netstat -ano`. A TCP line counts
/// only when its remote address ends in `:0` (listening, not a connection).
List<Port53Listener> parsePort53Listeners(String netstat) => [
  for (final line in netstat.split('\n'))
    if (_netstatLine.firstMatch(line) case final m?)
      if (m[1] == 'UDP' || m[3]!.endsWith(':0'))
        (protocol: m[1]!, address: m[2]!, pid: int.parse(m[4]!)),
];

/// The image name in the output of `tasklist /FO CSV /NH`
/// (`"verroudns.exe","25584",…`), `null` when no process matched.
String? parseTasklistImage(String csv) =>
    RegExp('^"([^"]+)"').firstMatch(csv.trim())?.group(1);

/// Who listens on port 53, one line each, TCP first:
/// `UDP 127.0.0.1:53 : verroudns.exe (PID 25584)`. Runs `netstat -ano` and
/// `tasklist`, both read-only and without admin rights.
Future<List<String>> port53Listeners(CommandRunner commands) async {
  final netstat = await commands.run('netstat.exe', ['-ano']);
  final listeners = parsePort53Listeners(netstat.stdout)
    ..sort(
      (a, b) =>
          '${a.protocol} ${a.address}'.compareTo('${b.protocol} ${b.address}'),
    );
  final names = <int, String>{};
  for (final pid in {for (final l in listeners) l.pid}) {
    final task = await commands.run('tasklist.exe', [
      '/FI',
      'PID eq $pid',
      '/FO',
      'CSV',
      '/NH',
    ]);
    names[pid] = parseTasklistImage(task.stdout) ?? '?';
  }
  return [
    for (final l in listeners)
      '${l.protocol} ${l.address}:53 : ${names[l.pid]} (PID ${l.pid})',
  ];
}
