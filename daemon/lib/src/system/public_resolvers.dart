import 'dart:io';

import 'package:meta/meta.dart';

/// Addresses of the well-known public resolvers (DNS, DoH, DoT, DoQ),
/// blocked on every port for everyone but the engine (decision 015, F9,
/// F11): a browser or an app set to DoH by IP, or Windows' own DoH, would
/// otherwise skip the local DNS. Only addresses that serve DNS and nothing
/// else; single addresses or CIDR blocks (what both `pf` tables and the
/// Windows firewall accept).
///
/// The engine itself is never blocked: it reaches NextDNS, and the
/// fallback and reference points use Cloudflare and Google.
const List<String> kPublicResolverAddresses = [
  // Cloudflare (1.1.1.1, security, family).
  '1.1.1.1', '1.0.0.1', '1.1.1.2', '1.0.0.2', '1.1.1.3', '1.0.0.3',
  '2606:4700:4700::1111', '2606:4700:4700::1001',
  '2606:4700:4700::1112', '2606:4700:4700::1002',
  '2606:4700:4700::1113', '2606:4700:4700::1003',
  // Google Public DNS (and DNS64).
  '8.8.8.8', '8.8.4.4',
  '2001:4860:4860::8888', '2001:4860:4860::8844',
  '2001:4860:4860::6464', '2001:4860:4860::64',
  // Quad9.
  '9.9.9.9', '149.112.112.112', '9.9.9.10', '149.112.112.10',
  '9.9.9.11', '149.112.112.11',
  '2620:fe::fe', '2620:fe::9', '2620:fe::10', '2620:fe::fe:10',
  '2620:fe::11', '2620:fe::fe:11',
  // OpenDNS.
  '208.67.222.222', '208.67.220.220', '208.67.222.123', '208.67.220.123',
  '2620:119:35::35', '2620:119:53::53',
  '2620:119:35::123', '2620:119:53::123',
  // AdGuard DNS.
  '94.140.14.14', '94.140.15.15', '94.140.14.15', '94.140.15.16',
  '94.140.14.140', '94.140.14.141',
  '2a10:50c0::ad1:ff', '2a10:50c0::ad2:ff',
  '2a10:50c0::bad1:ff', '2a10:50c0::bad2:ff',
  '2a10:50c0::1:ff', '2a10:50c0::2:ff',
  // CleanBrowsing.
  '185.228.168.9', '185.228.169.9', '185.228.168.10', '185.228.169.11',
  '185.228.168.168', '185.228.169.168',
  // Mullvad DNS.
  '194.242.2.2', '194.242.2.3', '194.242.2.4', '194.242.2.5',
  '194.242.2.6', '194.242.2.9',
  // Control D (free resolvers).
  '76.76.2.0/29', '76.76.10.0/29',
  // NextDNS anycast: another NextDNS profile in a browser (F9).
  '45.90.28.0/24', '45.90.30.0/24',
  '2a07:a8c0::/32', '2a07:a8c1::/32',
];

/// An inclusive range of IPv4 or IPv6 addresses, read from what the
/// firewalls store or print: `a`, `a-b`, `a/prefix` or `a/mask` (decision
/// 015, F6 and F9).
@immutable
final class AddressRange {
  const AddressRange(this.start, this.end, this.bits);

  final BigInt start;
  final BigInt end;

  /// 32 or 128.
  final int bits;

  /// `null` for anything else (keywords such as `LocalSubnet` included).
  static AddressRange? tryParse(String text) {
    final trimmed = text.trim();
    final dash = trimmed.indexOf('-');
    if (dash > 0) {
      final a = _address(trimmed.substring(0, dash));
      final b = _address(trimmed.substring(dash + 1));
      if (a == null || b == null || a.$2 != b.$2 || a.$1 > b.$1) return null;
      return AddressRange(a.$1, b.$1, a.$2);
    }
    final slash = trimmed.indexOf('/');
    if (slash > 0) {
      final a = _address(trimmed.substring(0, slash));
      if (a == null) return null;
      final prefix = _prefix(trimmed.substring(slash + 1), a.$2);
      if (prefix == null) return null;
      final all = (BigInt.one << a.$2) - BigInt.one;
      final host = (BigInt.one << (a.$2 - prefix)) - BigInt.one;
      final first = a.$1 & (all ^ host);
      return AddressRange(first, first | host, a.$2);
    }
    final a = _address(trimmed);
    return a == null ? null : AddressRange(a.$1, a.$1, a.$2);
  }

  /// Whether the union of [have] contains every range of [wanted].
  static bool covers(Iterable<String> have, Iterable<String> wanted) {
    final ranges = [for (final text in have) ?AddressRange.tryParse(text)];
    return wanted.every((text) {
      final range = AddressRange.tryParse(text);
      return range != null && range.coveredBy(ranges);
    });
  }

  /// Whether the union of [others] contains this whole range.
  bool coveredBy(Iterable<AddressRange> others) {
    final sorted = [
      for (final other in others)
        if (other.bits == bits) other,
    ]..sort((a, b) => a.start.compareTo(b.start));
    var next = start;
    for (final other in sorted) {
      if (other.start > next) break;
      if (other.end >= next) {
        if (other.end >= end) return true;
        next = other.end + BigInt.one;
      }
    }
    return false;
  }

  static (BigInt, int)? _address(String text) {
    final address = InternetAddress.tryParse(text.trim());
    if (address == null) return null;
    var value = BigInt.zero;
    for (final byte in address.rawAddress) {
      value = (value << 8) | BigInt.from(byte);
    }
    return (value, address.rawAddress.length * 8);
  }

  /// `24`, or a mask such as `255.255.255.0` (contiguous ones only).
  static int? _prefix(String text, int bits) {
    final number = int.tryParse(text);
    if (number != null) return number >= 0 && number <= bits ? number : null;
    final mask = _address(text);
    if (mask == null || mask.$2 != bits) return null;
    final ones = mask.$1.toRadixString(2).padLeft(bits, '0');
    final prefix = ones.contains('0') ? ones.indexOf('0') : bits;
    return ones.substring(prefix).contains('1') ? null : prefix;
  }

  @override
  bool operator ==(Object other) =>
      other is AddressRange &&
      other.start == start &&
      other.end == end &&
      other.bits == bits;

  @override
  int get hashCode => Object.hash(start, end, bits);
}
