import 'dart:async';
import 'dart:io';

/// Resolves [hosts] with the **system** DNS. Only for the installation step
/// of PLAN §5.5 (step 2: before any system change, while the system DNS
/// still works), simulated by `run --dry-run` when no address is known yet.
/// The running engine never calls it (it uses the DoH tunnel, decision 004).
///
/// Returns only the hosts that resolved.
Future<Map<String, List<String>>> resolveForInstall(
  List<String> hosts, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final resolved = <String, List<String>>{};
  for (final host in hosts) {
    try {
      final addresses = await InternetAddress.lookup(host).timeout(timeout);
      final ips = {for (final a in addresses) a.address}.toList();
      if (ips.isNotEmpty) resolved[host] = ips;
    } on Object {
      continue;
    }
  }
  return resolved;
}
