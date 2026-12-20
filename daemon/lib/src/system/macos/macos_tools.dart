import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/public_resolvers.dart';

// Thin layers over the macOS tools the adapter needs (decision 011 §3):
// `networksetup`, `scutil`, `pfctl`, `defaults`. Each builds the commands and
// reads their output; the parsers are pure functions, tested on outputs
// copied from a real Mac (decision 010).

/// The local DNS, IPv4 then IPv6.
const List<String> kLoopbackDns = ['127.0.0.1', '::1'];

/// A tool answered with an error.
final class MacToolException implements Exception {
  MacToolException(this.message);

  final String message;

  @override
  String toString() => message;
}

Future<CommandResult> _ok(
  CommandRunner commands,
  String executable,
  List<String> arguments, {
  String? stdin,
}) async {
  final result = await commands.run(executable, arguments, stdin: stdin);
  if (!result.ok) {
    throw MacToolException(
      '${formatCommandLine(executable, arguments)} : $result',
    );
  }
  return result;
}

// --- networksetup ----------------------------------------------------------

const String kNetworkSetup = '/usr/sbin/networksetup';

/// Network services of `networksetup -listallnetworkservices`, without the
/// header line; a disabled service (`*Name`) keeps its name without the star.
List<String> parseNetworkServices(String output) => [
  for (final line in output.split('\n').skip(1))
    if (line.startsWith('*'))
      line.substring(1)
    else if (line.trim().isNotEmpty)
      line,
];

/// DNS servers of `networksetup -getdnsservers` (empty: automatic).
List<String> parseDnsServers(String output) {
  if (output.contains("aren't any DNS Servers")) return const [];
  if (output.contains('Error')) throw MacToolException(output.trim());
  return [
    for (final line in output.split('\n'))
      if (line.trim().isNotEmpty) line.trim(),
  ];
}

/// Static DNS of the network services (plan §5.3).
final class NetworkSetup {
  NetworkSetup(this.commands);

  final CommandRunner commands;

  Future<List<String>> services() async => parseNetworkServices(
    (await _ok(commands, kNetworkSetup, ['-listallnetworkservices'])).stdout,
  );

  Future<List<String>> dnsServers(String service) async {
    final result = await _ok(commands, kNetworkSetup, [
      '-getdnsservers',
      service,
    ]);
    return parseDnsServers(result.stdout);
  }

  /// [servers] empty: back to automatic (`Empty`).
  Future<void> setDnsServers(String service, List<String> servers) async {
    final result = await _ok(commands, kNetworkSetup, [
      '-setdnsservers',
      service,
      if (servers.isEmpty) 'Empty' else ...servers,
    ]);
    if (result.stdout.contains('Error')) {
      throw MacToolException(result.stdout);
    }
  }
}

// --- scutil -----------------------------------------------------------------

const String kScutil = '/usr/sbin/scutil';

/// Keys of a `scutil` `list` answer (`subKey [0] = State:/…`).
List<String> parseScutilList(String output) => [
  for (final match in RegExp(r'subKey \[\d+\] = (\S+)').allMatches(output))
    match[1]!,
];

/// `ServerAddresses` of a `scutil` `show` answer; `null` when the key does
/// not exist, empty when the dictionary has no addresses.
List<String>? parseServerAddresses(String output) {
  if (output.contains('No such key')) return null;
  final lines = output.split('\n');
  final start = lines.indexWhere(
    (l) => l.trim().startsWith('ServerAddresses : <array> {'),
  );
  if (start < 0) return const [];
  final addresses = <String>[];
  for (final line in lines.skip(start + 1)) {
    final trimmed = line.trim();
    if (trimmed == '}') break;
    final match = RegExp(r'^\d+ : (\S+)$').firstMatch(trimmed);
    if (match != null) addresses.add(match[1]!);
  }
  return addresses;
}

/// Name servers of the default resolver in `scutil --dns`: the first
/// resolver of the main section that is not limited to a domain. Empty when
/// there is none.
List<String> parseDefaultResolver(String output) {
  final main = output.split('DNS configuration (for scoped queries)').first;
  final blocks = main.split(RegExp(r'\nresolver #\d+\n')).skip(1);
  for (final block in blocks) {
    if (RegExp(r'^\s*domain\s*:', multiLine: true).hasMatch(block)) continue;
    final servers = [
      for (final m in RegExp(
        r'^\s*nameserver\[\d+\] : (\S+)',
        multiLine: true,
      ).allMatches(block))
        m[1]!,
    ];
    if (servers.isNotEmpty) return servers;
  }
  return const [];
}

/// The dynamic store (`State:/Network/Service/*/DNS`), where VPNs publish
/// their DNS (decision 010 §2).
final class DynamicStore {
  DynamicStore(this.commands);

  final CommandRunner commands;

  /// Pattern of every service's published DNS.
  static const serviceDnsPattern = 'State:/Network/Service/[^/]+/DNS';

  Future<List<String>> serviceDnsKeys() async => parseScutilList(
    (await _ok(
      commands,
      kScutil,
      const [],
      stdin: 'list $serviceDnsPattern\n',
    )).stdout,
  );

  /// `null` when [key] does not exist.
  Future<List<String>?> serverAddresses(String key) async =>
      parseServerAddresses(
        (await _ok(commands, kScutil, const [], stdin: 'show $key\n')).stdout,
      );

  /// Replaces only `ServerAddresses` of [key], keeping its other entries.
  Future<void> setServerAddresses(String key, List<String> addresses) async {
    await _ok(
      commands,
      kScutil,
      const [],
      stdin:
          'get $key\n'
          'd.add ServerAddresses * ${addresses.join(' ')}\n'
          'set $key\n',
    );
  }

  /// Name servers of the default resolver actually in use.
  Future<List<String>> defaultResolver() async =>
      parseDefaultResolver((await _ok(commands, kScutil, ['--dns'])).stdout);
}

// --- pfctl ------------------------------------------------------------------

const String kPfctl = '/sbin/pfctl';

/// pf table of the public resolvers, inside the anchor (decision 015, F9).
const String kResolverTable = 'verroudns_resolvers';

const String _dnsRule =
    'block drop out quick on ! lo0 proto { udp tcp } '
    'from any to any port { 53 853 }';

const String _resolverRule =
    'block drop out quick on ! lo0 proto { udp tcp } '
    'from any to <$kResolverTable> user != 0';

/// Rules of the VerrouDNS anchor (decision 010 §1): outgoing DNS (53) and
/// DNS over TLS (853) blocked everywhere but on the loopback; the public
/// resolvers blocked on every port for every account but root, the engine
/// (decision 015, F9). The table is `const`: only a reload changes it.
final String kAnchorRules = [
  'table <$kResolverTable> const { ${kPublicResolverAddresses.join(', ')} }',
  _dnsRule,
  _resolverRule,
  '',
].join('\n');

/// What `pfctl -a <anchor> -sr` prints for the DNS rule (seen in the
/// spike, decision 010).
const Set<String> kExpectedDnsRules = {
  'block drop out quick on ! lo0 proto udp from any to any port = 53',
  'block drop out quick on ! lo0 proto udp from any to any port = 853',
  'block drop out quick on ! lo0 proto tcp from any to any port = 53',
  'block drop out quick on ! lo0 proto tcp from any to any port = 853',
};

/// What `pfctl -a <anchor> -sr` should print once [kAnchorRules] is loaded
/// (the resolver rules are to check in the VM, M-21).
const Set<String> kExpectedAnchorRules = {
  ...kExpectedDnsRules,
  // ignore: lines_longer_than_80_chars, a pfctl line
  'block drop out quick on ! lo0 proto udp from any to <verroudns_resolvers> user != 0',
  // ignore: lines_longer_than_80_chars, a pfctl line
  'block drop out quick on ! lo0 proto tcp from any to <verroudns_resolvers> user != 0',
};

/// Whether [rules] (from `pfctl -sr`) are those of [kAnchorRules] and
/// nothing else. The resolver rules are matched loosely (a table count, or
/// `root` instead of `0`): not yet seen printed on a real Mac.
bool isExpectedAnchor(Set<String> rules) {
  final resolver = RegExp(
    '^block drop out quick on ! lo0 proto (udp|tcp) from any to '
    '<$kResolverTable(:\\d+)?> user != (0|root)\$',
  );
  final protocols = <String>{};
  for (final rule in rules) {
    if (kExpectedDnsRules.contains(rule)) continue;
    final match = resolver.firstMatch(rule);
    if (match == null) return false;
    protocols.add(match[1]!);
  }
  return kExpectedDnsRules.every(rules.contains) &&
      rules.length == kExpectedDnsRules.length + 2 &&
      protocols.length == 2;
}

/// Rule lines of `pfctl -sr` (the `ALTQ` notices are not rules).
Set<String> parsePfRules(String output) => {
  for (final line in output.split('\n'))
    if (RegExp(r'^(block|pass|match)\b').hasMatch(line.trim())) line.trim(),
};

/// Lines of the main ruleset printed by `pfctl -sr`, in order (rules and
/// anchor calls; the `ALTQ` notices are left out).
List<String> parsePfRuleLines(String output) => [
  for (final line in output.split('\n'))
    if (RegExp(r'^(block|pass|match|anchor)\b').hasMatch(line.trim()))
      line.trim(),
];

/// What lets DNS out before [anchor] is evaluated, in the main ruleset
/// [rules] (`pfctl -sr`, in order; decision 015, F13): the `pass … quick`
/// rules that let port 53 or 853 out, and whether an `anchor "…" all` call
/// reaches [anchor] at all. Reported, never removed: `/etc/pf.conf` also
/// holds the owner's own settings.
({List<String> passRules, bool anchorCalled}) findPfBypass(
  List<String> rules,
  String anchor,
) {
  final passRules = <String>[];
  for (final rule in rules) {
    if (_callsAnchor(rule, anchor)) {
      return (passRules: passRules, anchorCalled: true);
    }
    if (letsDnsOut(rule)) passRules.add(rule);
  }
  return (passRules: passRules, anchorCalled: false);
}

/// Whether [rule] is an `anchor "<name>" all` call that evaluates [anchor]:
/// the same name, or a parent wildcard (`com.apple/*`, `*`).
bool _callsAnchor(String rule, String anchor) {
  final match = RegExp(r'^anchor "([^"]+)"(?: all)?$').firstMatch(rule);
  if (match == null) return false;
  final name = match[1]!;
  if (name == anchor || name == '*') return true;
  return name.endsWith('/*') &&
      anchor.startsWith(name.substring(0, name.length - 1));
}

/// Whether the `pfctl -sr` line [rule] is a `pass … quick` rule that lets
/// port 53 or 853 out on an interface other than the loopback.
bool letsDnsOut(String rule) {
  if (!rule.startsWith('pass ')) return false;
  if (RegExp(r'^pass in\b').hasMatch(rule)) return false;
  if (!RegExp(r'\bquick\b').hasMatch(rule)) return false;
  final on = RegExp(r'\bon (!\s*)?(\S+)').firstMatch(rule);
  if (on != null && on[1] == null && on[2]!.startsWith('lo')) return false;
  final proto = RegExp(r'\bproto (\S+)').firstMatch(rule)?[1];
  if (proto != null && proto != 'tcp' && proto != 'udp') return false;
  final to = ' to '.allMatches(rule).firstOrNull;
  if (to == null) return true; // `pass out quick all`
  return _portAllows(rule.substring(to.end), 53) ||
      _portAllows(rule.substring(to.end), 853);
}

/// Whether the destination port spec at the start of [rest] (what follows
/// `to`) lets [port] through; no `port` means every port.
bool _portAllows(String rest, int port) {
  final match = RegExp(
    r'\bport (?:(=|!=|<=|>=|<|>) (\S+)|(\S+?) ?(:|><|<>) ?(\S+)|(\S+))',
  ).firstMatch(rest);
  if (match == null) return true;
  int? value(String? text) =>
      text == null ? null : (int.tryParse(text) ?? _portNames[text]);
  if (match[1] != null) {
    final n = value(match[2]);
    if (n == null) return match[1] == '!=';
    return switch (match[1]) {
      '=' => port == n,
      '!=' => port != n,
      '<' => port < n,
      '<=' => port <= n,
      '>' => port > n,
      _ => port >= n,
    };
  }
  if (match[4] != null) {
    final low = value(match[3]);
    final high = value(match[5]);
    if (low == null || high == null) return false;
    return switch (match[4]) {
      ':' => port >= low && port <= high,
      '><' => port > low && port < high,
      _ => port < low || port > high,
    };
  }
  return value(match[6]) == port;
}

/// Service names `pfctl` may print instead of the DNS ports.
const Map<String, int> _portNames = {'domain': 53, 'domain-s': 853};

/// Whether `pfctl -s info` says `Status: Enabled`.
bool parsePfEnabled(String output) =>
    RegExp('^Status: Enabled', multiLine: true).hasMatch(output);

/// Token of `pfctl -E` (`Token : 1234…`), `null` when absent.
String? parsePfToken(String output) =>
    RegExp(r'Token : (\d+)').firstMatch(output)?[1];

/// The packet filter: the VerrouDNS anchor, and `pf` itself.
final class PacketFilter {
  PacketFilter(this.commands, {required this.anchor});

  final CommandRunner commands;

  /// `com.apple/verroudns` or `com.apple/verroudns-dev`.
  final String anchor;

  /// Rules of the anchor; empty when it does not exist (after a reboot,
  /// `pfctl` answers `DIOCGETRULES: Invalid argument`).
  Future<Set<String>> anchorRules() async {
    final result = await commands.run(kPfctl, ['-a', anchor, '-sr']);
    if (!result.ok) {
      if (result.stderr.contains('DIOCGETRULES')) return const {};
      throw MacToolException('pfctl -a $anchor -sr : $result');
    }
    return parsePfRules(result.stdout);
  }

  /// Entries of the resolver table of the anchor; empty when it does not
  /// exist or cannot be read (the anchor is then loaded again).
  Future<List<String>> resolverTable() async {
    final result = await commands.run(kPfctl, [
      '-a',
      anchor,
      '-t',
      kResolverTable,
      '-T',
      'show',
    ]);
    if (!result.ok) return const [];
    return [
      for (final line in result.stdout.split('\n'))
        if (line.trim().isNotEmpty) line.trim(),
    ];
  }

  /// Lines of the main ruleset, in order (`pfctl -sr`).
  Future<List<String>> mainRules() async =>
      parsePfRuleLines((await _ok(commands, kPfctl, ['-sr'])).stdout);

  Future<void> loadAnchor() async {
    await _ok(commands, kPfctl, ['-a', anchor, '-f', '-'], stdin: kAnchorRules);
  }

  Future<void> flushAnchor() async {
    await _ok(commands, kPfctl, ['-a', anchor, '-F', 'all']);
  }

  Future<bool> isEnabled() async =>
      parsePfEnabled((await _ok(commands, kPfctl, ['-s', 'info'])).stdout);

  /// `pfctl -E`: enables `pf` and returns the reference token to release.
  Future<String?> enable() async {
    final result = await _ok(commands, kPfctl, ['-E']);
    return parsePfToken('${result.stdout}\n${result.stderr}');
  }

  /// `pfctl -X`: releases our reference (`pf` stays enabled while other
  /// references exist).
  Future<void> release(String token) async {
    await _ok(commands, kPfctl, ['-X', token]);
  }
}

// --- defaults (Firefox) -----------------------------------------------------

const String kDefaults = '/usr/bin/defaults';

/// The Firefox policy domain read by Firefox on macOS (decision 010 §4).
const String kFirefoxDomain = '/Library/Preferences/org.mozilla.firefox';

/// The policy domains of Firefox Developer Edition and Nightly, which read
/// their own (decision 015, F9).
const String kFirefoxDevDomain =
    '/Library/Preferences/org.mozilla.firefoxdeveloperedition';
const String kFirefoxNightlyDomain = '/Library/Preferences/org.mozilla.nightly';

/// Every Firefox policy domain VerrouDNS applies, with the browser's name.
const Map<String, String> kFirefoxDomains = {
  kFirefoxDomain: 'Firefox',
  kFirefoxDevDomain: 'Firefox Developer Edition',
  kFirefoxNightlyDomain: 'Firefox Nightly',
};

/// Whether `defaults read <domain> EnterprisePoliciesEnabled` is true.
bool parseDefaultsBool(String output) => output.trim() == '1';

/// Whether `defaults read <domain> DNSOverHTTPS` is `{ Enabled = 0;
/// Locked = 1; }`.
bool parseDohPolicy(String output) =>
    RegExp(r'\bEnabled = 0;').hasMatch(output) &&
    RegExp(r'\bLocked = 1;').hasMatch(output);

/// Firefox's DNS over HTTPS policy, in the system preferences, for every
/// domain of [kFirefoxDomains] (Firefox, Developer Edition, Nightly).
final class FirefoxPolicy {
  FirefoxPolicy(this.commands);

  final CommandRunner commands;

  static const enterpriseKey = 'EnterprisePoliciesEnabled';
  static const dohKey = 'DNSOverHTTPS';

  /// Both keys VerrouDNS writes.
  static const List<String> keys = [enterpriseKey, dohKey];

  /// The raw value of [key] in [domain], `null` when it does not exist.
  Future<String?> read(String key, {String domain = kFirefoxDomain}) async {
    final result = await commands.run(kDefaults, ['read', domain, key]);
    return result.ok ? result.stdout : null;
  }

  /// Whether the policy is in place in every domain.
  Future<bool> isApplied() async {
    for (final domain in kFirefoxDomains.keys) {
      if (!await isAppliedTo(domain)) return false;
    }
    return true;
  }

  Future<bool> isAppliedTo(String domain) async {
    final enterprise = await read(enterpriseKey, domain: domain);
    final doh = await read(dohKey, domain: domain);
    return enterprise != null &&
        parseDefaultsBool(enterprise) &&
        doh != null &&
        parseDohPolicy(doh);
  }

  /// Writes the policy in every domain.
  Future<void> apply() async {
    for (final domain in kFirefoxDomains.keys) {
      await applyTo(domain);
    }
  }

  Future<void> applyTo(String domain) async {
    await _ok(commands, kDefaults, [
      'write',
      domain,
      enterpriseKey,
      '-bool',
      'true',
    ]);
    await _ok(commands, kDefaults, [
      'write',
      domain,
      dohKey,
      '-dict',
      'Enabled',
      '-bool',
      'false',
      'Locked',
      '-bool',
      'true',
    ]);
  }

  /// Deletes [key] from [domain] (nothing when it is already absent).
  Future<void> delete(String key, {String domain = kFirefoxDomain}) async {
    if (await read(key, domain: domain) == null) return;
    await _ok(commands, kDefaults, ['delete', domain, key]);
  }
}
