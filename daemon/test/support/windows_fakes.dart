import 'package:verroudns_daemon/src/system/windows/windows_api.dart';

/// In-memory `HKEY_LOCAL_MACHINE`: keys are lowercase paths.
final class FakeRegistry implements RegistryAccess {
  final Map<String, Map<String, RegistryValue>> keys = {};
  final List<String> writes = [];

  /// Paths whose access throws (to test error reporting).
  final Set<String> failing = {};

  Map<String, RegistryValue>? _key(String path) {
    if (failing.contains(path.toLowerCase())) {
      throw StateError('access denied: $path');
    }
    return keys[path.toLowerCase()];
  }

  void set(String path, String name, RegistryValue value) =>
      keys.putIfAbsent(path.toLowerCase(), () => {})[name] = value;

  void createKey(String path) => keys.putIfAbsent(path.toLowerCase(), () => {});

  @override
  bool keyExists(String path) => _key(path) != null;

  @override
  RegistryValue? read(String path, String name) => _key(path)?[name];

  @override
  Map<String, RegistryValue> readAll(String path) => {...?_key(path)};

  @override
  void writeString(String path, String name, String value) {
    _key(path);
    writes.add('set $path\\$name=$value');
    set(path, name, value);
  }

  @override
  void writeDword(String path, String name, int value) {
    _key(path);
    writes.add('set $path\\$name=$value');
    set(path, name, value);
  }

  @override
  void deleteValue(String path, String name) {
    writes.add('delete $path\\$name');
    _key(path)?.remove(name);
  }

  @override
  void deleteKeyIfEmpty(String path) {
    final key = _key(path);
    final lower = path.toLowerCase();
    final hasChildren = keys.keys.any((k) => k.startsWith('$lower\\'));
    if (key != null && key.isEmpty && !hasChildren) {
      writes.add('delete key $path');
      keys.remove(lower);
    }
  }

  @override
  List<String> subKeys(String path) {
    _key(path);
    final prefix = '${path.toLowerCase()}\\';
    return {
      for (final k in keys.keys)
        if (k.startsWith(prefix)) k.substring(prefix.length).split(r'\').first,
    }.toList();
  }

  @override
  void deleteKey(String path) {
    _key(path);
    final lower = path.toLowerCase();
    if (keys.keys.any((k) => k.startsWith('$lower\\'))) {
      throw StateError('key has subkeys: $path');
    }
    if (keys.remove(lower) != null) writes.add('delete key $path');
  }
}

/// Adapters and DNS writes. A DNS write also updates the registry, as
/// Windows does.
final class FakeNetwork implements NetworkDns {
  FakeNetwork(this.registry);

  final FakeRegistry registry;
  final List<NetworkAdapter> list = [];
  final List<String> calls = [];
  final Set<String> failingGuids = {};

  @override
  List<NetworkAdapter> adapters() => List.of(list);

  @override
  void setDnsServers(String guid, String nameServers, {required bool ipv6}) {
    if (failingGuids.contains(guid)) throw StateError('refused: $guid');
    calls.add('${ipv6 ? 'v6' : 'v4'} $guid=$nameServers');
    registry.set(
      'SYSTEM\\CurrentControlSet\\Services\\${ipv6 ? 'Tcpip6' : 'Tcpip'}'
          '\\Parameters\\Interfaces\\$guid',
      'NameServer',
      nameServers,
    );
  }
}

/// Records the commands; answers with [result] (or [onRun]).
final class FakeCommands implements CommandRunner {
  final List<List<String>> calls = [];
  CommandResult result = const CommandResult(0, '', '');
  CommandResult Function(String executable, List<String> arguments)? onRun;

  /// Standard input of each call (`null` when none), in order.
  final List<String?> stdins = [];

  @override
  Future<CommandResult> run(
    String executable,
    List<String> arguments, {
    String? stdin,
  }) async {
    calls.add([executable, ...arguments]);
    stdins.add(stdin);
    return onRun?.call(executable, arguments) ?? result;
  }
}

/// Services by name.
final class FakeServices implements ServiceControl {
  final Map<String, ServiceState> states = {};
  final List<String> calls = [];

  @override
  ServiceState? query(String name) => states[name];

  @override
  void start(String name) {
    calls.add('start $name');
    if (!states.containsKey(name)) throw StateError('no service $name');
    states[name] = ServiceState.running;
  }

  @override
  void stop(String name) {
    calls.add('stop $name');
    if (!states.containsKey(name)) throw StateError('no service $name');
    states[name] = ServiceState.stopped;
  }

  @override
  void delete(String name) {
    calls.add('delete $name');
    states.remove(name);
  }
}
