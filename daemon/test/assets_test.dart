import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/assets/embedded_assets.g.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

/// The daemon runs from `daemon/` in tests: assets are one level up.
String asset(String path) =>
    File('../assets/$path').readAsStringSync().replaceAll('\r\n', '\n');

void main() {
  test('the embedded anti-bypass list matches assets/ '
      '(else: dart run tool/embed_assets.dart)', () {
    expect(embeddedAntiBypass, asset('anti_bypass.json'));
  });

  test('the embedded templates match assets/templates/ '
      '(else: dart run tool/embed_assets.dart)', () {
    final files = Directory('../assets/templates')
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.json'))
        .map((f) => f.uri.pathSegments.last.replaceAll('.json', ''))
        .toSet();

    expect(embeddedTemplates.keys.toSet(), files);
    for (final name in files) {
      expect(
        embeddedTemplates[name],
        asset('templates/$name.json'),
        reason: name,
      );
    }
  });

  test('the built-in assets parse', () {
    expect(builtInAntiBypassList().domains, contains('mask.icloud.com'));
    expect(builtInTemplates().map((t) => t.id), contains('youtube'));
  });
}
