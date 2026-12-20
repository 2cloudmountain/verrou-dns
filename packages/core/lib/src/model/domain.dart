import 'package:verroudns_core/src/errors.dart';

/// Domain name rules. A blocked domain covers all its subdomains, like the
/// NextDNS denylist.
abstract final class Domains {
  static final _label = RegExp(r'^[a-z0-9_](?:[a-z0-9_-]*[a-z0-9_])?$');
  static final _numeric = RegExp(r'^[0-9]+$');

  /// Returns the canonical form of [input] (trimmed, lowercase, no trailing
  /// dot) or throws a [RuleViolationException] with [ErrorCodes.invalidDomain].
  ///
  /// Only ASCII hostnames are accepted: internationalized names must be given
  /// in punycode (`xn--...`). URLs, wildcards and IP addresses are rejected.
  static String normalize(String input) {
    var domain = input.trim().toLowerCase();
    if (domain.endsWith('.')) {
      domain = domain.substring(0, domain.length - 1);
    }
    final labels = domain.split('.');
    final valid =
        domain.isNotEmpty &&
        domain.length <= 253 &&
        labels.length >= 2 &&
        labels.every((l) => l.length <= 63 && _label.hasMatch(l)) &&
        !_numeric.hasMatch(labels.last);
    if (!valid) {
      throw RuleViolationException.single(
        ErrorCodes.invalidDomain,
        '« $input » n’est pas un nom de domaine valide '
        '(exemple attendu : youtube.com, sans https:// ni chemin).',
      );
    }
    return domain;
  }

  /// Whether a block on [blocked] applies to a query for [queried].
  /// Both must already be normalized.
  static bool covers(String blocked, String queried) =>
      queried == blocked || queried.endsWith('.$blocked');
}
