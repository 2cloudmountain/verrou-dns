import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:verroudns_daemon/src/system/protected_domains.dart';
import 'package:verroudns_daemon/src/system/public_resolvers.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';
import 'package:verroudns_daemon/src/system/windows/windows_api.dart';

/// One adapter's static DNS servers, IPv4 and IPv6 (comma-separated, empty
/// for automatic), as read from the registry.
@immutable
final class AdapterDns {
  const AdapterDns({required this.name, required this.ipv4, this.ipv6});

  factory AdapterDns.fromJson(Map<String, Object?> json) => AdapterDns(
    name: json['name'] is String ? json['name']! as String : '',
    ipv4: json['ipv4'] is String ? json['ipv4']! as String : '',
    ipv6: json['ipv6'] is String ? json['ipv6']! as String : null,
  );

  final String name;
  final String ipv4;

  /// `null` when IPv6 is not bound to the adapter.
  final String? ipv6;

  Map<String, Object?> toJson() => {'name': name, 'ipv4': ipv4, 'ipv6': ipv6};
}

/// A browser policy value (`HKLM\SOFTWARE\Policies\…`).
@immutable
final class BrowserPolicy {
  const BrowserPolicy(this.browser, this.path, this.name, this.value);

  final String browser;
  final String path;
  final String name;

  /// [String] (`REG_SZ`) or [int] (`REG_DWORD`).
  final Object value;
}

/// DNS-over-HTTPS off in the browsers (PLAN §5.2, decision 009 §3), so they
/// use the system DNS, which is VerrouDNS.
const List<BrowserPolicy> kBrowserPolicies = [
  BrowserPolicy(
    'Chrome',
    r'SOFTWARE\Policies\Google\Chrome',
    'DnsOverHttpsMode',
    'off',
  ),
  BrowserPolicy(
    'Edge',
    r'SOFTWARE\Policies\Microsoft\Edge',
    'DnsOverHttpsMode',
    'off',
  ),
  BrowserPolicy(
    'Brave',
    r'SOFTWARE\Policies\BraveSoftware\Brave',
    'DnsOverHttpsMode',
    'off',
  ),
  BrowserPolicy(
    'Firefox',
    r'SOFTWARE\Policies\Mozilla\Firefox\DNSOverHTTPS',
    'Enabled',
    0,
  ),
  BrowserPolicy(
    'Firefox',
    r'SOFTWARE\Policies\Mozilla\Firefox\DNSOverHTTPS',
    'Locked',
    1,
  ),
];

/// Parent keys the policy writes may create; removed at restore only when
/// empty.
const List<String> _parentPolicyKeys = [
  r'SOFTWARE\Policies\Mozilla\Firefox',
  r'SOFTWARE\Policies\Mozilla',
  r'SOFTWARE\Policies\BraveSoftware',
  r'SOFTWARE\Policies\Google',
];

/// A blocking outbound rule of the Windows firewall: outgoing DNS outside
/// the loopback (decision 008 §Décision), and the public resolvers on every
/// port for everyone but the engine (decision 015, F9, F11).
@immutable
final class FirewallRule {
  /// Outgoing DNS (53) and DNS over TLS (853) blocked outside the loopback,
  /// for every account.
  const FirewallRule(this.name, this.protocol)
    : ports = const [53, 853],
      remoteAddresses = loopbackExcluded,
      localUsers = const [],
      summary = '53 et 853 sortants bloqués hors boucle locale';

  /// The public resolvers ([kPublicResolverAddresses]) on every port, for
  /// [resolverUsers] only.
  const FirewallRule.resolvers(this.name, this.protocol)
    : ports = const [],
      remoteAddresses = kPublicResolverAddresses,
      localUsers = resolverUsers,
      summary = 'résolveurs publics bloqués sauf pour le moteur';

  final String name;

  /// `TCP` or `UDP`.
  final String protocol;

  /// Remote ports; empty for every port.
  final List<int> ports;

  /// Remote addresses the rule must cover.
  final List<String> remoteAddresses;

  /// SIDs the rule applies to; empty for every account.
  final List<String> localUsers;

  /// What the rule blocks, for the log (French).
  final String summary;

  /// Every remote address except `127.0.0.0/8` and `::1`.
  static const loopbackExcluded = [
    '0.0.0.0-126.255.255.255',
    '128.0.0.0-255.255.255.255',
    '::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff',
  ];

  /// The interactive sessions (every program the owner starts, elevated or
  /// not), NetworkService (the DNS Client service, which runs Windows' own
  /// DoH) and LocalService. Not SYSTEM: the engine runs as SYSTEM and needs
  /// these resolvers (Cloudflare, Google).
  static const resolverUsers = ['S-1-5-4', 'S-1-5-20', 'S-1-5-19'];

  static const _sidAliases = {
    'IU': 'S-1-5-4',
    'NS': 'S-1-5-20',
    'LS': 'S-1-5-19',
  };

  /// `-LocalUser` of the rule, in the form Windows stores
  /// (`O:LSD:(A;;CC;;;S-1-5-84-0-0-0-0-0)`, seen on 2026-12-13).
  String get localUserSddl =>
      ['O:LSD:', for (final sid in localUsers) '(A;;CC;;;$sid)'].join();

  /// Fields of the registry format that narrow a rule (one profile, one
  /// program or service, a local port or address, one interface, other
  /// users). Our rules never have them: `Set-NetFirewallRule -Profile
  /// Domain` or `-Program …` would otherwise leave a rule that looks right
  /// and blocks nothing (bypass review 2026-12-13).
  static const narrowingFields = {
    'Profile',
    'App',
    'Svc',
    'PFN',
    'LPort',
    'LPort2_10',
    'LA4',
    'LA6',
    'IF',
    'IFType',
    'Platform',
    'Platform2',
    'AppPkgId',
    'SecurityRealmId',
    'LUOwn',
    'RUAuth',
    'RMAuth',
  };

  /// Whether the stored rule ([data], as in the registry) blocks what it
  /// must. A disabled or loosened rule is recreated.
  bool matches(String data) {
    final fields = data.split('|').toSet();
    final protocolNumber = protocol == 'TCP' ? '6' : '17';
    String key(String field) => field.split('=').first;
    final narrowed = fields.any(
      (field) =>
          narrowingFields.contains(key(field)) ||
          (ports.isEmpty && key(field).startsWith('RPort')),
    );
    return !narrowed &&
        fields.contains('Action=Block') &&
        fields.contains('Active=TRUE') &&
        fields.contains('Dir=Out') &&
        fields.contains('Protocol=$protocolNumber') &&
        ports.every((p) => fields.contains('RPort=$p')) &&
        coversRemoteAddresses(data, remoteAddresses) &&
        _hasLocalUsers(fields);
  }

  /// Whether the remote addresses of [data] (`RA4=` and `RA6=` fields, one
  /// address, range or subnet each) still cover [wanted]. A rule with
  /// neither field applies to every address. Keywords (`LocalSubnet`,
  /// `DNS`…) and unreadable values cover nothing (decision 015, F6).
  static bool coversRemoteAddresses(String data, List<String> wanted) {
    final have = [
      for (final field in data.split('|'))
        if (field.startsWith('RA4=') || field.startsWith('RA6='))
          field.substring(4),
    ];
    return have.isEmpty || AddressRange.covers(have, wanted);
  }

  /// No `LUAuth` field (every account) for a rule without [localUsers];
  /// otherwise exactly our allow entries, in any order, aliases accepted. A
  /// deny entry or another account would exempt someone.
  bool _hasLocalUsers(Set<String> fields) {
    final auth = [
      for (final field in fields)
        if (field.startsWith('LUAuth=')) field.substring(7),
    ];
    if (localUsers.isEmpty) return auth.isEmpty;
    if (auth.length != 1) return false;
    final dacl = auth.single.toUpperCase().indexOf('D:');
    if (dacl < 0) return false;
    final entries = RegExp(r'\(([^)]*)\)')
        .allMatches(auth.single.substring(dacl + 2))
        .map((m) => m[1]!)
        .toList();
    final sids = <String>{};
    for (final entry in entries) {
      final parts = entry.split(';');
      if (parts.length != 6 ||
          parts[0].toUpperCase() != 'A' ||
          parts[1].isNotEmpty ||
          !{'CC', '0X1'}.contains(parts[2].toUpperCase())) {
        return false;
      }
      final sid = parts[5].toUpperCase();
      sids.add(_sidAliases[sid] ?? sid);
    }
    return sids.length == entries.length &&
        sids.containsAll(localUsers) &&
        sids.length == localUsers.length;
  }
}

/// Applies and restores the system settings of PLAN §5.2 on Windows
/// (decision 009 §3).
///
/// [enforce] runs on every health tick (15 s): it **reads** first and only
/// writes what is missing. Per-item failures do not stop the others; they
/// are reported together at the end.
final class WindowsSystemAdapter implements SystemAdapter {
  WindowsSystemAdapter({
    required this.network,
    required this.registry,
    required this.commands,
    required this.dnsBackup,
    required this.hosts,
    required String rulePrefixName,
    this.log,
  }) : rules = [
         FirewallRule('$rulePrefixName-DNS-TCP', 'TCP'),
         FirewallRule('$rulePrefixName-DNS-UDP', 'UDP'),
         FirewallRule.resolvers('$rulePrefixName-Resolvers-TCP', 'TCP'),
         FirewallRule.resolvers('$rulePrefixName-Resolvers-UDP', 'UDP'),
       ];

  final NetworkDns network;
  final RegistryAccess registry;
  final CommandRunner commands;

  /// `dns-backup.json`, written by `install` (see [backupDns]).
  final File dnsBackup;

  /// The system hosts file (decision 015, F10, F12).
  final HostsFile hosts;
  final List<FirewallRule> rules;
  final void Function(String message)? log;

  @override
  Set<String> protectedDomains = const {};

  /// NRPT rules set by a group policy, one subkey per rule.
  static const nrptPolicyPath =
      r'SOFTWARE\Policies\Microsoft\Windows NT\DNSClient\DnsPolicyConfig';

  /// NRPT rules set locally (`Add-DnsClientNrptRule`), one subkey per rule.
  static const nrptLocalPath =
      r'SYSTEM\CurrentControlSet\Services\Dnscache\Parameters'
      r'\DnsPolicyConfig';

  static const loopbackV4 = '127.0.0.1';
  static const loopbackV6 = '::1';
  static const firewallPolicyPath =
      r'SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters'
      r'\FirewallPolicy';
  static const firewallRulesPath = '$firewallPolicyPath\\FirewallRules';
  static const _tcpipInterfaces =
      r'SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces';
  static const _tcpip6Interfaces =
      r'SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters\Interfaces';

  static String tcpipPath(String guid) => '$_tcpipInterfaces\\$guid';

  static String tcpip6Path(String guid) => '$_tcpip6Interfaces\\$guid';

  @override
  String get label => 'Windows';

  @override
  String? get warning => _warning;

  /// Set by [enforce]: the rules are in place but block nothing.
  String? _warning;

  static const _firewallProfiles = [
    'DomainProfile',
    'StandardProfile',
    'PublicProfile',
  ];

  /// The firewall turned off is shown, not turned on again: another security
  /// program may have taken over.
  void _checkFirewallOn(List<String> errors) {
    try {
      final off = _firewallProfiles.any(
        (profile) =>
            registry.read('$firewallPolicyPath\\$profile', 'EnableFirewall') ==
            0,
      );
      final warning = off
          ? 'Le pare-feu Windows est désactivé : les règles de VerrouDNS ne '
                'bloquent rien.'
          : null;
      if (warning != null && warning != _warning) log?.call(warning);
      _warning = warning;
    } on Object catch (e) {
      errors.add('état du pare-feu : $e');
    }
  }

  @override
  Future<List<String>> enforce() async {
    final applied = <String>[];
    final errors = <String>[];
    _enforceDns(applied, errors);
    await _enforceFirewall(applied, errors);
    _checkFirewallOn(errors);
    _enforcePolicies(applied, errors);
    final domains = protectedDomains;
    if (domains.isNotEmpty) {
      await _enforceHosts(domains, applied, errors);
      for (final path in [nrptPolicyPath, nrptLocalPath]) {
        _enforceNrpt(path, domains, applied, errors);
      }
    }
    if (errors.isNotEmpty) {
      throw SystemAdapterException(errors, applied: applied);
    }
    return applied;
  }

  @override
  Future<void> restore() async {
    final errors = <String>[];
    _restoreDns(errors);
    await _removeFirewallRules(errors);
    _removePolicies(errors);
    if (errors.isNotEmpty) throw SystemAdapterException(errors);
  }

  // --- Read-only views (install, status, diagnostic tool) ------------------

  /// Adapters that receive the local DNS: all but the loopback and the
  /// tunnels (Teredo, 6to4...), and only those with a TCP/IP key.
  List<NetworkAdapter> managedAdapters() => [
    for (final adapter in network.adapters())
      if (adapter.ifType != NetworkAdapter.ifTypeSoftwareLoopback &&
          adapter.ifType != NetworkAdapter.ifTypeTunnel &&
          registry.keyExists(tcpipPath(adapter.guid)))
        adapter,
  ];

  /// The static DNS of every managed adapter, by GUID.
  Map<String, AdapterDns> currentDns() => {
    for (final adapter in managedAdapters())
      adapter.guid: AdapterDns(
        name: adapter.friendlyName,
        ipv4: _nameServer(tcpipPath(adapter.guid)) ?? '',
        ipv6: _nameServer(tcpip6Path(adapter.guid)),
      ),
  };

  /// The DNS to put back. The loopback alone is what VerrouDNS sets: found
  /// in a backup, it was left by an interrupted removal, and putting it back
  /// would cut the Internet.
  static String _withoutOurDns(String? saved) =>
      saved == null || const [loopbackV4, loopbackV6].contains(saved.trim())
      ? ''
      : saved;

  /// Writes [dnsBackup] from the current settings (`install`, before any
  /// change). Never overwrites an existing backup: it would save VerrouDNS's
  /// own settings.
  Future<Map<String, AdapterDns>> backupDns() async {
    if (dnsBackup.existsSync()) return readDnsBackup();
    final current = currentDns();
    await dnsBackup.parent.create(recursive: true);
    final temp = File('${dnsBackup.path}.tmp');
    await temp.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'schemaVersion': 1,
        'adapters': {
          for (final MapEntry(:key, :value) in current.entries)
            key: value.toJson(),
        },
        'policies': {
          for (final policy in kBrowserPolicies)
            if (registry.read(policy.path, policy.name) case final value?)
              if (value is String || value is int) _policyKey(policy): value,
        },
      }),
      flush: true,
    );
    await temp.rename(dnsBackup.path);
    return current;
  }

  /// The saved settings (empty when missing or unreadable: every adapter
  /// then goes back to automatic).
  Map<String, AdapterDns> readDnsBackup() {
    try {
      if (!dnsBackup.existsSync()) return const {};
      final json = jsonDecode(dnsBackup.readAsStringSync());
      if (json is! Map<String, Object?>) return const {};
      final adapters = json['adapters'];
      if (adapters is! Map<String, Object?>) return const {};
      return {
        for (final MapEntry(:key, :value) in adapters.entries)
          if (value is Map<String, Object?>) key: AdapterDns.fromJson(value),
      };
    } on Object {
      return const {};
    }
  }

  static String _policyKey(BrowserPolicy policy) =>
      '${policy.path}\\${policy.name}';

  /// Browser policies set before the installation, by [_policyKey] (none in
  /// a backup written by an older version).
  Map<String, Object?> _readPolicyBackup() {
    try {
      if (!dnsBackup.existsSync()) return const {};
      final json = jsonDecode(dnsBackup.readAsStringSync());
      return switch (json) {
        {'policies': final Map<String, Object?> saved} => saved,
        _ => const {},
      };
    } on Object {
      return const {};
    }
  }

  /// Our firewall rules found in the registry, by name, with their data.
  Map<String, String> firewallRules() {
    final names = {for (final r in rules) r.name};
    final found = <String, String>{};
    for (final MapEntry(:key, :value)
        in registry.readAll(firewallRulesPath).entries) {
      if (value is! String) continue;
      if (names.contains(key)) {
        found[key] = value;
        continue;
      }
      for (final name in names) {
        if (value.contains('|Name=$name|')) found[name] = value;
      }
    }
    return found;
  }

  // --- DNS -----------------------------------------------------------------

  void _enforceDns(List<String> applied, List<String> errors) {
    final List<NetworkAdapter> adapters;
    try {
      adapters = managedAdapters();
    } on Object catch (e) {
      errors.add('liste des cartes réseau : $e');
      return;
    }
    for (final adapter in adapters) {
      _setIfDifferent(
        adapter,
        tcpipPath(adapter.guid),
        loopbackV4,
        ipv6: false,
        applied: applied,
        errors: errors,
      );
      if (registry.keyExists(tcpip6Path(adapter.guid))) {
        _setIfDifferent(
          adapter,
          tcpip6Path(adapter.guid),
          loopbackV6,
          ipv6: true,
          applied: applied,
          errors: errors,
        );
      }
    }
  }

  void _restoreDns(List<String> errors) {
    final backup = readDnsBackup();
    final List<NetworkAdapter> adapters;
    try {
      adapters = managedAdapters();
    } on Object catch (e) {
      errors.add('liste des cartes réseau : $e');
      return;
    }
    for (final adapter in adapters) {
      final saved = backup[adapter.guid];
      _setIfDifferent(
        adapter,
        tcpipPath(adapter.guid),
        _withoutOurDns(saved?.ipv4),
        ipv6: false,
        errors: errors,
      );
      if (registry.keyExists(tcpip6Path(adapter.guid))) {
        _setIfDifferent(
          adapter,
          tcpip6Path(adapter.guid),
          _withoutOurDns(saved?.ipv6),
          ipv6: true,
          errors: errors,
        );
      }
    }
    _restoreAbsentAdapters(backup, errors);
  }

  /// Adapters unplugged or disabled at the moment are not listed, but keep
  /// our address in the registry: they would come back without any DNS.
  void _restoreAbsentAdapters(
    Map<String, AdapterDns> backup,
    List<String> errors,
  ) {
    for (final (interfaces, ours, ipv6) in [
      (_tcpipInterfaces, loopbackV4, false),
      (_tcpip6Interfaces, loopbackV6, true),
    ]) {
      try {
        for (final guid in registry.subKeys(interfaces)) {
          final path = '$interfaces\\$guid';
          if (_nameServer(path)?.trim() != ours) continue;
          // GUIDs differ in case between the two sources.
          final saved = [
            for (final MapEntry(:key, :value) in backup.entries)
              if (key.toLowerCase() == guid.toLowerCase()) value,
          ].firstOrNull;
          registry.writeString(
            path,
            'NameServer',
            _withoutOurDns(ipv6 ? saved?.ipv6 : saved?.ipv4),
          );
          log?.call('DNS de la carte absente $guid : restauré.');
        }
      } on Object catch (e) {
        errors.add('cartes réseau absentes : $e');
      }
    }
  }

  void _setIfDifferent(
    NetworkAdapter adapter,
    String path,
    String wanted, {
    required bool ipv6,
    required List<String> errors,
    List<String>? applied,
  }) {
    final family = ipv6 ? 'IPv6' : 'IPv4';
    try {
      final current = _nameServer(path) ?? '';
      if (_sameServers(current, wanted)) return;
      network.setDnsServers(adapter.guid, _canonical(wanted), ipv6: ipv6);
      final message =
          'DNS $family de « ${adapter.friendlyName} » : '
          '${current.isEmpty ? 'automatique' : current} → '
          '${wanted.isEmpty ? 'automatique' : wanted}';
      applied?.add(message);
      log?.call(message);
    } on Object catch (e) {
      errors.add('DNS $family de « ${adapter.friendlyName} » : $e');
    }
  }

  String? _nameServer(String path) {
    final value = registry.read(path, 'NameServer');
    return value is String ? value : null;
  }

  static List<String> _servers(String text) => [
    for (final part in text.split(RegExp(r'[,\s]+')))
      if (part.isNotEmpty) part.toLowerCase(),
  ];

  static bool _sameServers(String a, String b) {
    final x = _servers(a);
    final y = _servers(b);
    return x.length == y.length &&
        [for (var i = 0; i < x.length; i++) x[i] == y[i]].every((ok) => ok);
  }

  static String _canonical(String text) => _servers(text).join(',');

  // --- Firewall -------------------------------------------------------------

  Future<void> _enforceFirewall(
    List<String> applied,
    List<String> errors,
  ) async {
    final Map<String, String> existing;
    try {
      existing = firewallRules();
    } on Object catch (e) {
      errors.add('lecture du pare-feu : $e');
      return;
    }
    for (final rule in rules) {
      final data = existing[rule.name];
      if (data != null && rule.matches(data)) continue;
      final result = await commands.run('powershell.exe', [
        ..._powershellArgs,
        createRuleScript(rule),
      ]);
      if (result.ok) {
        final message =
            'Pare-feu : règle ${rule.name} '
            '${data == null ? 'créée' : 'recréée'} '
            '(${rule.protocol}, ${rule.summary})';
        applied.add(message);
        log?.call(message);
      } else {
        errors.add('règle ${rule.name} : $result');
      }
    }
  }

  Future<void> _removeFirewallRules(List<String> errors) async {
    final result = await commands.run('powershell.exe', [
      ..._powershellArgs,
      removeRulesScript(rules),
    ]);
    if (!result.ok) errors.add('suppression des règles du pare-feu : $result');
  }

  /// Removes the rules that exist. A missing rule is not an error: even
  /// silenced, it makes `powershell -Command` exit with 1 (seen by the
  /// system test on 2026-12-08). A rule that exists but cannot be removed
  /// still fails (`-ErrorAction Stop`).
  @visibleForTesting
  static String removeRulesScript(List<FirewallRule> rules) {
    final names = rules.map((r) => _quote(r.name)).join(',');
    return [
      '\$found = Get-NetFirewallRule -Name $names $_silently',
      r'if ($found) { $found | Remove-NetFirewallRule -ErrorAction Stop }',
      'exit 0',
    ].join('; ');
  }

  static const _powershellArgs = [
    '-NoProfile',
    '-NonInteractive',
    '-ExecutionPolicy',
    'Bypass',
    '-Command',
  ];

  /// Removes any rule of that name, then creates it (PowerShell stops at the
  /// first error: `$ErrorActionPreference = 'Stop'`).
  @visibleForTesting
  static String createRuleScript(FirewallRule rule) => [
    r"$ErrorActionPreference = 'Stop'",
    'Remove-NetFirewallRule -Name ${_quote(rule.name)} $_silently',
    [
      'New-NetFirewallRule',
      '-Name ${_quote(rule.name)}',
      '-DisplayName ${_quote(rule.name)}',
      '-Description ${_quote('VerrouDNS : ${rule.summary}')}',
      '-Direction Outbound',
      '-Action Block',
      '-Protocol ${rule.protocol}',
      if (rule.ports.isNotEmpty) '-RemotePort ${rule.ports.join(',')}',
      '-RemoteAddress ${rule.remoteAddresses.map(_quote).join(',')}',
      if (rule.localUsers.isNotEmpty)
        '-LocalUser ${_quote(rule.localUserSddl)}',
      '-Profile Any',
      '-Enabled True',
      '| Out-Null',
    ].join(' '),
  ].join('; ');

  static const _silently = '-ErrorAction SilentlyContinue';

  static String _quote(String text) => "'${text.replaceAll("'", "''")}'";

  // --- Overrides of a locked domain (decision 015, F10, F12) ---------------

  Future<void> _enforceHosts(
    Set<String> domains,
    List<String> applied,
    List<String> errors,
  ) async {
    try {
      for (final message in await hosts.enforce(domains)) {
        applied.add(message);
        log?.call(message);
      }
    } on Object catch (e) {
      errors.add('fichier hosts : $e');
    }
  }

  /// Deletes the NRPT rules under [path] whose namespace (`Name`) targets a
  /// locked domain; the rules for any other namespace stay.
  void _enforceNrpt(
    String path,
    Set<String> domains,
    List<String> applied,
    List<String> errors,
  ) {
    final List<String> ruleKeys;
    try {
      ruleKeys = registry.subKeys(path);
    } on Object catch (e) {
      errors.add('lecture des règles NRPT : $e');
      return;
    }
    for (final rule in ruleKeys) {
      final rulePath = '$path\\$rule';
      try {
        final namespaces = switch (registry.read(rulePath, 'Name')) {
          final String one => [one],
          final List<Object?> many => many.whereType<String>().toList(),
          _ => const <String>[],
        };
        final targeted = [
          for (final namespace in namespaces)
            if (targetsProtected(namespace, domains)) namespace,
        ];
        if (targeted.isEmpty) continue;
        registry.deleteKey(rulePath);
        final message =
            'NRPT : règle $rule supprimée (${namespaces.join(', ')} : '
            'domaine verrouillé)';
        applied.add(message);
        log?.call(message);
      } on Object catch (e) {
        errors.add('règle NRPT $rule : $e');
      }
    }
  }

  // --- Browser policies -----------------------------------------------------

  void _enforcePolicies(List<String> applied, List<String> errors) {
    for (final policy in kBrowserPolicies) {
      try {
        if (registry.read(policy.path, policy.name) == policy.value) continue;
        switch (policy.value) {
          case final String text:
            registry.writeString(policy.path, policy.name, text);
          case final int number:
            registry.writeDword(policy.path, policy.name, number);
        }
        final message =
            'Navigateur ${policy.browser} : ${policy.name} = ${policy.value}';
        applied.add(message);
        log?.call(message);
      } on Object catch (e) {
        errors.add('stratégie ${policy.browser} ${policy.name} : $e');
      }
    }
  }

  void _removePolicies(List<String> errors) {
    final saved = _readPolicyBackup();
    for (final policy in kBrowserPolicies) {
      try {
        switch (saved[_policyKey(policy)]) {
          case final String text:
            registry.writeString(policy.path, policy.name, text);
          case final int number:
            registry.writeDword(policy.path, policy.name, number);
          default:
            registry
              ..deleteValue(policy.path, policy.name)
              ..deleteKeyIfEmpty(policy.path);
        }
      } on Object catch (e) {
        errors.add('stratégie ${policy.browser} ${policy.name} : $e');
      }
    }
    for (final path in _parentPolicyKeys) {
      try {
        registry.deleteKeyIfEmpty(path);
      } on Object catch (e) {
        errors.add('clé $path : $e');
      }
    }
  }
}
