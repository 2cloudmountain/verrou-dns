import 'package:meta/meta.dart';

export 'package:verroudns_daemon/src/system/command_runner.dart'
    show CommandResult, CommandRunner;

// Narrow interfaces over the Windows APIs the adapter needs (decision 009
// §3). The real implementations use FFI (`registry.dart`, `ip_helper.dart`,
// `service_manager.dart`); automated tests use fakes that record calls, and
// only the *reads* of the real implementations are tested on the machine.

/// A registry value: `REG_SZ` / `REG_EXPAND_SZ` as [String], `REG_DWORD` as
/// [int], `REG_MULTI_SZ` as `List<String>`; other types are skipped.
typedef RegistryValue = Object;

/// `HKEY_LOCAL_MACHINE`, 64-bit view. Paths are relative to it, with
/// backslashes, e.g. `SOFTWARE\Policies\Google\Chrome`.
abstract interface class RegistryAccess {
  bool keyExists(String path);

  /// The value, or `null` when the key or the value is missing.
  RegistryValue? read(String path, String name);

  /// Every value of the key (empty when the key is missing).
  Map<String, RegistryValue> readAll(String path);

  /// Creates the key if needed.
  void writeString(String path, String name, String value);

  /// Creates the key if needed.
  void writeDword(String path, String name, int value);

  /// No error when the key or the value is missing.
  void deleteValue(String path, String name);

  /// Deletes the key if it has no value and no subkey.
  void deleteKeyIfEmpty(String path);

  /// Names of the direct subkeys (empty when the key is missing).
  List<String> subKeys(String path);

  /// Deletes the key and its values (it must have no subkey). No error when
  /// the key is missing.
  void deleteKey(String path);
}

/// A network adapter, as `GetAdaptersAddresses` sees it.
@immutable
final class NetworkAdapter {
  const NetworkAdapter({
    required this.guid,
    required this.friendlyName,
    required this.description,
    required this.ifType,
    required this.isUp,
    required this.dnsServers,
  });

  /// `{XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}` (the `AdapterName`).
  final String guid;
  final String friendlyName;
  final String description;

  /// `IFTYPE` (`IF_TYPE_SOFTWARE_LOOPBACK` = 24, tunnels = 131...).
  final int ifType;

  /// `OperStatus == IfOperStatusUp`.
  final bool isUp;

  /// DNS servers in effect (static or DHCP), IPv4 and IPv6.
  final List<String> dnsServers;

  static const int ifTypeSoftwareLoopback = 24;
  static const int ifTypeTunnel = 131;

  @override
  String toString() =>
      'NetworkAdapter($friendlyName, $guid, type $ifType, '
      '${isUp ? 'up' : 'down'}, DNS $dnsServers)';
}

/// Lists adapters and changes their static DNS servers.
abstract interface class NetworkDns {
  List<NetworkAdapter> adapters();

  /// `SetInterfaceDnsSettings`: the static DNS servers of [guid] for IPv4 or
  /// IPv6 ([nameServers] comma-separated; empty means automatic).
  void setDnsServers(String guid, String nameServers, {required bool ipv6});
}

/// State of a Windows service (`SERVICE_STATUS_PROCESS.dwCurrentState`).
enum ServiceState {
  stopped(1),
  startPending(2),
  stopPending(3),
  running(4),
  continuePending(5),
  pausePending(6),
  paused(7);

  ServiceState(this.code);

  final int code;

  static ServiceState fromCode(int code) => values.firstWhere(
    (s) => s.code == code,
    orElse: () => throw FormatException('Unknown service state $code'),
  );
}

/// The service control manager.
abstract interface class ServiceControl {
  /// The state of [name], `null` when the service does not exist.
  ServiceState? query(String name);

  void start(String name);

  /// Sends `SERVICE_CONTROL_STOP` (does not wait).
  void stop(String name);

  /// Marks the service for deletion (done once it is stopped and every
  /// handle is closed).
  void delete(String name);
}
