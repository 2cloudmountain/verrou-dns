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

  /// NextDNS for [profileId], with this machine's [deviceName] (shown in
  /// the NextDNS logs). [knownIps] (persisted, refreshed through the tunnel)
  /// are tried before the built-in anycast addresses.
  factory DohEndpoint.nextDns({
    required String profileId,
    required String deviceName,
    Iterable<String> knownIps = const [],
  }) {
    if (!_profileId.hasMatch(profileId)) {
      throw ArgumentError.value(profileId, 'profileId', 'invalid');
    }
    return DohEndpoint(
      label: 'NextDNS',
      url: Uri(
        scheme: 'https',
        host: nextDnsHost,
        pathSegments: [profileId, nextDnsDeviceName(deviceName)],
      ),
      bootstrapIps: {...knownIps, ...nextDnsAnycastIps},
    );
  }

  /// Cloudflare DoH by IP (fallback mode, PLAN §3.6). Verified on the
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

  /// Google DoH by IP (fallback mode). Replaces Quad9, which answers
  /// HTTP 505 to HTTP/1.1, the only version `HttpClient` speaks (owner's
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

  static const nextDnsHost = 'dns.nextdns.io';

  /// NextDNS anycast addresses (`anycast.dns.nextdns.io`), stable. The IPv6
  /// ones could not be tested (no IPv6 during spike S1).
  static const nextDnsAnycastIps = [
    '45.90.28.0',
    '45.90.30.0',
    '2a07:a8c0::',
    '2a07:a8c1::',
  ];

  static final _profileId = RegExp(r'^[a-z0-9]{1,32}$');

  final String label;
  final Uri url;

  /// Addresses to try, in order. Never resolved through the system DNS.
  final List<String> bootstrapIps;

  @override
  String toString() => '$label ($url)';
}

/// The device name put in the NextDNS DoH URL: [hostname] reduced to
/// `[A-Za-z0-9-]` (other characters become `-`), at most 63 characters, so
/// it needs no URL encoding.
String nextDnsDeviceName(String hostname) {
  final cleaned = hostname
      .replaceAll(RegExp('[^A-Za-z0-9-]'), '-')
      .replaceAll(RegExp('-{2,}'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  final name = cleaned.isEmpty ? 'VerrouDNS' : cleaned;
  return name.length > 63 ? name.substring(0, 63) : name;
}
