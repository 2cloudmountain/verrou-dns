/// DoH servers the daemon can reach without any DNS (decision 004): a URL
/// whose host name is only used for SNI and certificate checks, and IP
/// addresses to connect to.
final class DohEndpoint {
  DohEndpoint({
    required this.label,
    required this.url,
    required Iterable<String> bootstrapIps,
  }) : bootstrapIps = List.unmodifiable(bootstrapIps) {
    if (this.bootstrapIps.isEmpty) {
      throw ArgumentError.value(bootstrapIps, 'bootstrapIps', 'is empty');
    }
  }

  /// Cloudflare DoH by IP (preferred, decision 024 D2). Verified on the
  /// owner's Windows machine on 2026-12-02 (TCP, TLS and a DoH query).
  factory DohEndpoint.cloudflare() => DohEndpoint(
    label: 'Cloudflare',
    url: Uri.parse('https://cloudflare-dns.com/dns-query'),
    bootstrapIps: const [
      '1.1.1.1',
      '1.0.0.1',
      '2606:4700:4700::1111',
      '2606:4700:4700::1001',
    ],
  );

  /// Google DoH by IP, when Cloudflare does not answer. Replaces Quad9, which
  /// answers HTTP 505 to HTTP/1.1, the only version `HttpClient` speaks (owner's
  /// decision of 2026-12-02). Verified on the owner's Windows machine.
  factory DohEndpoint.google() => DohEndpoint(
    label: 'Google',
    url: Uri.parse('https://dns.google/dns-query'),
    bootstrapIps: const [
      '8.8.8.8',
      '8.8.4.4',
      '2001:4860:4860::8888',
      '2001:4860:4860::8844',
    ],
  );

  final String label;
  final Uri url;

  /// Addresses to try, in order. Never resolved through the system DNS.
  final List<String> bootstrapIps;

  @override
  String toString() => '$label ($url)';
}
