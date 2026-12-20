import 'dart:convert';

import 'package:verroudns_core/verroudns_core.dart';

/// In-memory NextDNS API following docs/decisions/003-api-nextdns.md.
final class FakeNextDnsServer implements HttpTransport {
  FakeNextDnsServer({this.apiKey = 'test-key'});

  final String apiKey;
  final Map<String, FakeProfile> profiles = {};
  final List<HttpCall> calls = [];

  /// Returns a reply (or throws) instead of the normal handling when it
  /// returns non-null. Called for every request.
  HttpReply? Function(HttpCall call)? interceptor;

  DateTime serverTime = DateTime.utc(2026, 12, 7, 10);
  int _nextId = 1;

  /// Requests that change something.
  List<HttpCall> get writes => [
    for (final c in calls)
      if (c.method != 'GET') c,
  ];

  FakeProfile addProfile(String name, {String role = 'owner'}) {
    final profile = FakeProfile('p${_nextId++}', name, role: role);
    profiles[profile.id] = profile;
    return profile;
  }

  @override
  Future<HttpReply> send(HttpCall call) async {
    calls.add(call);
    final intercepted = interceptor?.call(call);
    if (intercepted != null) return intercepted;

    if (!(call.headers['User-Agent'] ?? '').startsWith('VerrouDNS/')) {
      // What Cloudflare answers to some default user agents.
      return HttpReply(statusCode: 403, body: 'error code: 1010');
    }
    if (call.headers['X-Api-Key'] != apiKey) {
      return _error(403, 'authRequired');
    }
    final body = call.body == null ? null : jsonDecode(call.body!);
    final s = call.url.pathSegments;
    final m = call.method;

    if (s.length == 1 && s[0] == 'profiles') {
      if (m == 'GET') {
        return _ok([for (final p in profiles.values) p.summaryJson()]);
      }
      if (m == 'POST') return _create(body! as JsonMap);
    }
    if (s.length < 2 || s[0] != 'profiles') return _error(404, 'notFound');
    final profile = profiles[s[1]];
    if (profile == null) return _error(404, 'notFound');

    if (s.length == 2) {
      if (m == 'GET') return _ok(profile.fullJson());
      if (m == 'DELETE') {
        profiles.remove(profile.id);
        return _noContent();
      }
    }
    if (m != 'GET' && profile.role == 'viewer') {
      return _error(403, 'insufficientRole');
    }

    if (s.length >= 3 && (s[2] == 'denylist' || s[2] == 'allowlist')) {
      final list = s[2] == 'denylist' ? profile.denylist : profile.allowlist;
      if (s.length == 3) {
        switch (m) {
          case 'GET':
            return _ok([for (final e in list) e.toJson()]);
          case 'POST':
            final entry = DomainListEntry.fromJson(body! as JsonMap);
            if (list.any((e) => e.id == entry.id)) {
              return _ok200Errors('duplicate');
            }
            list.insert(0, entry);
            return _noContent();
          case 'PUT':
            list
              ..clear()
              ..addAll([
                for (final raw in body! as List<Object?>)
                  DomainListEntry.fromJson(raw! as JsonMap),
              ]);
            return _noContent();
        }
      }
      if (s.length == 4) {
        final index = list.indexWhere((e) => e.id == s[3]);
        if (index < 0) return _error(404, 'notFound');
        switch (m) {
          case 'PATCH':
            final active = (body! as JsonMap)['active']! as bool;
            list[index] = DomainListEntry(s[3], active: active);
            return _noContent();
          case 'DELETE':
            list.removeAt(index);
            return _noContent();
        }
      }
    }

    if (s.length == 4 && s[2] == 'rewrites' && m == 'DELETE') {
      final before = profile.rewrites.length;
      profile.rewrites.removeWhere((r) => r.id == s[3]);
      return profile.rewrites.length == before
          ? _error(404, 'notFound')
          : _noContent();
    }

    if (s.length == 3 && profile.sections.containsKey(s[2])) {
      if (m == 'GET') return _ok(profile.sections[s[2]]);
      if (m == 'PATCH') {
        profile.sections[s[2]]!.addAll(body! as JsonMap);
        return _noContent();
      }
    }
    return _error(404, 'notFound');
  }

  HttpReply _create(JsonMap body) {
    final name = body['name'] as String?;
    if (profiles.values.any((p) => p.name == name)) {
      return _ok200Errors('duplicate');
    }
    final profile = addProfile(name ?? '');
    for (final raw in (body['denylist'] as List<Object?>?) ?? const []) {
      profile.denylist.add(DomainListEntry.fromJson(raw! as JsonMap));
    }
    for (final raw in (body['allowlist'] as List<Object?>?) ?? const []) {
      profile.allowlist.add(DomainListEntry.fromJson(raw! as JsonMap));
    }
    for (final MapEntry(:key, :value) in body.entries) {
      if (value is Map<String, Object?> && profile.sections.containsKey(key)) {
        profile.sections[key]!.addAll(value);
      }
    }
    return _ok(profile.summaryJson());
  }

  Map<String, String> get _headers => {
    'Content-Type': 'application/json',
    'Date': formatHttpDate(serverTime),
  };

  HttpReply _ok(Object? data) => HttpReply(
    statusCode: 200,
    headers: _headers,
    body: jsonEncode({'data': data}),
  );

  HttpReply _ok200Errors(String code) => HttpReply(
    statusCode: 200,
    headers: _headers,
    body: jsonEncode({
      'errors': [
        {'code': code},
      ],
    }),
  );

  HttpReply _noContent() => HttpReply(statusCode: 204, headers: _headers);

  HttpReply _error(int status, String code) => HttpReply(
    statusCode: status,
    headers: _headers,
    body: jsonEncode({
      'errors': [
        {'code': code},
      ],
    }),
  );
}

/// A profile stored by [FakeNextDnsServer].
final class FakeProfile {
  FakeProfile(this.id, this.name, {this.role = 'owner'});

  final String id;
  final String name;
  final String role;
  final List<DomainListEntry> denylist = [];
  final List<DomainListEntry> allowlist = [];
  final List<RewriteEntry> rewrites = [];
  final Map<String, JsonMap> sections = {
    'parentalControl': {
      'blockBypass': false,
      'safeSearch': false,
      'youtubeRestrictedMode': false,
    },
    'security': {'tunnelingEndpoints': false},
    'settings': {
      'logs': {'enabled': true},
    },
  };

  JsonMap summaryJson() => {
    'id': id,
    'fingerprint': 'fp$id',
    'role': role,
    'name': name,
  };

  JsonMap fullJson() => {
    ...summaryJson(),
    'denylist': [for (final e in denylist) e.toJson()],
    'allowlist': [for (final e in allowlist) e.toJson()],
    'rewrites': [
      for (final r in rewrites)
        {'id': r.id, 'name': r.name, 'type': 'A', 'content': '192.0.2.1'},
    ],
    ...sections,
  };
}

const _days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _monthNames = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// IMF-fixdate, as sent in HTTP `Date` headers.
String formatHttpDate(DateTime t) {
  final u = t.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${_days[u.weekday - 1]}, ${two(u.day)} ${_monthNames[u.month - 1]} '
      '${u.year} ${two(u.hour)}:${two(u.minute)}:${two(u.second)} GMT';
}
