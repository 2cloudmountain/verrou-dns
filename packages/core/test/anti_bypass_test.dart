import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// Relative to `packages/core` (the test directory).
final _file = File('../../assets/anti_bypass.json');

void main() {
  test('assets/anti_bypass.json contains the PLAN §4.4 domains', () {
    final list = AntiBypassList.parse(_file.readAsStringSync());
    expect(
      list.domains,
      containsAll([
        'mask.icloud.com',
        'mask-h2.icloud.com',
        'use-application-dns.net',
      ]),
    );
  });

  test('assets/anti_bypass.json is written sorted and normalized', () {
    final source = _file.readAsStringSync();
    final raw = (jsonDecode(source) as Map<String, Object?>)['domains'];
    expect(raw, AntiBypassList.parse(source).domains.toList());
  });

  test('rejects an unknown schema version and an invalid domain', () {
    expect(
      () => AntiBypassList.parse('{"schemaVersion": 99, "domains": []}'),
      throwsA(anything),
    );
    expect(
      () => AntiBypassList.parse(
        '{"schemaVersion": 1, "domains": ["https://x.com/"]}',
      ),
      throwsA(isA<RuleViolationException>()),
    );
  });
}
