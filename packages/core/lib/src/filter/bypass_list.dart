import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/model/domain.dart';
import 'package:verroudns_core/src/model/vpn.dart';

// The downloaded anti-bypass list (HaGeZi « DoH/VPN/TOR/Proxy Bypass »,
// decision 024): how it is read, when it is accepted, and what is taken out
// of it. The list itself is GPL-3.0: never embedded in this repository.

/// A list with fewer domains than this is refused: without a floor, repeated
/// losses just under [kMaxBypassListLossPercent] would empty it.
const int kMinBypassListDomains = 10000;

/// A list that loses more than this, compared with the last accepted one,
/// is refused.
const int kMaxBypassListLossPercent = 20;

/// Unreadable lines tolerated in a list, in percent: one odd line must not
/// stop the updates, an HTML page or a binary file must be refused.
const int kMaxBypassListInvalidPercent = 1;

/// Domains that the list must never block (proposal « filtrage-local », §3).
/// There is no setting to add one. Only surfshark.com was really in the list
/// when this was written (see [kKnownVpns]); these are precautions.
const Set<String> kBypassListExceptions = {
  // Systems.
  'apple.com', 'icloud.com', 'microsoft.com', 'windowsupdate.com',
  // Google.
  'google.com', 'googleapis.com', 'gstatic.com',
  // Development.
  'github.com', 'githubusercontent.com', 'gitlab.com', //
  'pub.dev', 'dart.dev', 'flutter.dev',
  // Claude.
  'anthropic.com', 'claude.ai', 'claude.com',
  // Hosting.
  'cloudflare.com', 'amazonaws.com', 'cloudfront.net', //
  'akamai.net', 'fastly.net',
  // Browsers.
  'mozilla.org', 'brave.com',
};

/// Encrypted DNS servers, relays and VPNs that live under an exception. The
/// list names a parent without its subdomains, so taking `mullvad.net` out
/// would also open `dns.mullvad.net`: these stay blocked.
const Set<String> kBlockedUnderExceptions = {
  'dns.apple.com',
  'dns.cloudflare.com',
  'dns.google.com',
  'dns.mullvad.net',
  'dns.surfshark.com',
  'dns1.nordvpn.com',
  'dns2.nordvpn.com',
  'doh.mullvad.net',
  'mask-canary.icloud.com',
  'mask-h2.icloud.com',
  'mask.icloud.com',
  'vpn.mozilla.org',
};

/// Why a downloaded list was refused.
enum BypassListRefusal { unreadable, tooSmall, shrunk }

/// A downloaded list that must not replace the current one.
final class BypassListRefusedException implements Exception {
  BypassListRefusedException(this.reason, this.message);

  final BypassListRefusal reason;

  /// User-facing explanation, in French.
  final String message;

  @override
  String toString() => 'BypassListRefusedException(${reason.name}: $message)';
}

/// Reads a downloaded list (one domain per line, `#` comments) and applies
/// the acceptance rules. [previousCount] is the size of the last accepted
/// list, `null` when there is none.
///
/// Throws a [BypassListRefusedException] when the current list must be kept.
Set<String> acceptBypassList(String text, {required int? previousCount}) {
  final domains = <String>{};
  var entries = 0;
  var invalid = 0;
  for (final raw in text.split('\n')) {
    final hash = raw.indexOf('#');
    final line = (hash < 0 ? raw : raw.substring(0, hash)).trim();
    if (line.isEmpty) continue;
    entries++;
    try {
      domains.add(Domains.normalize(line));
    } on RuleViolationException {
      invalid++;
    }
  }
  if (domains.isEmpty ||
      invalid * 100 > entries * kMaxBypassListInvalidPercent) {
    throw BypassListRefusedException(
      BypassListRefusal.unreadable,
      'liste illisible ($invalid ligne(s) invalide(s) sur $entries)',
    );
  }
  final count = domains.length;
  if (count < kMinBypassListDomains) {
    throw BypassListRefusedException(
      BypassListRefusal.tooSmall,
      'liste trop courte ($count domaines, minimum $kMinBypassListDomains)',
    );
  }
  if (previousCount != null &&
      count * 100 < previousCount * (100 - kMaxBypassListLossPercent)) {
    throw BypassListRefusedException(
      BypassListRefusal.shrunk,
      'liste réduite de plus de $kMaxBypassListLossPercent % '
      '($previousCount domaines avant, $count maintenant)',
    );
  }
  return domains;
}

/// The domains of [list] to block, without the exceptions and those of the
/// chosen [vpn] (`null`: no VPN is allowed).
///
/// An exception takes out that exact domain and its parents, never its
/// subdomains: `google.com` leaves `dns.google.com` blocked.
Set<String> applyBypassExceptions(Set<String> list, VpnProvider? vpn) {
  final result = {...list};
  for (final exception in {...kBypassListExceptions, ...?vpn?.domains}) {
    var candidate = exception;
    while (true) {
      if (result.remove(candidate)) {
        final removed = candidate;
        result.addAll(
          kBlockedUnderExceptions.where((d) => Domains.covers(removed, d)),
        );
      }
      final dot = candidate.indexOf('.');
      if (dot < 0) break;
      candidate = candidate.substring(dot + 1);
    }
  }
  return result;
}
