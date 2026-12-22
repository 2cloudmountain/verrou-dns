import 'dart:typed_data';

/// Where the local DNS server forwards queries (NextDNS, or a fallback
/// resolver in fallback mode). Interchangeable at runtime.
///
/// V2 extension point (PLAN §10): a fully local resolver can implement it.
abstract interface class DnsUpstream {
  /// Short name for status and logs, e.g. `NextDNS` or `Cloudflare`.
  String get label;

  /// Sends a wire-format query (ID 0) and returns the wire-format response.
  /// Throws [UpstreamException] when no valid response could be obtained.
  Future<Uint8List> exchange(Uint8List query);

  /// Releases connections. The upstream must not be used afterwards.
  void close();
}

/// An upstream that keeps connections open between queries.
abstract interface class ReconnectingUpstream implements DnsUpstream {
  /// The next queries use new connections (network change, wake). Calls in
  /// flight are left alone.
  void resetConnections();
}

/// The upstream could not answer.
final class UpstreamException implements Exception {
  UpstreamException(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() => 'UpstreamException: $message';
}
