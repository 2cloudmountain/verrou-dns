import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/macos/launchd.dart';
import 'package:verroudns_daemon/src/system/macos/macos_tools.dart';
import 'package:verroudns_daemon/src/system/public_resolvers.dart';

/// A pretend Mac answering `networksetup`, `scutil`, `pfctl`, `defaults`
/// and `launchctl` like the real tools (outputs copied from a real Mac,
/// decision 010). Nothing touches the real system.
final class FakeMac implements CommandRunner {
  /// Network services and their static DNS (empty: automatic).
  final Map<String, List<String>> services = {
    'USB 10/100/1000 LAN': [],
    'Thunderbolt Bridge': [],
    'Wi-Fi': [],
  };

  /// Services shown with a star (disabled).
  final Set<String> disabledServices = {};

  /// `State:/Network/Service/<id>/DNS` keys and their `ServerAddresses`.
  final Map<String, List<String>> store = {};

  /// Name servers of the default resolver (`scutil --dns`); defaults to the
  /// first published addresses.
  List<String>? defaultResolver;

  /// Rules of the anchor; `null` when it does not exist (after a reboot).
  Set<String>? anchorRules;

  /// Entries of the resolver table of the anchor (`-T show`).
  List<String> resolverTable = [];

  bool pfEnabled = true;

  /// Someone else holds pf on (the owner's own rules): releasing our token
  /// leaves it enabled. `pfctl -d` drops it.
  bool pfOtherReference = true;
  final List<String> pfTokens = [];
  int _nextToken = 1000;

  /// `defaults` values by domain, then by key.
  final Map<String, Map<String, String>> defaults = {};

  /// `defaults read` answers of the Firefox domain, by key.
  Map<String, String> get firefox =>
      defaults.putIfAbsent(kFirefoxDomain, () => {});

  /// Lines of the main ruleset (`pfctl -sr`), as on a stock Mac.
  List<String> mainRules = [
    'scrub-anchor "com.apple/*" all fragment reassemble',
    'anchor "com.apple/*" all',
  ];

  /// launchd jobs by label (absent when missing).
  final Map<String, JobState> jobs = {};

  /// Labels disabled with `launchctl disable`.
  final Set<String> disabledJobs = {};

  /// Commands whose line starts with one of these fail (exit 1).
  final Set<String> failing = {};

  /// Every command (executable, arguments, then the standard input).
  final List<String> calls = [];

  /// Calls that change something.
  List<String> get writes => [
    for (final call in calls)
      if (RegExp(
        r'-setdnsservers|\bset State|pfctl -a \S+ -f|pfctl -a \S+ -F|'
        'pfctl -E|pfctl -X|defaults (write|delete)|launchctl '
        '(enable|bootstrap|bootout|kickstart)',
      ).hasMatch(call))
        call,
  ];

  static String key(String id) => 'State:/Network/Service/$id/DNS';

  @override
  Future<CommandResult> run(
    String executable,
    List<String> arguments, {
    String? stdin,
  }) async {
    final line = formatCommandLine(executable.split('/').last, arguments);
    calls.add(stdin == null ? line : '$line <<< ${stdin.trim()}');
    for (final prefix in failing) {
      if (calls.last.startsWith(prefix)) {
        return const CommandResult(1, '', 'échec simulé');
      }
    }
    return switch (executable) {
      kNetworkSetup => _networkSetup(arguments),
      kScutil => _scutil(arguments, stdin ?? ''),
      kPfctl => _pfctl(arguments, stdin),
      kDefaults => _defaults(arguments),
      kLaunchctl => _launchctl(arguments),
      '/bin/chmod' || '/usr/sbin/chown' => const CommandResult(0, '', ''),
      _ => CommandResult(127, '', 'commande inconnue : $executable'),
    };
  }

  CommandResult _networkSetup(List<String> a) {
    switch (a.first) {
      case '-listallnetworkservices':
        return CommandResult(
          0,
          [
            'An asterisk (*) denotes that a network service is disabled.',
            for (final name in services.keys)
              if (disabledServices.contains(name)) '*$name' else name,
          ].join('\n'),
          '',
        );
      case '-getdnsservers':
        final dns = services[a[1]];
        if (dns == null) {
          return const CommandResult(
            0,
            '** Error: The parameters were not '
                'valid.',
            '',
          );
        }
        return CommandResult(
          0,
          dns.isEmpty
              ? "There aren't any DNS Servers set on ${a[1]}."
              : dns.join('\n'),
          '',
        );
      case '-setdnsservers':
        if (!services.containsKey(a[1])) {
          return const CommandResult(
            0,
            '** Error: The parameters were not '
                'valid.',
            '',
          );
        }
        services[a[1]] = a[2] == 'Empty' ? [] : a.sublist(2);
        return const CommandResult(0, '', '');
    }
    return const CommandResult(1, '', 'usage');
  }

  CommandResult _scutil(List<String> a, String stdin) {
    if (a.isNotEmpty && a.first == '--dns') {
      final servers =
          defaultResolver ??
          (store.values.isEmpty ? <String>[] : store.values.first);
      return CommandResult(
        0,
        [
          'DNS configuration',
          '',
          'resolver #1',
          for (final (i, s) in servers.indexed) '  nameserver[$i] : $s',
          '  flags    : Request A records',
          '',
          'resolver #2',
          '  domain   : local',
          '  options  : mdns',
          '',
          'DNS configuration (for scoped queries)',
          '',
          'resolver #1',
          '  nameserver[0] : 192.168.1.1',
        ].join('\n'),
        '',
      );
    }
    final out = StringBuffer();
    List<String>? editing;
    for (final command in stdin.split('\n').where((l) => l.isNotEmpty)) {
      final parts = command.split(' ');
      switch (parts.first) {
        case 'list':
          final pattern = RegExp('^${parts[1]}\$');
          var i = 0;
          for (final k in store.keys.where(pattern.hasMatch)) {
            out.writeln('  subKey [${i++}] = $k');
          }
          if (i == 0) out.writeln('  no keys.');
        case 'show':
          final addresses = store[parts[1]];
          if (addresses == null) {
            out.writeln('  No such key');
          } else {
            out
              ..writeln('<dictionary> {')
              ..writeln('  InterfaceName : utun9')
              ..writeln('  ServerAddresses : <array> {');
            for (final (i, s) in addresses.indexed) {
              out.writeln('    $i : $s');
            }
            out
              ..writeln('  }')
              ..writeln('  SupplementalMatchDomains : <array> {')
              ..writeln('    0 : ')
              ..writeln('  }')
              ..writeln('}');
          }
        case 'get':
          editing = store[parts[1]] == null ? null : [];
        case 'd.add':
          editing = parts.sublist(3);
        case 'set':
          if (editing != null) store[parts[1]] = editing;
      }
    }
    return CommandResult(0, out.toString(), '');
  }

  CommandResult _pfctl(List<String> a, String? stdin) {
    const altq = 'No ALTQ support in kernel\nALTQ related functions disabled';
    if (a.first == '-a') {
      switch (a[2]) {
        case '-sr':
          final rules = anchorRules;
          if (rules == null) {
            return const CommandResult(
              1,
              '',
              '$altq\npfctl: DIOCGETRULES: Invalid argument',
            );
          }
          return CommandResult(0, rules.join('\n'), altq);
        case '-f':
          final loaded = stdin == kAnchorRules;
          anchorRules = loaded ? {...kExpectedAnchorRules} : {};
          resolverTable = loaded ? [...kPublicResolverAddresses] : [];
          return const CommandResult(0, '', altq);
        case '-t':
          if (anchorRules == null || anchorRules!.isEmpty) {
            return const CommandResult(1, '', 'pfctl: Table does not exist.');
          }
          return CommandResult(
            0,
            resolverTable.map((e) => '   $e').join('\n'),
            '',
          );
        case '-F':
          anchorRules = {};
          resolverTable = [];
          return const CommandResult(0, 'rules cleared', altq);
      }
    }
    switch (a.first) {
      case '-sr':
        return CommandResult(0, mainRules.join('\n'), altq);
      case '-s':
        return CommandResult(
          0,
          'Status: ${pfEnabled ? 'Enabled' : 'Disabled'} for 5 days '
          '22:39:03           Debug: Urgent',
          altq,
        );
      case '-E':
        pfEnabled = true;
        final token = '${_nextToken++}';
        pfTokens.add(token);
        return CommandResult(0, '', '$altq\npf enabled\nToken : $token');
      case '-X':
        if (!pfTokens.remove(a[1])) {
          return const CommandResult(1, '', 'pfctl: Invalid token');
        }
        if (pfTokens.isEmpty && !pfOtherReference) pfEnabled = false;
        return const CommandResult(0, '', 'pf disabled');
      case '-d':
        pfEnabled = false;
        pfOtherReference = false;
        pfTokens.clear();
        return const CommandResult(0, '', '$altq\npf disabled');
    }
    return const CommandResult(1, '', 'usage');
  }

  CommandResult _launchctl(List<String> a) {
    String label(String target) => target.replaceFirst('system/', '');
    switch (a.first) {
      case 'print':
        final state = jobs[label(a[1])];
        if (state == null) {
          return CommandResult(
            kLaunchctlNotFound,
            '',
            'Could not find service "${label(a[1])}" in domain for system',
          );
        }
        return CommandResult(
          0,
          '${a[1]} = {\n\tactive count = 1\n'
              '\tstate = ${state == JobState.running ? '' : 'not '}running\n}',
          '',
        );
      case 'print-disabled':
        return CommandResult(
          0,
          [
            'disabled services = {',
            for (final l in disabledJobs) '\t"$l" => disabled',
            '\t"com.apple.CSCSupportd" => disabled',
            '}',
          ].join('\n'),
          '',
        );
      case 'enable':
        disabledJobs.remove(label(a[1]));
        return const CommandResult(0, '', '');
      case 'bootstrap':
        final plist = a[2].split('/').last.replaceFirst('.plist', '');
        if (disabledJobs.contains(plist)) {
          return const CommandResult(5, '', 'Bootstrap failed: 5');
        }
        jobs[plist] = JobState.running;
        return const CommandResult(0, '', '');
      case 'bootout':
        jobs.remove(label(a[1]));
        return const CommandResult(0, '', '');
      case 'kickstart':
        if (!jobs.containsKey(label(a[1]))) {
          return const CommandResult(113, '', 'not found');
        }
        jobs[label(a[1])] = JobState.running;
        return const CommandResult(0, '', '');
    }
    return const CommandResult(1, '', 'usage');
  }

  CommandResult _defaults(List<String> a) {
    final key = a[2];
    final values = defaults.putIfAbsent(a[1], () => {});
    switch (a.first) {
      case 'read':
        final value = values[key];
        return value == null
            ? CommandResult(
                1,
                '',
                'The domain/default pair of (${a[1]}, $key) does not '
                    'exist',
              )
            : CommandResult(0, value, '');
      case 'write':
        values[key] = a[3] == '-bool'
            ? (a[4] == 'true' ? '1' : '0')
            : '{\n    Enabled = 0;\n    Locked = 1;\n}';
        return const CommandResult(0, '', '');
      case 'delete':
        values.remove(key);
        return const CommandResult(0, '', '');
    }
    return const CommandResult(1, '', 'usage');
  }
}
