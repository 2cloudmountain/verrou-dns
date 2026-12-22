import 'package:verroudns_core/verroudns_core.dart';

/// Decides whether the local DNS server answers a name itself as blocked.
///
/// V2 extension point (PLAN §10, "approach B"): a fully local filtering
/// source can implement this interface.
abstract interface class FilterSource {
  /// Whether a query for [name] (lowercase, no trailing dot) is blocked.
  bool blocks(String name);
}

/// A set of blocked domains; each covers its subdomains (like NextDNS).
final class DomainSetFilter implements FilterSource {
  /// [domains] are normalized with [Domains.normalize] (throws on invalid).
  DomainSetFilter(Iterable<String> domains)
    : _domains = Set.unmodifiable(domains.map(Domains.normalize));

  /// [domains] already normalized: used for large lists, not checked again.
  DomainSetFilter.normalized(Set<String> domains)
    : _domains = Set.unmodifiable(domains);

  /// Blocks nothing.
  DomainSetFilter.empty() : _domains = const {};

  final Set<String> _domains;

  Set<String> get domains => _domains;

  @override
  bool blocks(String name) {
    if (_domains.isEmpty || name.isEmpty) return false;
    // Check the name, then each parent: `a.b.example.com`, `b.example.com`…
    var candidate = name;
    while (true) {
      if (_domains.contains(candidate)) return true;
      final dot = candidate.indexOf('.');
      if (dot < 0) return false;
      candidate = candidate.substring(dot + 1);
    }
  }
}
