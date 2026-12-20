import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// Repository templates, relative to `packages/core` (the test directory).
final _templatesDir = Directory('../../assets/templates');

void main() {
  group('assets/templates', () {
    final files =
        _templatesDir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.json'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));

    test('contains the five V1 templates', () {
      final ids = {
        for (final f in files) BlockTemplate.parse(f.readAsStringSync()).id,
      };
      expect(ids, {'youtube', 'reddit', 'x', 'instagram', 'tiktok'});
    });

    for (final file in files) {
      final name = file.uri.pathSegments.last;
      test('$name is valid, named after its id and already normalized', () {
        final source = file.readAsStringSync();
        final template = BlockTemplate.parse(source);
        expect('${template.id}.json', name);
        expect(template.name, isNotEmpty);
        expect(template.description, isNotEmpty);
        // Written sorted and normalized, so the file is the canonical form.
        final raw = (jsonDecode(source) as Map<String, Object?>)['domains'];
        expect(raw, template.domains.toList());
      });
    }

    test('the YouTube template covers the domains used by yt-dlp', () {
      final youtube = BlockTemplate.parse(
        File('${_templatesDir.path}/youtube.json').readAsStringSync(),
      );
      for (final host in [
        'www.youtube.com',
        'rr1---sn-abcd1234.googlevideo.com',
        'i.ytimg.com',
        'youtubei.googleapis.com',
      ]) {
        expect(
          youtube.domains.any((d) => Domains.covers(d, host)),
          isTrue,
          reason: host,
        );
      }
    });
  });

  group('BlockTemplate', () {
    test('creates a block with its name and domains', () {
      final template = BlockTemplate(
        id: 'demo',
        name: 'Démo',
        domains: const ['B.com', 'a.com'],
      );
      final block = template.toBlock(blockId: 'b1');
      expect(block.name, 'Démo');
      expect(block.domains.toList(), ['a.com', 'b.com']);
      expect(block.schedule, const AlwaysSchedule());
      expect(block.enabled, isTrue);
      expect(block.isLocked, isFalse);
    });

    test('rejects a template without domains or with a bad version', () {
      expect(
        () => BlockTemplate(id: 'e', name: 'E', domains: const []),
        throwsFormatException,
      );
      expect(
        () => BlockTemplate.fromJson({
          'schemaVersion': 2,
          'id': 'e',
          'name': 'E',
          'domains': ['a.com'],
        }),
        throwsFormatException,
      );
      expect(
        () => BlockTemplate.fromJson({
          'id': 'e',
          'name': 'E',
          'domains': ['a.com'],
        }),
        throwsFormatException,
      );
    });
  });
}
