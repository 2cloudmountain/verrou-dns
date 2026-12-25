import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

String listOf(int count, {List<String> extra = const []}) => [
  '# Title: test list',
  '#',
  for (var i = 0; i < count; i++) 'd$i.example.com',
  ...extra,
].join('\n');

Matcher refusedFor(BypassListRefusal reason) => throwsA(
  isA<BypassListRefusedException>().having((e) => e.reason, 'reason', reason),
);

void main() {
  group('acceptBypassList', () {
    test('reads one domain per line, without comments nor duplicates', () {
      final domains = acceptBypassList(
        '${listOf(10000, extra: ['Mullvad.NET.', 'd1.example.com'])}'
        '\r\nprotonvpn.com # a comment\r\n\r\n',
        previousCount: null,
      );

      expect(domains, hasLength(10002));
      expect(domains, containsAll(['mullvad.net', 'protonvpn.com']));
    });

    test('refuses an empty list or one with comments only', () {
      for (final text in ['', '\n\n', '# Title\n# nothing\n']) {
        expect(
          () => acceptBypassList(text, previousCount: null),
          refusedFor(BypassListRefusal.unreadable),
        );
      }
    });

    test('refuses an HTML page', () {
      expect(
        () => acceptBypassList(
          '<!DOCTYPE html>\n<html>\n<p>Not found</p>\n</html>',
          previousCount: null,
        ),
        refusedFor(BypassListRefusal.unreadable),
      );
    });

    test('tolerates 1 % of invalid lines, not more', () {
      String withInvalid(int count) =>
          listOf(10000, extra: [for (var i = 0; i < count; i++) '|| bad $i']);

      expect(
        acceptBypassList(withInvalid(100), previousCount: null),
        hasLength(10000),
      );
      expect(
        () => acceptBypassList(withInvalid(102), previousCount: null),
        refusedFor(BypassListRefusal.unreadable),
      );
    });

    test('refuses fewer than 10 000 domains, even without a previous list '
        'or after a small loss', () {
      expect(acceptBypassList(listOf(10000), previousCount: null), isNotEmpty);
      for (final previous in [null, 10100]) {
        expect(
          () => acceptBypassList(listOf(9999), previousCount: previous),
          refusedFor(BypassListRefusal.tooSmall),
        );
      }
    });

    test('refuses a loss of more than 20 %, accepts exactly 20 %', () {
      expect(
        acceptBypassList(listOf(12000), previousCount: 15000),
        hasLength(12000),
      );
      expect(
        () => acceptBypassList(listOf(11999), previousCount: 15000),
        refusedFor(BypassListRefusal.shrunk),
      );
    });
  });

  group('applyBypassExceptions', () {
    DomainMatcher blocked(Set<String> list, {String vpn = kNoVpnId}) =>
        DomainMatcher(applyBypassExceptions(list, vpnById(vpn)));

    test('an exception never opens its listed subdomains', () {
      final m = blocked({'google.com', 'dns.google.com', 'x.github.com'});

      expect(m.blocks('www.google.com'), isFalse);
      expect(m.blocks('dns.google.com'), isTrue);
      expect(m.blocks('x.github.com'), isTrue);
      expect(m.blocks('github.com'), isFalse);
    });

    test('an encrypted DNS under an exception stays blocked even when the '
        'list only named its parent', () {
      final m = blocked({
        'google.com',
        'mozilla.org',
        'surfshark.com',
        'mullvad.net',
      }, vpn: 'surfshark');

      expect(m.blocks('dns.google.com'), isTrue);
      expect(m.blocks('vpn.mozilla.org'), isTrue);
      expect(m.blocks('api.surfshark.com'), isFalse);
      expect(m.blocks('dns.surfshark.com'), isTrue);
      expect(m.blocks('mullvad.net'), isTrue);
    });

    test('a listed parent of an exception is taken out too', () {
      final m = blocked({'proton.me'}, vpn: 'protonvpn');
      expect(m.blocks('vpn-api.proton.me'), isFalse);
    });

    test('adds nothing for an exception that the list does not name', () {
      expect(applyBypassExceptions({'a.example'}, vpnById('mullvad')), {
        'a.example',
      });
    });

    test('only the chosen VPN is allowed', () {
      final list = {for (final vpn in kKnownVpns) ...vpn.domains};
      for (final chosen in kKnownVpns) {
        final m = blocked(list, vpn: chosen.id);
        for (final vpn in kKnownVpns) {
          for (final domain in vpn.domains) {
            expect(
              m.blocks(domain),
              vpn.id != chosen.id,
              reason: '$domain with ${chosen.name} chosen',
            );
          }
        }
      }
      final none = blocked(list);
      expect(list.every(none.blocks), isTrue);
    });

    test('exceptions are normalized domains, each kept host is under one', () {
      final all = {
        ...kBypassListExceptions,
        for (final vpn in kKnownVpns) ...vpn.domains,
      };
      for (final domain in {...all, ...kBlockedUnderExceptions}) {
        expect(Domains.normalize(domain), domain);
      }
      for (final host in kBlockedUnderExceptions) {
        expect(
          all.any((e) => e != host && Domains.covers(e, host)),
          isTrue,
          reason: host,
        );
      }
    });
  });
}

/// Suffix matching, like the local DNS server.
final class DomainMatcher {
  DomainMatcher(this.domains);

  final Set<String> domains;

  bool blocks(String name) => domains.any((d) => Domains.covers(d, name));
}
