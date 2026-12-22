import 'dart:convert';
import 'dart:io';

import 'package:verroudns_daemon/src/system/macos/macos_tools.dart';
import 'package:verroudns_daemon/src/system/protected_domains.dart';
import 'package:verroudns_daemon/src/system/public_resolvers.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';

/// System settings of VerrouDNS on macOS (decisions 010 and 011 §3):
/// - DNS of every network service → `127.0.0.1` and `::1`;
/// - DNS published by VPNs in the dynamic store → `127.0.0.1`;
/// - `pf` anchor blocking outgoing DNS (53, 853), and `pf` enabled;
/// - Firefox's DNS over HTTPS disabled by policy (Firefox, Developer
///   Edition, Nightly);
/// - hosts entries and `/etc/resolver` files aimed at a locked domain put
///   aside (decision 015, F10, F12);
/// - `pass … quick` rules letting DNS out before the anchor reported
///   (decision 015, F13).
///
/// [enforce] runs on every health tick (15 s) and on every network change.
/// It **reads** first and only writes what differs. Per-item failures do not
/// stop the others; they are reported together at the end.
final class MacSystemAdapter implements SystemAdapter {
  MacSystemAdapter({
    required this.network,
    required this.store,
    required this.filter,
    required this.firefox,
    required this.dnsBackup,
    required this.scutilBackup,
    required this.pfToken,
    required this.hosts,
    required this.resolverDirectory,
    this.log,
  });

  final NetworkSetup network;
  final DynamicStore store;
  final PacketFilter filter;
  final FirefoxPolicy firefox;

  /// `/etc/hosts` (decision 015, F10, F12).
  final HostsFile hosts;

  /// `/etc/resolver`: one file per domain, each naming its own name servers
  /// (decision 015, F10).
  final Directory resolverDirectory;

  /// Where the `/etc/resolver` files aimed at a locked domain are moved: in
  /// the data folder, so `uninstall` archives them.
  Directory get resolverAside =>
      Directory('${dnsBackup.parent.path}/resolver-off');

  @override
  Set<String> protectedDomains = const {};

  /// Last `pf` bypass reported (logged once).
  String? _pfBypassSeen;

  /// `dns-backup.json`, written by `install` (see [backup]).
  final File dnsBackup;

  /// `scutil-backup.json`: published addresses before the rewrite.
  final File scutilBackup;

  /// `pf-token`: our `pfctl -E` reference, if we took one.
  final File pfToken;

  final void Function(String message)? log;

  /// Last default resolver that bypassed the local DNS (logged once).
  String? _bypassSeen;

  /// The default resolver does not use the local DNS (an encrypted DNS
  /// profile, a network extension…): shown, not fixed (decision 011 §3).
  String? get bypassWarning => _bypassSeen;

  @override
  String? get warning => _bypassSeen == null
      ? null
      : 'Le résolveur par défaut du système vise $_bypassSeen, pas le DNS '
            'local (profil de DNS chiffré, extension réseau ?).';

  @override
  String get label => 'macOS';

  @override
  Future<List<String>> enforce() async {
    final applied = <String>[];
    final errors = <String>[];
    await _guard(errors, 'DNS des services', () => _enforceServices(applied));
    await _guard(errors, 'DNS publiés', () => _enforceStore(applied));
    await _guard(errors, 'pf', () => _enforceFilter(applied));
    await _guard(errors, 'pf (règles principales)', _checkPfOrder);
    await _guard(errors, 'Firefox', () => _enforceFirefox(applied));
    await _guard(errors, 'résolveur', _checkResolver);
    final domains = protectedDomains;
    if (domains.isNotEmpty) {
      await _guard(errors, 'fichier hosts', () async {
        applied.addAll(await hosts.enforce(domains));
      });
      await _guard(
        errors,
        resolverDirectory.path,
        () => _enforceResolverFiles(domains, applied),
      );
    }
    if (errors.isNotEmpty) {
      throw SystemAdapterException(errors, applied: applied);
    }
    return applied;
  }

  @override
  Future<void> restore() async {
    final errors = <String>[];
    final saved = readBackup();
    await _guard(errors, 'pf', () => _restoreFilter(saved));
    await _guard(errors, 'DNS publiés', _restoreStore);
    await _guard(errors, 'DNS des services', () => _restoreServices(saved));
    await _guard(errors, 'Firefox', () => _restoreFirefox(saved));
    if (errors.isNotEmpty) throw SystemAdapterException(errors);
  }

  // --- Backup (install) -----------------------------------------------------

  /// Writes [dnsBackup] from the current settings (`install`, before any
  /// change). Never overwrites an existing backup: it would save VerrouDNS's
  /// own settings.
  Future<MacBackup> backup() async {
    if (dnsBackup.existsSync()) return readBackup();
    final services = <String, List<String>>{};
    for (final service in await network.services()) {
      services[service] = _withoutOurDns(await network.dnsServers(service));
    }
    final value = MacBackup(
      services: services,
      firefoxEnterprise:
          await firefox.read(FirefoxPolicy.enterpriseKey) != null,
      firefoxDoh: await firefox.read(FirefoxPolicy.dohKey) != null,
      firefoxOtherKeys: {
        for (final domain in kFirefoxDomains.keys)
          if (domain != kFirefoxDomain)
            domain: {
              for (final key in FirefoxPolicy.keys)
                if (await firefox.read(key, domain: domain) != null) key,
            },
      },
      pfEnabled: await filter.isEnabled(),
    );
    await _writeJson(dnsBackup, value.toJson());
    return value;
  }

  /// The saved settings; when missing or unreadable, every service goes
  /// back to automatic and our Firefox keys are deleted.
  MacBackup readBackup() {
    final json = _readJson(dnsBackup);
    return json == null ? const MacBackup.empty() : MacBackup.fromJson(json);
  }

  // --- Network services -----------------------------------------------------

  Future<void> _enforceServices(List<String> applied) async {
    final problems = <String>[];
    for (final service in await network.services()) {
      try {
        final current = await network.dnsServers(service);
        if (_sameList(current, kLoopbackDns)) continue;
        await network.setDnsServers(service, kLoopbackDns);
        applied.add('DNS de « $service » → 127.0.0.1, ::1');
      } on Object catch (e) {
        problems.add('« $service » : $e');
      }
    }
    if (problems.isNotEmpty) throw MacToolException(problems.join(' ; '));
  }

  Future<void> _restoreServices(MacBackup saved) async {
    final problems = <String>[];
    for (final service in await network.services()) {
      final original = _withoutOurDns(saved.services[service]);
      try {
        await network.setDnsServers(service, original);
        log?.call(
          'Restauration : DNS de « $service » → '
          '${original.isEmpty ? 'automatique' : original.join(', ')}',
        );
      } on Object catch (e) {
        problems.add('« $service » : $e');
      }
    }
    if (problems.isNotEmpty) throw MacToolException(problems.join(' ; '));
  }

  /// The DNS to put back. Loopback alone is what VerrouDNS sets: found in a
  /// backup, it was left by an interrupted removal, and putting it back
  /// would cut the Internet.
  static List<String> _withoutOurDns(List<String>? servers) =>
      servers == null || servers.every(kLoopbackDns.contains)
      ? const []
      : servers;

  // --- Dynamic store (VPN) --------------------------------------------------

  Future<void> _enforceStore(List<String> applied) async {
    final keys = await store.serviceDnsKeys();
    final saved = _readStoreBackup();
    final kept = {for (final key in keys) key: ?saved[key]};
    var changed = kept.length != saved.length;
    final problems = <String>[];
    for (final key in keys) {
      try {
        final addresses = await store.serverAddresses(key);
        if (addresses == null || addresses.isEmpty) continue;
        if (addresses.every(kLoopbackDns.contains)) continue;
        kept[key] = addresses;
        changed = true;
        // Saved before the rewrite: an interrupted rewrite still restores.
        await _writeJson(scutilBackup, kept);
        await store.setServerAddresses(key, const ['127.0.0.1']);
        applied.add(
          'DNS publié ${_shortKey(key)} (${addresses.join(', ')}) → '
          '127.0.0.1',
        );
      } on Object catch (e) {
        problems.add('${_shortKey(key)} : $e');
      }
    }
    if (changed) await _writeJson(scutilBackup, kept);
    if (problems.isNotEmpty) throw MacToolException(problems.join(' ; '));
  }

  Future<void> _restoreStore() async {
    final saved = _readStoreBackup();
    final problems = <String>[];
    for (final MapEntry(:key, :value) in saved.entries) {
      try {
        final current = await store.serverAddresses(key);
        // Gone, or republished by its owner since: nothing to put back.
        if (current == null || !_sameList(current, const ['127.0.0.1'])) {
          continue;
        }
        await store.setServerAddresses(key, value);
        log?.call(
          'Restauration : DNS publié ${_shortKey(key)} → '
          '${value.join(', ')}',
        );
      } on Object catch (e) {
        problems.add('${_shortKey(key)} : $e');
      }
    }
    if (problems.isNotEmpty) throw MacToolException(problems.join(' ; '));
    if (scutilBackup.existsSync()) await scutilBackup.delete();
  }

  Map<String, List<String>> _readStoreBackup() {
    final json = _readJson(scutilBackup);
    if (json == null) return {};
    return {
      for (final MapEntry(:key, :value) in json.entries)
        if (value is List<Object?>) key: [...value.whereType<String>()],
    };
  }

  // --- pf ---------------------------------------------------------------

  Future<void> _enforceFilter(List<String> applied) async {
    final rules = await filter.anchorRules();
    final table = await filter.resolverTable();
    if (!isExpectedAnchor(rules) ||
        !AddressRange.covers(table, kPublicResolverAddresses)) {
      await filter.loadAnchor();
      applied.add(
        'pf : ancre ${filter.anchor} chargée (53 et 853 bloqués, '
        'résolveurs publics bloqués sauf pour le moteur)',
      );
    }
    if (!await filter.isEnabled()) {
      final token = await filter.enable();
      if (token != null) {
        await pfToken.parent.create(recursive: true);
        await pfToken.writeAsString(token, flush: true);
      }
      applied.add('pf : activé');
    }
  }

  Future<void> _restoreFilter(MacBackup saved) async {
    await filter.flushAnchor();
    log?.call('Restauration : ancre ${filter.anchor} vidée');
    if (pfToken.existsSync()) {
      final token = pfToken.readAsStringSync().trim();
      if (token.isNotEmpty) {
        try {
          await filter.release(token);
          log?.call('Restauration : référence pf rendue');
        } on MacToolException catch (e) {
          // pf was disabled or restarted since: the token is stale.
          log?.call('Restauration : référence pf déjà rendue ($e)');
        }
      }
      await pfToken.delete();
    }
    // `pfctl -d` (a bypass) also drops the other references, e.g. the
    // owner's own pf rules: pf goes back on if it was on before install.
    if (saved.pfEnabled == true && !await filter.isEnabled()) {
      await filter.enable();
      log?.call('Restauration : pf réactivé (il l’était avant l’installation)');
    }
  }

  // --- Firefox ---------------------------------------------------------

  Future<void> _enforceFirefox(List<String> applied) async {
    for (final MapEntry(key: domain, value: browser)
        in kFirefoxDomains.entries) {
      if (await firefox.isAppliedTo(domain)) continue;
      await firefox.applyTo(domain);
      applied.add('$browser : DNS via HTTPS désactivé par stratégie');
    }
  }

  Future<void> _restoreFirefox(MacBackup saved) async {
    // Keys that existed before the installation are left as they are.
    if (!saved.firefoxEnterprise) {
      await firefox.delete(FirefoxPolicy.enterpriseKey);
    }
    if (!saved.firefoxDoh) await firefox.delete(FirefoxPolicy.dohKey);
    for (final domain in kFirefoxDomains.keys) {
      if (domain == kFirefoxDomain) continue;
      // Not in an older backup: both keys are ours.
      final before = saved.firefoxOtherKeys[domain] ?? const <String>{};
      for (final key in FirefoxPolicy.keys) {
        if (!before.contains(key)) await firefox.delete(key, domain: domain);
      }
    }
    log?.call('Restauration : stratégie Firefox retirée');
  }

  // --- pf main ruleset (decision 015, F13) ---------------------------------

  /// Reports a `pass … quick` rule that lets DNS out before the anchor, or
  /// a main ruleset that never calls it. Never removed: `/etc/pf.conf`
  /// also holds the owner's own settings (root and a prepared edit, A2).
  Future<void> _checkPfOrder() async {
    final found = findPfBypass(await filter.mainRules(), filter.anchor);
    String notCalled() =>
        'les règles principales n’appellent pas l’ancre ${filter.anchor} '
        '(ligne anchor "com.apple/*" absente de /etc/pf.conf ?) : '
        'le DNS sortant n’est pas bloqué';
    String passBefore(String rule) =>
        'la règle « $rule » laisse sortir le DNS (53 ou 853) avant l’ancre '
        '${filter.anchor}';
    final problems = [
      if (!found.anchorCalled) notCalled(),
      for (final rule in found.passRules) passBefore(rule),
    ];
    final summary = problems.isEmpty ? null : problems.join(' ; ');
    if (summary != _pfBypassSeen) {
      log?.call(
        summary == null
            ? 'pf : plus de règle qui contourne l’ancre.'
            : 'AVERTISSEMENT : pf : $summary. À retirer de /etc/pf.conf '
                  '(VerrouDNS ne la retire pas).',
      );
    }
    _pfBypassSeen = summary;
    if (summary != null) throw MacToolException(summary);
  }

  // --- Overrides of a locked domain (decision 015, F10, F12) ---------------

  /// Moves to [resolverAside] every `/etc/resolver` file whose domain (its
  /// name, or its `domain` line, which overrides the name) targets a locked
  /// domain. Every other file stays. Renaming it in the same folder would
  /// not do: its `domain` line would still apply.
  Future<void> _enforceResolverFiles(
    Set<String> domains,
    List<String> applied,
  ) async {
    if (!resolverDirectory.existsSync()) return;
    for (final entry in resolverDirectory.listSync(followLinks: false)) {
      if (entry is Directory) continue;
      final name = entry.uri.pathSegments.last;
      final zones = [name, ?_domainLine(entry)];
      final hit = zones.where((z) => targetsProtected(z, domains)).toList();
      if (hit.isEmpty) continue;
      await resolverAside.create(recursive: true);
      var target = '${resolverAside.path}/$name';
      for (
        var n = 2;
        FileSystemEntity.typeSync(target, followLinks: false) !=
            FileSystemEntityType.notFound;
        n++
      ) {
        target = '${resolverAside.path}/$name-$n';
      }
      await entry.rename(target);
      applied.add(
        '/etc/resolver : « $name » (${hit.toSet().join(', ')}) mis de côté '
        'dans « $target » (domaine verrouillé)',
      );
    }
  }

  /// The `domain` line of a resolver file, `null` when it has none or it
  /// cannot be read. A link is followed, as the system does.
  static String? _domainLine(FileSystemEntity entry) {
    try {
      for (final line in File(entry.path).readAsLinesSync()) {
        final match = RegExp(r'^\s*domain\s+(\S+)').firstMatch(line);
        if (match != null) return match[1];
      }
    } on Object {
      return null;
    }
    return null;
  }

  // --- Bypass detection --------------------------------------------------

  Future<void> _checkResolver() async {
    final servers = await store.defaultResolver();
    final bypass = servers.isNotEmpty && !servers.every(kLoopbackDns.contains)
        ? servers.join(', ')
        : null;
    if (bypass != _bypassSeen) {
      log?.call(
        bypass == null
            ? 'Résolveur par défaut : de nouveau le DNS local.'
            : 'AVERTISSEMENT : le résolveur par défaut du système vise '
                  '$bypass, pas le DNS local (profil de DNS chiffré, '
                  'extension réseau ?).',
      );
    }
    _bypassSeen = bypass;
  }

  // --- Helpers -----------------------------------------------------------

  static Future<void> _guard(
    List<String> errors,
    String what,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } on Object catch (e) {
      errors.add('$what : $e');
    }
  }

  static String _shortKey(String key) =>
      key.replaceFirst('State:/Network/Service/', '').replaceFirst('/DNS', '');

  static bool _sameList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static Map<String, Object?>? _readJson(File file) {
    try {
      if (!file.existsSync()) return null;
      final json = jsonDecode(file.readAsStringSync());
      return json is Map<String, Object?> ? json : null;
    } on Object {
      return null;
    }
  }

  static Future<void> _writeJson(File file, Object json) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(
      const JsonEncoder.withIndent('  ').convert(json),
      flush: true,
    );
    await temp.rename(file.path);
  }
}

/// Settings saved by `install` (`dns-backup.json`, macOS).
final class MacBackup {
  const MacBackup({
    required this.services,
    required this.firefoxEnterprise,
    required this.firefoxDoh,
    this.firefoxOtherKeys = const {},
    this.pfEnabled,
  });

  const MacBackup.empty()
    : services = const {},
      firefoxEnterprise = false,
      firefoxDoh = false,
      firefoxOtherKeys = const {},
      pfEnabled = null;

  factory MacBackup.fromJson(Map<String, Object?> json) {
    final services = json['services'];
    final firefox = json['firefox'];
    final others = json['firefoxOtherDomains'];
    bool flag(String key) =>
        firefox is Map<String, Object?> && firefox[key] == true;
    return MacBackup(
      services: {
        if (services is Map<String, Object?>)
          for (final MapEntry(:key, :value) in services.entries)
            if (value is List<Object?>) key: [...value.whereType<String>()],
      },
      firefoxEnterprise: flag(FirefoxPolicy.enterpriseKey),
      firefoxDoh: flag(FirefoxPolicy.dohKey),
      firefoxOtherKeys: {
        if (others is Map<String, Object?>)
          for (final MapEntry(:key, :value) in others.entries)
            if (value is List<Object?>) key: {...value.whereType<String>()},
      },
      pfEnabled: switch (json['pf']) {
        {'enabled': final bool on} => on,
        _ => null,
      },
    );
  }

  /// DNS servers of each network service (empty: automatic).
  final Map<String, List<String>> services;

  /// Whether each Firefox key existed before the installation.
  final bool firefoxEnterprise;
  final bool firefoxDoh;

  /// Firefox keys that existed before the installation in the Developer
  /// Edition and Nightly domains, by domain. A domain missing from a backup
  /// written by an older version had none of them.
  final Map<String, Set<String>> firefoxOtherKeys;

  /// Whether `pf` was enabled before the installation (`null`: unknown,
  /// backup written by an older version).
  final bool? pfEnabled;

  Map<String, Object?> toJson() => {
    'schemaVersion': 1,
    'services': services,
    'firefox': {
      FirefoxPolicy.enterpriseKey: firefoxEnterprise,
      FirefoxPolicy.dohKey: firefoxDoh,
    },
    'firefoxOtherDomains': {
      for (final MapEntry(:key, :value) in firefoxOtherKeys.entries)
        key: value.toList(),
    },
    if (pfEnabled != null) 'pf': {'enabled': pfEnabled},
  };
}
