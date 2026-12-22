import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/system/protected_domains.dart';
import 'package:verroudns_daemon/src/system/public_resolvers.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';
import 'package:verroudns_daemon/src/system/windows/windows_api.dart';
import 'package:verroudns_daemon/src/system/windows/windows_system_adapter.dart';

import 'support/windows_fakes.dart';

/// `WindowsSystemAdapter` on fakes: nothing touches the real system.
void main() {
  const ethernet = '{11111111-1111-1111-1111-111111111111}';
  const wifi = '{22222222-2222-2222-2222-222222222222}';
  const loopback = '{33333333-3333-3333-3333-333333333333}';
  const teredo = '{44444444-4444-4444-4444-444444444444}';
  const vpn = '{55555555-5555-5555-5555-555555555555}';

  late Directory dir;
  late FakeRegistry registry;
  late FakeNetwork network;
  late FakeCommands commands;
  late WindowsSystemAdapter adapter;

  NetworkAdapter nic(String guid, String name, {int ifType = 6}) =>
      NetworkAdapter(
        guid: guid,
        friendlyName: name,
        description: name,
        ifType: ifType,
        isUp: true,
        dnsServers: const [],
      );

  String v4(String guid) => WindowsSystemAdapter.tcpipPath(guid);
  String v6(String guid) => WindowsSystemAdapter.tcpip6Path(guid);

  /// An IPv4 block the way Windows stores it: `45.90.28.0/255.255.255.0`
  /// (read on the owner's PC, 2026-12-13). IPv6 blocks keep `/32`.
  String asStored(String address) {
    if (address.contains(':') || !address.contains('/')) return address;
    final [base, prefix] = address.split('/');
    final bits = int.parse(prefix);
    final mask = bits == 0 ? 0 : (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF;
    final octets = [for (var i = 3; i >= 0; i--) (mask >> (8 * i)) & 0xFF];
    return '$base/${octets.join('.')}';
  }

  /// The resolver rule [name] as Windows stores it once created.
  String resolverRule(String name, int protocol) => [
    'v2.33|Action=Block|Active=TRUE|Dir=Out|Protocol=$protocol|',
    for (final address in kPublicResolverAddresses)
      'RA${address.contains(':') ? 6 : 4}=${asStored(address)}|',
    'LUAuth=O:LSD:(A;;CC;;;S-1-5-4)(A;;CC;;;S-1-5-20)(A;;CC;;;S-1-5-19)|',
    'Name=$name|',
  ].join();

  /// Firewall rules as Windows stores them once created.
  void storeRules() {
    for (final (name, protocol) in [
      ('VerrouDNS-dev-DNS-TCP', 6),
      ('VerrouDNS-dev-DNS-UDP', 17),
    ]) {
      registry.set(
        WindowsSystemAdapter.firewallRulesPath,
        name,
        'v2.33|Action=Block|Active=TRUE|Dir=Out|Protocol=$protocol|'
        'RPort=53|RPort=853|RA4=0.0.0.0-126.255.255.255|'
        'RA4=128.0.0.0-255.255.255.255|'
        'RA6=::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff|Name=$name|',
      );
    }
    for (final (name, protocol) in [
      ('VerrouDNS-dev-Resolvers-TCP', 6),
      ('VerrouDNS-dev-Resolvers-UDP', 17),
    ]) {
      registry.set(
        WindowsSystemAdapter.firewallRulesPath,
        name,
        resolverRule(name, protocol),
      );
    }
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('verroudns_winadapter_');
    registry = FakeRegistry();
    network = FakeNetwork(registry);
    commands = FakeCommands();
    adapter = WindowsSystemAdapter(
      network: network,
      registry: registry,
      commands: commands,
      dnsBackup: File('${dir.path}${Platform.pathSeparator}dns-backup.json'),
      hosts: HostsFile(
        file: File('${dir.path}${Platform.pathSeparator}hosts'),
        backup: File('${dir.path}${Platform.pathSeparator}hosts.original'),
      ),
      rulePrefixName: 'VerrouDNS-dev',
    );
    network.list.addAll([
      nic(ethernet, 'Ethernet'),
      nic(wifi, 'Wi-Fi', ifType: 71),
      nic(loopback, 'Loopback', ifType: NetworkAdapter.ifTypeSoftwareLoopback),
      nic(teredo, 'Teredo', ifType: NetworkAdapter.ifTypeTunnel),
      nic(vpn, 'SurfsharkWireGuard', ifType: 53),
    ]);
    registry
      ..set(v4(ethernet), 'NameServer', '')
      ..set(v6(ethernet), 'NameServer', '')
      ..set(v4(wifi), 'NameServer', '45.90.28.0,45.90.30.0')
      ..set(v4(vpn), 'NameServer', '162.252.172.57 149.154.159.92')
      ..set(v4(loopback), 'NameServer', '')
      ..set(v4(teredo), 'NameServer', '')
      ..createKey(WindowsSystemAdapter.firewallRulesPath);
  });

  tearDown(() => dir.delete(recursive: true));

  group('enforce', () {
    test('points every managed adapter to the local DNS, IPv4 and IPv6, '
        'but not the loopback nor the tunnels', () async {
      storeRules();

      await adapter.enforce();

      expect(network.calls, [
        'v4 $ethernet=127.0.0.1',
        'v6 $ethernet=::1',
        'v4 $wifi=127.0.0.1',
        'v4 $vpn=127.0.0.1',
      ]);
    });

    test('skips an adapter without a TCP/IP key', () async {
      storeRules();
      network.list.add(nic('{66666666-6666-6666-6666-666666666666}', 'Ghost'));

      await adapter.enforce();

      expect(network.calls.where((c) => c.contains('6666')), isEmpty);
    });

    test('is idempotent: a second run applies nothing', () async {
      final first = await adapter.enforce();
      storeRules();

      final second = await adapter.enforce();

      expect(first, isNotEmpty);
      expect(second, isEmpty);
      expect(commands.calls, hasLength(4), reason: 'four rules, created once');
    });

    test('creates the resolver rules on every port, for every account but '
        'SYSTEM (decision 015, F9)', () async {
      await adapter.enforce();

      final scripts = [for (final call in commands.calls) call.last];
      final tcp = scripts.singleWhere(
        (s) => s.contains("-Name 'VerrouDNS-dev-Resolvers-TCP'"),
      );
      expect(tcp, contains('-Action Block -Protocol TCP'));
      expect(tcp, isNot(contains('-RemotePort')));
      expect(tcp, contains("'1.1.1.1','1.0.0.1'"));
      expect(tcp, contains("'2a07:a8c1::/32'"));
      expect(
        tcp,
        contains(
          [
            "-LocalUser 'O:LSD:(A;;CC;;;S-1-5-4)",
            "(A;;CC;;;S-1-5-20)(A;;CC;;;S-1-5-19)'",
          ].join(),
        ),
      );
      expect(tcp, isNot(contains('S-1-5-18')));
      expect(
        scripts.where((s) => s.contains('Resolvers-UDP')).single,
        contains('-Protocol UDP'),
      );
    });

    test('creates both DNS firewall rules with PowerShell', () async {
      await adapter.enforce();

      expect(commands.calls, hasLength(4));
      final script = commands.calls.first.last;
      expect(commands.calls.first.first, 'powershell.exe');
      expect(
        script,
        contains("New-NetFirewallRule -Name 'VerrouDNS-dev-DNS-TCP'"),
      );
      expect(
        script,
        contains('-Direction Outbound -Action Block -Protocol TCP'),
      );
      expect(script, contains('-RemotePort 53,853'));
      expect(script, contains("'0.0.0.0-126.255.255.255'"));
      expect(script, isNot(contains('127.0.0.1')));
      expect(commands.calls.last.last, contains('-Protocol UDP'));
    });

    test('recreates a disabled or loosened rule', () async {
      storeRules();
      registry.set(
        WindowsSystemAdapter.firewallRulesPath,
        'VerrouDNS-dev-DNS-UDP',
        'v2.33|Action=Block|Active=FALSE|Dir=Out|Protocol=17|RPort=53|'
            'RPort=853|Name=VerrouDNS-dev-DNS-UDP|',
      );

      final applied = await adapter.enforce();

      expect(commands.calls, hasLength(1));
      expect(applied, contains(contains('VerrouDNS-dev-DNS-UDP recréée')));
    });

    test('recreates a rule narrowed to a profile, program or port', () async {
      for (final narrowing in [
        'Profile=Domain|',
        r'App=C:\nothing.exe|',
        'Svc=Dnscache|',
        'LPort=1|',
        'LA4=10.9.9.9|',
        'IFType=RemoteAccess|',
        'Platform=2:6:1|',
      ]) {
        storeRules();
        registry.set(
          WindowsSystemAdapter.firewallRulesPath,
          'VerrouDNS-dev-DNS-UDP',
          'v2.33|Action=Block|Active=TRUE|Dir=Out|Protocol=17|RPort=53|'
              'RPort=853|${narrowing}Name=VerrouDNS-dev-DNS-UDP|',
        );
        commands.calls.clear();

        final applied = await adapter.enforce();

        expect(commands.calls, hasLength(1), reason: narrowing);
        expect(
          applied,
          contains(contains('VerrouDNS-dev-DNS-UDP recréée')),
          reason: narrowing,
        );
      }
    });

    test('recreates a rule whose remote addresses were narrowed '
        '(decision 015, F6)', () async {
      for (final addresses in [
        'RA4=10.255.255.1|',
        'RA4=0.0.0.0-126.255.255.255|RA4=128.0.0.0-255.255.255.255|',
        'RA6=::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff|',
        'RA4=LocalSubnet|RA6=LocalSubnet|',
        [
          'RA4=0.0.0.0-126.255.255.255|RA4=128.0.0.0-200.0.0.0|',
          'RA6=::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff|',
        ].join(),
      ]) {
        storeRules();
        registry.set(
          WindowsSystemAdapter.firewallRulesPath,
          'VerrouDNS-dev-DNS-UDP',
          'v2.33|Action=Block|Active=TRUE|Dir=Out|Protocol=17|RPort=53|'
              'RPort=853|${addresses}Name=VerrouDNS-dev-DNS-UDP|',
        );
        commands.calls.clear();

        final applied = await adapter.enforce();

        expect(
          applied,
          contains(contains('VerrouDNS-dev-DNS-UDP recréée')),
          reason: addresses,
        );
      }
    });

    test('accepts remote addresses that still cover everything but the '
        'loopback, however Windows writes them', () {
      const rule = FirewallRule('x', 'UDP');
      String data(String addresses) =>
          'v2.33|Action=Block|Active=TRUE|Dir=Out|Protocol=17|RPort=53|'
          'RPort=853|${addresses}Name=x|';

      for (final addresses in [
        '', // no RA field: every address
        [
          'RA4=0.0.0.0-126.255.255.255|RA4=128.0.0.0-255.255.255.255|',
          'RA6=::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff|',
        ].join(),
        [
          'RA4=0.0.0.0/1|RA4=128.0.0.0/1|RA4=64.0.0.0-127.0.0.0|',
          'RA6=::/0|',
        ].join(),
        [
          'RA4=128.0.0.0-255.255.255.255|RA4=LocalSubnet|',
          'RA4=0.0.0.0-126.255.255.255|',
          'RA6=::1-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff|',
        ].join(),
      ]) {
        expect(rule.matches(data(addresses)), isTrue, reason: addresses);
      }
    });

    test('finds a rule by its Name field too', () {
      registry.set(
        WindowsSystemAdapter.firewallRulesPath,
        '{abc}',
        'v2.33|Action=Block|Name=VerrouDNS-dev-DNS-TCP|',
      );

      expect(adapter.firewallRules().keys, ['VerrouDNS-dev-DNS-TCP']);
    });

    test('warns while the Windows firewall is off', () async {
      storeRules();
      const profile =
          '${WindowsSystemAdapter.firewallPolicyPath}\\PublicProfile';
      registry.set(profile, 'EnableFirewall', 0);
      await adapter.enforce();
      expect(adapter.warning, contains('désactivé'));

      registry.set(profile, 'EnableFirewall', 1);
      await adapter.enforce();
      expect(adapter.warning, isNull);
    });

    test('sets the browser policies', () async {
      storeRules();

      await adapter.enforce();

      const chrome = r'SOFTWARE\Policies\Google\Chrome';
      const firefox = r'SOFTWARE\Policies\Mozilla\Firefox\DNSOverHTTPS';
      expect(registry.read(chrome, 'DnsOverHttpsMode'), 'off');
      expect(
        registry.read(r'SOFTWARE\Policies\Microsoft\Edge', 'DnsOverHttpsMode'),
        'off',
      );
      expect(
        registry.read(
          r'SOFTWARE\Policies\BraveSoftware\Brave',
          'DnsOverHttpsMode',
        ),
        'off',
      );
      expect(registry.read(firefox, 'Enabled'), 0);
      expect(registry.read(firefox, 'Locked'), 1);
    });

    test('reports every failure but still applies the rest', () async {
      storeRules();
      network.failingGuids.add(wifi);
      commands.result = const CommandResult(1, '', 'denied');
      registry.createKey(WindowsSystemAdapter.firewallRulesPath);
      registry.keys.remove(
        WindowsSystemAdapter.firewallRulesPath.toLowerCase(),
      );

      final error = await adapter.enforce().then<Object?>(
        (_) => null,
        onError: (Object e) => e,
      );

      expect(error, isA<SystemAdapterException>());
      final e = error! as SystemAdapterException;
      expect(e.errors.first, contains('Wi-Fi'));
      expect(e.errors.where((m) => m.contains('règle')), hasLength(4));
      expect(e.applied, contains(contains('Ethernet')));
      expect(
        registry.read(r'SOFTWARE\Policies\Google\Chrome', 'DnsOverHttpsMode'),
        'off',
      );
    });

    test('compares server lists whatever the separators', () async {
      storeRules();
      registry
        ..set(v4(ethernet), 'NameServer', '127.0.0.1')
        ..set(v6(ethernet), 'NameServer', '::1')
        ..set(v4(wifi), 'NameServer', ' 127.0.0.1 ')
        ..set(v4(vpn), 'NameServer', '127.0.0.1');

      await adapter.enforce();

      expect(network.calls, isEmpty);
    });
  });

  group('backup and restore', () {
    test(
      'the backup keeps the settings from before the installation',
      () async {
        await adapter.backupDns();
        await adapter.enforce();

        final saved = adapter.readDnsBackup();

        expect(saved[wifi]!.ipv4, '45.90.28.0,45.90.30.0');
        expect(saved[ethernet]!.ipv4, '');
        expect(saved[ethernet]!.ipv6, '');
        expect(saved[wifi]!.ipv6, isNull, reason: 'no IPv6 key');
        expect(saved.containsKey(loopback), isFalse);
      },
    );

    test('an existing backup is never overwritten', () async {
      await adapter.backupDns();
      await adapter.enforce();

      await adapter.backupDns();

      expect(adapter.readDnsBackup()[wifi]!.ipv4, '45.90.28.0,45.90.30.0');
    });

    test('restore puts back the saved DNS, automatic for a new adapter, '
        'and removes rules and policies', () async {
      await adapter.backupDns();
      const fresh = '{77777777-7777-7777-7777-777777777777}';
      network.list.add(nic(fresh, 'Nouvelle carte'));
      registry.set(v4(fresh), 'NameServer', '');
      await adapter.enforce();
      network.calls.clear();
      commands.calls.clear();

      await adapter.restore();

      expect(network.calls, [
        'v4 $ethernet=',
        'v6 $ethernet=',
        'v4 $wifi=45.90.28.0,45.90.30.0',
        'v4 $vpn=162.252.172.57,149.154.159.92',
        'v4 $fresh=',
      ]);
      expect(
        commands.calls.single.last,
        WindowsSystemAdapter.removeRulesScript(adapter.rules),
      );
      expect(
        registry.read(r'SOFTWARE\Policies\Google\Chrome', 'DnsOverHttpsMode'),
        isNull,
      );
      expect(
        registry.keyExists(r'SOFTWARE\Policies\Mozilla\Firefox\DNSOverHTTPS'),
        isFalse,
      );
      expect(registry.keyExists(r'SOFTWARE\Policies\Mozilla'), isFalse);
    });

    test('restore also covers the adapters that are unplugged', () async {
      await adapter.backupDns();
      await adapter.enforce();
      network.list.removeWhere((a) => a.guid == ethernet || a.guid == wifi);

      await adapter.restore();

      expect(registry.read(v4(ethernet), 'NameServer'), '');
      expect(registry.read(v6(ethernet), 'NameServer'), '');
      expect(registry.read(v4(wifi), 'NameServer'), '45.90.28.0,45.90.30.0');
    });

    test('loopback left by an interrupted removal is not put back', () async {
      registry
        ..set(v4(ethernet), 'NameServer', '127.0.0.1')
        ..set(v6(ethernet), 'NameServer', '::1');
      await adapter.backupDns();
      await adapter.enforce();
      await adapter.restore();
      expect(registry.read(v4(ethernet), 'NameServer'), '');
      expect(registry.read(v6(ethernet), 'NameServer'), '');
    });

    test('browser policies set before the installation come back', () async {
      const chrome = r'SOFTWARE\Policies\Google\Chrome';
      const firefox = r'SOFTWARE\Policies\Mozilla\Firefox\DNSOverHTTPS';
      registry
        ..set(chrome, 'DnsOverHttpsMode', 'secure')
        ..set(firefox, 'Enabled', 1);
      await adapter.backupDns();
      await adapter.enforce();
      await adapter.restore();
      expect(registry.read(chrome, 'DnsOverHttpsMode'), 'secure');
      expect(registry.read(firefox, 'Enabled'), 1);
      expect(registry.read(firefox, 'Locked'), isNull);
    });

    test('restore keeps the other policies of a browser', () async {
      registry.set(r'SOFTWARE\Policies\Google\Chrome', 'HomepageLocation', 'x');
      storeRules();
      await adapter.enforce();

      await adapter.restore();

      expect(
        registry.read(r'SOFTWARE\Policies\Google\Chrome', 'HomepageLocation'),
        'x',
      );
    });

    test('without a backup, every adapter goes back to automatic', () async {
      await adapter.enforce();
      network.calls.clear();

      await adapter.restore();

      expect(network.calls, contains('v4 $wifi='));
    });
  });

  group('resolver rule as stored (decision 015, F9)', () {
    const rule = FirewallRule.resolvers('r', 'TCP');
    final healthy = resolverRule('r', 6);

    test('accepts the rule as Windows stores it, SID aliases too', () {
      expect(rule.matches(healthy), isTrue);
      expect(
        rule.matches(
          healthy.replaceFirst(
            'O:LSD:(A;;CC;;;S-1-5-4)(A;;CC;;;S-1-5-20)(A;;CC;;;S-1-5-19)',
            'O:LSD:(A;;CC;;;LS)(A;;CC;;;IU)(A;;CC;;;NS)',
          ),
        ),
        isTrue,
      );
    });

    test('refuses a rule that exempts someone or lost an address', () {
      for (final loosened in [
        healthy.replaceFirst(RegExp(r'LUAuth=[^|]*\|'), ''),
        healthy.replaceFirst('(A;;CC;;;S-1-5-20)', ''),
        healthy.replaceFirst(
          '(A;;CC;;;S-1-5-4)',
          '(A;;CC;;;S-1-5-21-1-2-3-1001)',
        ),
        healthy.replaceFirst('O:LSD:', 'O:LSD:(D;;CC;;;S-1-5-4)'),
        healthy.replaceFirst('RA4=1.1.1.1|', ''),
        healthy.replaceFirst('RA6=2a07:a8c0::/32|', 'RA6=2a07:a8c0::/48|'),
        healthy.replaceFirst('Dir=Out|', 'Dir=Out|RPort=443|'),
        healthy.replaceFirst('Dir=Out|', 'Dir=Out|LUOwn=S-1-5-4|'),
      ]) {
        expect(rule.matches(loosened), isFalse, reason: loosened);
      }
    });

    test('a DNS rule restricted to some accounts is recreated', () {
      const dns = FirewallRule('d', 'UDP');
      const data =
          'v2.33|Action=Block|Active=TRUE|Dir=Out|Protocol=17|RPort=53|'
          'RPort=853|LUAuth=O:LSD:(A;;CC;;;S-1-5-20)|Name=d|';
      expect(dns.matches(data), isFalse);
      expect(
        dns.matches(data.replaceFirst(RegExp(r'LUAuth=[^|]*\|'), '')),
        isTrue,
      );
    });
  });

  group('overrides of a locked domain (decision 015, F10, F12)', () {
    const policy = WindowsSystemAdapter.nrptPolicyPath;
    const local = WindowsSystemAdapter.nrptLocalPath;
    late File hosts;

    setUp(() async {
      storeRules();
      await adapter.enforce(); // DNS and policies in place
      hosts = File('${dir.path}${Platform.pathSeparator}hosts');
      adapter.protectedDomains = {'example.com'};
    });

    test('removes the hosts entries of a locked domain and its subdomains, '
        'keeps every other byte and saves the original once', () async {
      const original =
          '# Copyright (c) 1993-2009 Microsoft Corp.\r\n'
          '127.0.0.1 localhost\r\n'
          '93.184.216.34 example.com\r\n'
          '10.0.0.1\twww.example.com\tintranet.corp # mixed\r\n'
          '10.0.0.2 notexample.com\r\n'
          '# 1.2.3.4 example.com\r\n'
          'été 1.2.3.4 other.org';
      hosts.writeAsBytesSync(latin1.encode(original));

      final applied = await adapter.enforce();

      expect(
        latin1.decode(hosts.readAsBytesSync()),
        '# Copyright (c) 1993-2009 Microsoft Corp.\r\n'
        '127.0.0.1 localhost\r\n'
        '10.0.0.1\tintranet.corp # mixed\r\n'
        '10.0.0.2 notexample.com\r\n'
        '# 1.2.3.4 example.com\r\n'
        'été 1.2.3.4 other.org',
      );
      expect(applied.where((a) => a.startsWith('hosts :')), [
        startsWith('hosts : 2 entrée(s)'),
      ]);
      final backup = File('${dir.path}${Platform.pathSeparator}hosts.original');
      expect(backup.readAsBytesSync(), latin1.encode(original));

      hosts.writeAsStringSync('1.2.3.4 example.com\n');
      expect(await adapter.enforce(), hasLength(1));
      expect(hosts.readAsStringSync(), isEmpty);
      expect(
        backup.readAsBytesSync(),
        latin1.encode(original),
        reason: 'the first original is never overwritten',
      );
    });

    test('a hosts file without a locked entry is not written', () async {
      hosts.writeAsStringSync('127.0.0.1 localhost\n');
      final before = hosts.lastModifiedSync();

      expect(await adapter.enforce(), isEmpty);
      expect(hosts.lastModifiedSync(), before);
      expect(
        File('${dir.path}${Platform.pathSeparator}hosts.original').existsSync(),
        isFalse,
      );
    });

    test(
      'clears read-only, hidden and system attributes on Windows hosts before '
      'rewriting it',
      testOn: 'windows',
      () async {
        hosts.writeAsStringSync(
          '127.0.0.1 localhost\r\n93.184.216.34 example.com\r\n',
        );
        addTearDown(() {
          if (hosts.existsSync()) {
            Process.runSync('attrib.exe', ['-R', '-H', '-S', hosts.path]);
          }
        });
        final locked = Process.runSync('attrib.exe', [
          '+R',
          '+H',
          '+S',
          hosts.path,
        ]);
        expect(locked.exitCode, 0);

        final applied = await adapter.enforce();

        expect(applied, [startsWith('hosts :')]);
        expect(hosts.readAsStringSync(), '127.0.0.1 localhost\r\n');
      },
    );

    test(
      'rethrows the write error when a read-only hosts file cannot be '
      'unlocked',
      testOn: 'windows',
      () async {
        hosts.writeAsStringSync('93.184.216.34 example.com\r\n');
        addTearDown(() {
          if (hosts.existsSync()) {
            Process.runSync('attrib.exe', ['-R', hosts.path]);
          }
        });
        expect(Process.runSync('attrib.exe', ['+R', hosts.path]).exitCode, 0);
        var called = false;
        final stubborn = HostsFile(
          file: hosts,
          backup: File('${dir.path}${Platform.pathSeparator}hosts.original'),
          makeWritable: (_) async {
            called = true;
            return false;
          },
        );

        await expectLater(
          stubborn.enforce({'example.com'}),
          throwsA(isA<FileSystemException>()),
        );
        expect(called, isTrue);
      },
    );

    test('deletes the NRPT rules aimed at a locked domain, local or by '
        'policy, and keeps the others', () async {
      registry
        ..set('$policy\\{AAA}', 'Name', ['.example.com'])
        ..set('$policy\\{AAA}', 'GenericDNSServers', '127.0.0.2')
        ..set('$local\\{BBB}', 'Name', 'www.example.com')
        ..set('$local\\{CCC}', 'Name', ['.com'])
        ..set('$local\\{TS}', 'Name', ['.tailnet.ts.net', '.corp.local'])
        ..set('$local\\{ROOT}', 'Name', ['.'])
        ..set('$local\\{DOCKER}', 'Name', 'docker.internal');

      final applied = await adapter.enforce();

      expect(registry.keyExists('$policy\\{AAA}'), isFalse);
      expect(registry.keyExists('$local\\{BBB}'), isFalse);
      expect(registry.keyExists('$local\\{CCC}'), isFalse);
      expect(registry.keyExists('$local\\{TS}'), isTrue);
      expect(registry.keyExists('$local\\{ROOT}'), isTrue);
      expect(registry.keyExists('$local\\{DOCKER}'), isTrue);
      expect(applied.where((a) => a.startsWith('NRPT :')), hasLength(3));
      expect(await adapter.enforce(), isEmpty);
    });

    test('nothing is read nor touched without a locked domain', () async {
      adapter.protectedDomains = const {};
      hosts.writeAsStringSync('1.2.3.4 example.com\n');
      registry.set('$local\\{AAA}', 'Name', ['.example.com']);

      expect(await adapter.enforce(), isEmpty);
      expect(hosts.readAsStringSync(), '1.2.3.4 example.com\n');
      expect(registry.keyExists('$local\\{AAA}'), isTrue);
    });

    test(
      'a rule that cannot be deleted is reported, the rest applied',
      () async {
        hosts.writeAsStringSync('1.2.3.4 example.com\n');
        registry
          ..set('$local\\{AAA}', 'Name', ['.example.com'])
          ..set('$local\\{AAA}\\Sub', 'x', 1);

        final error = await adapter.enforce().then<Object?>(
          (_) => null,
          onError: (Object e) => e,
        );

        expect(error, isA<SystemAdapterException>());
        final failure = error! as SystemAdapterException;
        expect(failure.errors.single, startsWith('règle NRPT'));
        expect(failure.applied, [startsWith('hosts :')]);
      },
    );
  });

  group('firewall rule removal script', () {
    final script = WindowsSystemAdapter.removeRulesScript(const [
      FirewallRule('VerrouDNS-dev-DNS-TCP', 'TCP'),
      FirewallRule('VerrouDNS-dev-DNS-UDP', 'UDP'),
    ]);

    test('removes only the rules that exist, so a missing one is no error', () {
      expect(
        script,
        startsWith(
          r'$found = Get-NetFirewallRule -Name '
          "'VerrouDNS-dev-DNS-TCP','VerrouDNS-dev-DNS-UDP' "
          '-ErrorAction SilentlyContinue',
        ),
      );
      expect(script, endsWith('exit 0'));
    });

    test('still fails when an existing rule cannot be removed', () {
      expect(
        script,
        contains(
          r'if ($found) { $found | Remove-NetFirewallRule -ErrorAction Stop }',
        ),
      );
    });
  });
}
