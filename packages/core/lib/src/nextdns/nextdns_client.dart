import 'dart:convert';
import 'dart:math';

import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/nextdns/http_date.dart';
import 'package:verroudns_core/src/nextdns/http_transport.dart';
import 'package:verroudns_core/src/nextdns/nextdns_errors.dart';
import 'package:verroudns_core/src/nextdns/nextdns_models.dart';
import 'package:verroudns_core/src/nextdns/retry_policy.dart';
import 'package:verroudns_core/src/version.dart';

/// The two domain lists of a profile.
enum DomainList { denylist, allowlist }

/// Waits for [delay]. Injected so tests do not actually wait.
typedef Sleep = Future<void> Function(Duration delay);

Future<void> _realSleep(Duration delay) => Future<void>.delayed(delay);

/// Client of the NextDNS API (`docs/decisions/003-api-nextdns.md`).
///
/// - Always sends `User-Agent: VerrouDNS/<version>` (Cloudflare rejects some
///   default user agents with error 1010).
/// - Reads the body even on `200`: NextDNS reports declined changes there.
/// - Retries transient failures with exponential backoff.
/// - Reports the `Date` header of every response to [onServerTime] (trusted
///   clock).
final class NextDnsClient {
  NextDnsClient({
    required this._transport,
    required String apiKey,
    this.retryPolicy = const RetryPolicy(),
    this._sleep = _realSleep,
    Random? random,
    this.onServerTime,
    Uri? baseUrl,
  }) : _apiKey = apiKey,
       _random = random ?? Random(),
       baseUrl = baseUrl ?? defaultBaseUrl {
    if (apiKey.trim().isEmpty) {
      throw ArgumentError.value('<empty>', 'apiKey', 'must not be empty');
    }
  }

  static final Uri defaultBaseUrl = Uri.parse('https://api.nextdns.io');

  /// Value of the `User-Agent` header.
  static const userAgent = 'VerrouDNS/$kVerrouVersion';

  final HttpTransport _transport;
  final String _apiKey;
  final Sleep _sleep;
  final Random _random;
  final RetryPolicy retryPolicy;
  final Uri baseUrl;

  /// Called with the server time of every response carrying a valid `Date`.
  final void Function(DateTime serverTime)? onServerTime;

  // --- Profiles -----------------------------------------------------------

  Future<List<NextDnsProfileSummary>> listProfiles() async {
    final data = _data(await _request('GET', ['profiles']));
    return [
      for (final (i, raw) in asJsonList(data, 'data').indexed)
        NextDnsProfileSummary.fromJson(asJsonMap(raw, 'data[$i]')),
    ];
  }

  /// Creates a profile and returns its id. Initial content (denylist,
  /// sections such as `parentalControl`) is sent in the same request.
  ///
  /// Throws [NextDnsDeclined] with code `duplicate` if the name is taken.
  Future<String> createProfile({
    required String name,
    List<DomainListEntry> denylist = const [],
    List<DomainListEntry> allowlist = const [],
    Map<String, JsonMap> sections = const {},
  }) async {
    final data = _data(
      await _request(
        'POST',
        ['profiles'],
        body: {
          'name': name,
          'denylist': [for (final e in denylist) e.toJson()],
          'allowlist': [for (final e in allowlist) e.toJson()],
          ...sections,
        },
      ),
    );
    return readField<String>(asJsonMap(data, 'data'), 'id');
  }

  Future<ProfileSnapshot> getProfile(String profileId) async {
    final data = _data(await _request('GET', ['profiles', profileId]));
    return ProfileSnapshot.fromJson(asJsonMap(data, 'data'));
  }

  Future<void> deleteProfile(String profileId) =>
      _request('DELETE', ['profiles', profileId]);

  /// `PATCH /profiles/{id}/{section}` with only the given fields.
  Future<void> patchSection(String profileId, String section, JsonMap fields) =>
      _request('PATCH', ['profiles', profileId, section], body: fields);

  // --- Domain lists ---------------------------------------------------------

  Future<List<DomainListEntry>> getList(
    String profileId,
    DomainList list,
  ) async {
    final data = _data(
      await _request('GET', ['profiles', profileId, list.name]),
    );
    return [
      for (final (i, raw) in asJsonList(data, 'data').indexed)
        DomainListEntry.fromJson(asJsonMap(raw, 'data[$i]')),
    ];
  }

  /// Throws [NextDnsDeclined] with code `duplicate` if the entry exists.
  Future<void> addEntry(
    String profileId,
    DomainList list,
    DomainListEntry entry,
  ) => _request('POST', [
    'profiles',
    profileId,
    list.name,
  ], body: entry.toJson());

  Future<void> setEntryActive(
    String profileId,
    DomainList list,
    String domain, {
    required bool active,
  }) => _request(
    'PATCH',
    ['profiles', profileId, list.name, domain],
    body: {'active': active},
  );

  Future<void> removeEntry(String profileId, DomainList list, String domain) =>
      _request('DELETE', ['profiles', profileId, list.name, domain]);

  /// Replaces the whole list (entries not given are removed).
  Future<void> replaceList(
    String profileId,
    DomainList list,
    List<DomainListEntry> entries,
  ) => _request(
    'PUT',
    ['profiles', profileId, list.name],
    body: [for (final e in entries) e.toJson()],
  );

  // --- Rewrites -------------------------------------------------------------

  Future<void> removeRewrite(String profileId, String rewriteId) =>
      _request('DELETE', ['profiles', profileId, 'rewrites', rewriteId]);

  // --- Plumbing -------------------------------------------------------------

  Object? _data(Object? json) {
    if (json is Map<String, Object?> && json.containsKey('data')) {
      return json['data'];
    }
    throw NextDnsProtocolError('Response has no "data" field');
  }

  /// Sends a request and returns the decoded JSON body (`null` if empty).
  Future<Object?> _request(
    String method,
    List<String> pathSegments, {
    Object? body,
  }) async {
    final call = HttpCall(
      method: method,
      url: baseUrl.replace(pathSegments: pathSegments),
      headers: {
        'X-Api-Key': _apiKey,
        'User-Agent': userAgent,
        'Accept': 'application/json',
        if (body != null) 'Content-Type': 'application/json',
      },
      body: body == null ? null : jsonEncode(body),
    );

    for (var attempt = 1; ; attempt++) {
      try {
        return await _sendOnce(call);
      } on NextDnsException catch (e) {
        if (!e.isTransient || attempt >= retryPolicy.maxAttempts) rethrow;
        await _sleep(retryPolicy.delayBeforeRetry(attempt, _random));
      }
    }
  }

  Future<Object?> _sendOnce(HttpCall call) async {
    final HttpReply reply;
    try {
      reply = await _transport.send(call);
    } on TransportException catch (e) {
      throw NextDnsNetworkError(
        '${call.method} ${call.url.path}: ${e.message}',
      );
    }

    final date = reply.headers['date'];
    if (date != null) {
      final serverTime = parseHttpDate(date);
      if (serverTime != null) onServerTime?.call(serverTime);
    }

    Object? json;
    if (reply.body.trim().isNotEmpty) {
      try {
        json = jsonDecode(reply.body);
      } on FormatException {
        json = null;
        if (reply.statusCode >= 200 && reply.statusCode < 300) {
          throw NextDnsProtocolError(
            'Invalid JSON body',
            statusCode: reply.statusCode,
          );
        }
      }
    }

    final codes = _errorCodes(json);
    final status = reply.statusCode;
    final where = '${call.method} ${call.url.path}';
    final message = codes.isEmpty ? '$where → $status' : '$where → $codes';

    if (status >= 200 && status < 300) {
      if (codes.isNotEmpty) {
        throw NextDnsDeclined(message, statusCode: status, codes: codes);
      }
      return json;
    }
    throw switch (status) {
      401 ||
      403 => NextDnsAccessDenied(message, statusCode: status, codes: codes),
      404 => NextDnsNotFound(message, statusCode: status, codes: codes),
      429 => NextDnsRateLimited(message, statusCode: status, codes: codes),
      >= 500 => NextDnsServerError(message, statusCode: status, codes: codes),
      >= 400 => NextDnsInvalidRequest(
        message,
        statusCode: status,
        codes: codes,
      ),
      _ => NextDnsProtocolError(message, statusCode: status),
    };
  }

  static List<String> _errorCodes(Object? json) {
    if (json is! Map<String, Object?>) return const [];
    final errors = json['errors'];
    if (errors is! List<Object?>) return const [];
    return [
      for (final error in errors)
        if (error is Map<String, Object?>)
          switch (error['code']) {
            final String code => code,
            _ => 'unknown',
          },
    ];
  }

  @override
  String toString() => 'NextDnsClient($baseUrl)'; // never print the key
}
