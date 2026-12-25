import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/system/macos/macos_system_adapter.dart';
import 'package:verroudns_daemon/src/system/macos/macos_tools.dart';
import 'package:verroudns_daemon/src/system/protected_domains.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';

import 'support/mac_fakes.dart';

/// `MacSystemAdapter` and the tool parsers, on a pretend Mac: nothing
/// touches the real system.
void main() {
  String resolverRule(String protocol, String target) =>
      'block drop out quick on ! lo0 proto $protocol from any to $target';

  group('parsers (outputs from a real Mac, decision 010)', () {
    test('network services drop the header and the disabled star', () {
      expect(
        parseNetworkServices(
          'An asterisk (*) denotes that a network service is disabled.\n'
          'USB 10/100/1000 LAN\n'
          '*Thunderbolt Bridge\n'
          'Wi-Fi\n'
          'Surfshark. WireGuard®',
        ),
        [
          'USB 10/100/1000 LAN',
          'Thunderbolt Bridge',
          'Wi-Fi',
          'Surfshark. WireGuard®',
        ],
      );
    });

    test('DNS servers: automatic is empty, an error throws', () {
      expect(
        parseDnsServers("There aren't any DNS Servers set on Wi-Fi."),
        isEmpty,
      );
      expect(parseDnsServers('127.0.0.1\n::1'), ['127.0.0.1', '::1']);
      expect(
        () => parseDnsServers('** Error: The parameters were not valid.'),
        throwsA(isA<MacToolException>()),
      );
    });

    test('scutil list and show of the Surfshark key', () {
      expect(
        parseScutilList(
          [
            '  subKey [0] = State:/Network/Service/0A0A0A0A/DNS',
            '  subKey [1] = State:/Network/Service/0B0B0B0B/DNS',
          ].join('\n'),
        ),
        hasLength(2),
      );
      const show = '''
<dictionary> {
  ConfirmedServiceID : 0A0A0A0A-0000-4000-8000-00000000000A
  InterfaceName : utun9
  SearchDomains : <array> {
  }
  ServerAddresses : <array> {
    0 : 162.252.172.57
    1 : 149.154.159.92
  }
  SupplementalMatchDomains : <array> {
    0 :
  }
}''';
      expect(parseServerAddresses(show), ['162.252.172.57', '149.154.159.92']);
      expect(parseServerAddresses('  No such key'), isNull);
      expect(
        parseServerAddresses('<dictionary> {\n  DomainName : lan\n}'),
        isEmpty,
      );
    });

    test('default resolver skips domain-limited resolvers and scoped ones', () {
      const dns = '''
DNS configuration

resolver #1
  nameserver[0] : 162.252.172.57
  nameserver[1] : 149.154.159.92
  if_index : 24 (utun9)
  flags    : Supplemental, Request A records

resolver #2
  domain   : local
  options  : mdns

DNS configuration (for scoped queries)

resolver #1
  nameserver[0] : 127.0.0.1
  if_index : 11 (en0)''';
      expect(parseDefaultResolver(dns), ['162.252.172.57', '149.154.159.92']);
      expect(
        parseDefaultResolver(
          'DNS configuration\n\nresolver #1\n  domain   : local\n'
          '  nameserver[0] : 224.0.0.251\n',
        ),
        isEmpty,
      );
    });

    test('pfctl rules, status and token', () {
      expect(
        parsePfRules(
          'No ALTQ support in kernel\nALTQ related functions disabled\n'
          '${kExpectedAnchorRules.join('\n')}',
        ),
        kExpectedAnchorRules,
      );
      expect(
        parsePfEnabled(
          'Status: Enabled for 5 days 22:39:03           Debug: Urgent',
        ),
        isTrue,
      );
      expect(parsePfEnabled('Status: Disabled'), isFalse);
      expect(
        parsePfToken('pf enabled\nToken : 9195096721304135571'),
        '9195096721304135571',
      );
    });

    test('Firefox policy as printed by defaults read', () {
      expect(parseDefaultsBool('1'), isTrue);
      expect(parseDohPolicy('{\n    Enabled = 0;\n    Locked = 1;\n}'), isTrue);
      expect(
        parseDohPolicy('{\n    Enabled = 1;\n    Locked = 1;\n}'),
        isFalse,
      );
    });
  });

  group('MacSystemAdapter', () {
    late Directory dir;
    late FakeMac mac;
    late List<String> logs;
    late MacSystemAdapter adapter;

    const surfshark = '0A0A0A0A-0000-4000-8000-00000000000A';
    const lan = '0B0B0B0B-0000-4000-8000-00000000000B';

    setUp(() {
      dir = Directory.systemTemp.createTempSync('verroudns_mac_');
      mac = FakeMac();
      logs = [];
      adapter = MacSystemAdapter(
        network: NetworkSetup(mac),
        store: DynamicStore(mac),
        filter: PacketFilter(mac, anchor: 'com.apple/verroudns-dev'),
        firefox: FirefoxPolicy(mac),
        dnsBackup: File('${dir.path}/dns-backup.json'),
        scutilBackup: File('${dir.path}/scutil-backup.json'),
        pfToken: File('${dir.path}/pf-token'),
        hosts: HostsFile(
          file: File('${dir.path}/hosts'),
          backup: File('${dir.path}/hosts.original'),
        ),
        resolverDirectory: Directory('${dir.path}/resolver'),
        log: logs.add,
      );
    });

    tearDown(() => dir.deleteSync(recursive: true));

    Map<String, Object?> readJson(String name) =>
        jsonDecode(File('${dir.path}/$name').readAsStringSync())
            as Map<String, Object?>;

    test('enforce applies everything on a fresh Mac', () async {
      mac
        ..services['Wi-Fi'] = ['192.168.1.1']
        ..store[FakeMac.key(surfshark)] = ['162.252.172.57', '149.154.159.92']
        ..anchorRules = null
        ..pfEnabled = false;

      final applied = await adapter.enforce();

      expect(mac.services.values, everyElement(kLoopbackDns));
      expect(mac.store[FakeMac.key(surfshark)], ['127.0.0.1']);
      expect(mac.anchorRules, kExpectedAnchorRules);
      expect(mac.pfEnabled, isTrue);
      expect(
        File('${dir.path}/pf-token').readAsStringSync(),
        mac.pfTokens.single,
      );
      expect(await FirefoxPolicy(mac).isApplied(), isTrue);
      expect(applied, hasLength(3 + 1 + 2 + 3));
      expect(readJson('scutil-backup.json'), {
        FakeMac.key(surfshark): ['162.252.172.57', '149.154.159.92'],
      });
    });

    test('the anchor goes through stdin, never a file', () async {
      mac.anchorRules = null;
      await adapter.enforce();
      expect(
        mac.calls,
        contains(
          startsWith(
            'pfctl -a com.apple/verroudns-dev -f - <<< table <verroudns_resolvers>',
          ),
        ),
      );
    });

    test('blocks the public resolvers for every account but root, the '
        'engine (decision 015, F9)', () {
      expect(kAnchorRules, contains('const { 1.1.1.1, 1.0.0.1, '));
      expect(kAnchorRules, contains('2a07:a8c1::/32 }'));
      expect(
        kAnchorRules,
        contains(
          'proto { udp tcp } from any to <verroudns_resolvers> user != 0',
        ),
      );
    });

    test('reloads the anchor when the resolver table lost an entry or a '
        'rule was changed', () async {
      await adapter.enforce();
      mac.resolverTable.remove('8.8.8.8');
      expect(await adapter.enforce(), contains(contains('ancre')));
      expect(mac.resolverTable, contains('8.8.8.8'));

      mac.anchorRules = {
        ...kExpectedDnsRules,
        resolverRule('udp', '<verroudns_resolvers> user != 501'),
        resolverRule('tcp', '<verroudns_resolvers> user != 0'),
      };
      expect(await adapter.enforce(), contains(contains('ancre')));
    });

    test('accepts the resolver rules printed with a table count or root', () {
      expect(isExpectedAnchor(kExpectedAnchorRules), isTrue);
      expect(
        isExpectedAnchor({
          ...kExpectedDnsRules,
          resolverRule('udp', '<verroudns_resolvers:62> user != root'),
          resolverRule('tcp', '<verroudns_resolvers:62> user != root'),
        }),
        isTrue,
      );
      expect(isExpectedAnchor(kExpectedDnsRules), isFalse);
      expect(
        isExpectedAnchor({
          ...kExpectedAnchorRules,
          'pass out quick proto udp from any to any port = 53',
        }),
        isFalse,
      );
    });

    test('a second enforce reads only and writes nothing', () async {
      mac.store[FakeMac.key(surfshark)] = ['162.252.172.57'];
      await adapter.enforce();
      mac.calls.clear();

      expect(await adapter.enforce(), isEmpty);
      expect(mac.writes, isEmpty);
    });

    test('pf already enabled by someone else: no pfctl -E, no token', () async {
      await adapter.enforce();
      expect(mac.calls, isNot(contains('pfctl -E')));
      expect(File('${dir.path}/pf-token').existsSync(), isFalse);
    });

    test('the anchor erased by a reboot is loaded again', () async {
      await adapter.enforce();
      mac.anchorRules = null;
      expect(await adapter.enforce(), [contains('ancre')]);
      expect(mac.anchorRules, kExpectedAnchorRules);
    });

    test('a VPN reconnecting under a new key is rewritten again, the old key '
        'leaves the backup', () async {
      mac.store[FakeMac.key(surfshark)] = ['162.252.172.57'];
      await adapter.enforce();

      mac.store
        ..remove(FakeMac.key(surfshark))
        ..[FakeMac.key('0C0C0C0C')] = ['162.252.172.57', '149.154.159.92'];
      await adapter.enforce();

      expect(mac.store[FakeMac.key('0C0C0C0C')], ['127.0.0.1']);
      expect(readJson('scutil-backup.json').keys, [FakeMac.key('0C0C0C0C')]);
    });

    test('loopback-only and empty published keys are left alone', () async {
      mac.store
        ..[FakeMac.key('A')] = ['127.0.0.1', '::1']
        ..[FakeMac.key('B')] = [];
      await adapter.enforce();
      expect(mac.writes.where((w) => w.contains('set State')), isEmpty);
    });

    test('the DHCP-published DNS of a service is rewritten too', () async {
      mac.store[FakeMac.key(lan)] = ['192.168.1.1', 'fe80::200:5eff:fe00:5301'];
      await adapter.enforce();
      expect(mac.store[FakeMac.key(lan)], ['127.0.0.1']);
    });

    test(
      'one failing service or published key does not stop the next ones',
      () async {
        mac.store[FakeMac.key('AAA')] = ['10.0.0.1'];
        mac.store[FakeMac.key('BBB')] = ['10.0.0.2'];
        mac.failing
          ..add('networksetup -getdnsservers "Thunderbolt')
          ..add('scutil <<< show ${FakeMac.key('AAA')}');

        await expectLater(
          adapter.enforce(),
          throwsA(
            isA<SystemAdapterException>().having(
              (e) => e.errors.join('\n'),
              'errors',
              allOf(contains('« Thunderbolt Bridge »'), contains('AAA')),
            ),
          ),
        );
        expect(mac.services['Wi-Fi'], kLoopbackDns);
        expect(mac.store[FakeMac.key('BBB')], ['127.0.0.1']);
      },
    );

    test('one failing part does not stop the others', () async {
      mac
        ..failing.add('pfctl -a')
        ..store[FakeMac.key(surfshark)] = ['162.252.172.57'];

      final error = await adapter.enforce().then<Object?>(
        (_) => null,
        onError: (Object e) => e,
      );

      expect(error, isA<SystemAdapterException>());
      final failure = error! as SystemAdapterException;
      expect(failure.errors.single, startsWith('pf :'));
      expect(failure.applied, isNotEmpty);
      expect(mac.services['Wi-Fi'], kLoopbackDns);
      expect(mac.store[FakeMac.key(surfshark)], ['127.0.0.1']);
      expect(await FirefoxPolicy(mac).isApplied(), isTrue);
    });

    test(
      'a bypassing default resolver is logged once, and its end too',
      () async {
        mac.defaultResolver = ['1.1.1.1'];
        await adapter.enforce();
        await adapter.enforce();
        expect(logs.where((l) => l.startsWith('AVERTISSEMENT')), hasLength(1));
        expect(adapter.bypassWarning, '1.1.1.1');

        mac.defaultResolver = ['127.0.0.1'];
        await adapter.enforce();
        expect(adapter.bypassWarning, isNull);
        expect(logs.last, contains('de nouveau le DNS local'));
      },
    );

    test('the Firefox policy covers Developer Edition and Nightly too '
        '(decision 015, F9)', () async {
      await adapter.enforce();
      for (final domain in kFirefoxDomains.keys) {
        expect(await FirefoxPolicy(mac).isAppliedTo(domain), isTrue);
      }

      mac.defaults[kFirefoxNightlyDomain]!.remove(FirefoxPolicy.dohKey);
      expect(await adapter.enforce(), [
        'Firefox Nightly : DNS via HTTPS désactivé par stratégie',
      ]);
    });

    group('pf main ruleset (decision 015, F13)', () {
      const bypass =
          'pass out quick proto udp from any to any port = 53 keep state';

      Future<SystemAdapterException?> failure() => adapter.enforce().then(
        (_) => null,
        onError: (Object e) => e as SystemAdapterException,
      );

      test('a pass quick rule before the anchor is reported, not removed, '
          'and logged once', () async {
        mac.mainRules.insert(0, bypass);

        final error = await failure();
        await failure();

        expect(error!.errors.single, startsWith('pf (règles principales) :'));
        expect(error.errors.single, contains(bypass));
        expect(error.applied, isNotEmpty, reason: 'the rest is applied');
        expect(mac.mainRules.first, bypass);
        expect(mac.writes.where((w) => w.startsWith('pfctl -f')), isEmpty);
        expect(
          logs.where((l) => l.contains('AVERTISSEMENT : pf')),
          hasLength(1),
        );

        mac.mainRules.removeAt(0);
        expect(await failure(), isNull);
        expect(logs.last, contains('plus de règle qui contourne'));
      });

      test(
        'the same rule after the anchor, or on the loopback, is fine',
        () async {
          mac.mainRules
            ..insert(0, 'pass quick on lo0 all flags S/SA keep state')
            ..add(bypass);
          expect(await failure(), isNull);
        },
      );

      test('a main ruleset that never calls the anchor is reported', () async {
        mac.mainRules = ['pass out all flags S/SA keep state'];
        final error = await failure();
        expect(error!.errors.single, contains('n’appellent pas l’ancre'));
      });

      test('which rules let DNS out', () {
        for (final rule in [
          'pass out quick all flags S/SA keep state',
          'pass quick proto tcp from any to any port = domain flags S/SA',
          'pass out log quick on en0 proto udp from any to 9.9.9.9 port = 853',
          'pass out quick on ! lo0 proto udp from any to any port 50:60',
          'pass out quick proto tcp from any to any port 1000 <> 2000',
          'pass out quick proto udp from any to any port != 80',
          'pass out quick proto udp from any to any port >= 53 user = 501',
        ]) {
          expect(letsDnsOut(rule), isTrue, reason: rule);
        }
        for (final rule in [
          'pass in quick proto udp from any to any port = 53',
          'pass out proto udp from any to any port = 53 keep state',
          'pass quick on lo0 all flags S/SA keep state',
          'pass out quick proto icmp all',
          'pass out quick proto tcp from any to any port = 443',
          'pass out quick proto tcp from any to any port 1000 >< 2000',
          'pass out quick proto udp from any port = 53 to any port = 123',
          'block drop out quick proto udp from any to any port = 53',
        ]) {
          expect(letsDnsOut(rule), isFalse, reason: rule);
        }
      });

      test('the anchor is reached by its name or a parent wildcard', () {
        const anchor = 'com.apple/verroudns';
        for (final call in [
          'anchor "com.apple/*" all',
          'anchor "com.apple/verroudns" all',
          'anchor "*" all',
        ]) {
          expect(findPfBypass([call], anchor).anchorCalled, isTrue);
        }
        for (final call in [
          'anchor "com.apple/*" in all',
          'anchor "org.other/*" all',
          'anchor "com.apple/verroudns-dev" all',
        ]) {
          expect(findPfBypass([call], anchor).anchorCalled, isFalse);
        }
      });
    });

    group('overrides of a locked domain (decision 015, F10, F12)', () {
      late Directory resolver;

      setUp(() async {
        await adapter.enforce(); // everything else in place
        resolver = Directory('${dir.path}/resolver')..createSync();
        adapter.protectedDomains = {'example.com'};
      });

      String names() =>
          (resolver.listSync().map((e) => e.uri.pathSegments.last).toList()
                ..sort())
              .join(' ');

      test('puts aside the resolver files aimed at a locked domain, by name, '
          'by parent or by their domain line, and keeps the others', () async {
        File('${resolver.path}/example.com')
            .writeAsStringSync('nameserver 127.0.0.2\nport 5300\n');
        File('${resolver.path}/www.example.com').writeAsStringSync('');
        File('${resolver.path}/com').writeAsStringSync('');
        File('${resolver.path}/harmless').writeAsStringSync(
          '# comment\ndomain example.com\nnameserver 127.0.0.2\n',
        );
        File('${resolver.path}/tailnet.ts.net').writeAsStringSync('');
        File('${resolver.path}/docker.internal').writeAsStringSync('');
        File('${resolver.path}/notexample.com').writeAsStringSync('');

        final applied = await adapter.enforce();

        expect(names(), 'docker.internal notexample.com tailnet.ts.net');
        expect(
          File('${adapter.resolverAside.path}/example.com').readAsStringSync(),
          'nameserver 127.0.0.2\nport 5300\n',
        );
        expect(applied, hasLength(4));
        expect(await adapter.enforce(), isEmpty);
      });

      test('a file put aside again keeps the first copy', () async {
        File('${resolver.path}/example.com').writeAsStringSync('first');
        await adapter.enforce();
        File('${resolver.path}/example.com').writeAsStringSync('second');
        await adapter.enforce();

        expect(names(), isEmpty);
        final aside = adapter.resolverAside.path;
        expect(File('$aside/example.com').readAsStringSync(), 'first');
        expect(File('$aside/example.com-2').readAsStringSync(), 'second');
      });

      test('a file renamed by an older version, a hidden one and a link are '
          'judged by their domain line too', () async {
        const content = 'domain example.com\nnameserver 10.0.0.1\n';
        File('${resolver.path}/foo.verroudns-off').writeAsStringSync(content);
        File('${resolver.path}/.hidden').writeAsStringSync(content);
        final elsewhere = File('${dir.path}/elsewhere')
          ..writeAsStringSync(content);
        Link('${resolver.path}/linked').createSync(elsewhere.path);

        expect(await adapter.enforce(), hasLength(3));
        expect(names(), isEmpty);
        expect(elsewhere.existsSync(), isTrue);
      });

      test('removes the hosts entries of a locked domain', () async {
        File('${dir.path}/hosts').writeAsStringSync(
          '##\n127.0.0.1\tlocalhost\n255.255.255.255\tbroadcasthost\n'
          '::1             localhost\n0.0.0.0 example.com\n',
        );

        expect(await adapter.enforce(), [startsWith('hosts :')]);
        expect(
          File('${dir.path}/hosts').readAsStringSync(),
          '##\n127.0.0.1\tlocalhost\n255.255.255.255\tbroadcasthost\n'
          '::1             localhost\n',
        );
      });

      test('nothing is touched without a locked domain', () async {
        adapter.protectedDomains = const {};
        File('${resolver.path}/example.com').writeAsStringSync('');
        File('${dir.path}/hosts').writeAsStringSync('0.0.0.0 example.com\n');

        expect(await adapter.enforce(), isEmpty);
        expect(names(), 'example.com');
        expect(
          File('${dir.path}/hosts').readAsStringSync(),
          '0.0.0.0 example.com\n',
        );
      });
    });

    group('backup and restore', () {
      test(
        'backup saves the services and the Firefox keys, never twice',
        () async {
          mac
            ..services['Wi-Fi'] = ['192.168.1.1']
            ..firefox[FirefoxPolicy.enterpriseKey] = '1';

          final saved = await adapter.backup();
          expect(saved.services['Wi-Fi'], ['192.168.1.1']);
          expect(saved.firefoxEnterprise, isTrue);
          expect(saved.firefoxDoh, isFalse);

          await adapter.enforce();
          final again = await adapter.backup();
          expect(again.services['Wi-Fi'], ['192.168.1.1']);
        },
      );

      test('restore puts everything back as it was', () async {
        mac
          ..services['Wi-Fi'] = ['192.168.1.1']
          ..store[FakeMac.key(surfshark)] = ['162.252.172.57']
          ..anchorRules = null
          ..pfEnabled = false;
        await adapter.backup();
        await adapter.enforce();
        mac.services['iPhone USB'] = kLoopbackDns; // appeared afterwards

        await adapter.restore();

        expect(mac.services['Wi-Fi'], ['192.168.1.1']);
        expect(mac.services['USB 10/100/1000 LAN'], isEmpty);
        expect(mac.services['iPhone USB'], isEmpty);
        expect(mac.store[FakeMac.key(surfshark)], ['162.252.172.57']);
        expect(mac.anchorRules, isEmpty);
        expect(mac.pfTokens, isEmpty);
        expect(File('${dir.path}/pf-token').existsSync(), isFalse);
        expect(File('${dir.path}/scutil-backup.json').existsSync(), isFalse);
        expect(mac.defaults.values, everyElement(isEmpty));
      });

      test('a key republished by its VPN since is not overwritten', () async {
        mac.store[FakeMac.key(surfshark)] = ['162.252.172.57'];
        await adapter.enforce();
        mac.store[FakeMac.key(surfshark)] = ['10.8.0.1'];

        await adapter.restore();
        expect(mac.store[FakeMac.key(surfshark)], ['10.8.0.1']);
      });

      test('Firefox keys that existed before stay', () async {
        mac.firefox[FirefoxPolicy.dohKey] = '{\n    Enabled = 1;\n}';
        await adapter.backup();
        await adapter.enforce();

        await adapter.restore();
        expect(mac.firefox.keys, [FirefoxPolicy.dohKey]);
      });

      test('Developer Edition keys that existed before stay, Nightly keys '
          'go', () async {
        mac.defaults[kFirefoxDevDomain] = {FirefoxPolicy.enterpriseKey: '1'};
        final saved = await adapter.backup();
        expect(saved.firefoxOtherKeys, {
          kFirefoxDevDomain: {FirefoxPolicy.enterpriseKey},
          kFirefoxNightlyDomain: <String>{},
        });
        await adapter.enforce();

        await adapter.restore();
        expect(mac.defaults[kFirefoxDevDomain]!.keys, [
          FirefoxPolicy.enterpriseKey,
        ]);
        expect(mac.defaults[kFirefoxNightlyDomain], isEmpty);
      });

      test('a backup without the other Firefox domains (older version) '
          'removes their keys', () async {
        await adapter.enforce();
        File('${dir.path}/dns-backup.json').writeAsStringSync(
          jsonEncode({
            'services': <String, Object?>{},
            'firefox': {FirefoxPolicy.enterpriseKey: false},
          }),
        );

        await adapter.restore();
        expect(mac.defaults.values, everyElement(isEmpty));
        expect(
          MacBackup.fromJson(
            jsonDecode(jsonEncode(adapter.readBackup().toJson()))
                as Map<String, Object?>,
          ).firefoxOtherKeys,
          isEmpty,
        );
      });

      test('pf on before install is on again after a pfctl -d', () async {
        await adapter.backup(); // pf on, held by another tool's rules
        await adapter.enforce();
        mac // pfctl -d drops every reference
          ..pfEnabled = false
          ..pfOtherReference = false;
        await adapter.enforce(); // our own reference now

        await adapter.restore();
        expect(mac.pfEnabled, isTrue);
        expect(logs, contains(startsWith('Restauration : pf réactivé')));
      });

      test('pf off before install is off again after the restore', () async {
        mac
          ..pfEnabled = false
          ..pfOtherReference = false;
        await adapter.backup();
        await adapter.enforce();
        expect(mac.pfEnabled, isTrue);

        await adapter.restore();
        expect(mac.pfEnabled, isFalse);
      });

      test('the backup records whether pf was on', () async {
        expect((await adapter.backup()).pfEnabled, isTrue);
        final json = jsonDecode(
          File('${dir.path}/dns-backup.json').readAsStringSync(),
        ) as Map<String, Object?>;
        expect(MacBackup.fromJson(json).pfEnabled, isTrue);
        expect(MacBackup.fromJson(const {}).pfEnabled, isNull);
      });

      test('a stale pf token does not fail the restoration', () async {
        mac.pfEnabled = false;
        await adapter.enforce();
        mac.pfTokens.clear(); // pf restarted since

        await adapter.restore();
        expect(File('${dir.path}/pf-token').existsSync(), isFalse);
        expect(logs, contains(startsWith('Restauration : référence pf déjà')));
      });

      test('loopback left by an interrupted removal is never saved nor put '
          'back as the original DNS', () async {
        mac.services['Wi-Fi'] = [...kLoopbackDns];
        final saved = await adapter.backup();
        expect(saved.services['Wi-Fi'], isEmpty);

        // A backup written by an older version may already hold it.
        final file = File('${dir.path}/dns-backup.json');
        file.writeAsStringSync(
          file.readAsStringSync().replaceFirst(
            '"Wi-Fi": []',
            '"Wi-Fi": ["127.0.0.1", "::1"]',
          ),
        );
        expect(adapter.readBackup().services['Wi-Fi'], kLoopbackDns);
        await adapter.enforce();
        await adapter.restore();
        expect(mac.services['Wi-Fi'], isEmpty);
      });

      test('without a backup every service goes back to automatic', () async {
        await adapter.enforce();
        await adapter.restore();
        expect(mac.services.values, everyElement(isEmpty));
      });
    });
  });
}
