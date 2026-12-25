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

    final templates = {
      for (final f in files)
        if (BlockTemplate.parse(f.readAsStringSync()) case final t) t.id: t,
    };
    Set<String> ids(TemplateKind kind) => {
      for (final t in templates.values)
        if (t.kind == kind) t.id,
    };

    test('contains the five services and the seven categories', () {
      expect(ids(TemplateKind.service), {
        'youtube', 'reddit', 'x', 'instagram', 'tiktok', //
      });
      expect(ids(TemplateKind.category), {
        'social', 'video', 'games', 'news', 'shopping', 'gambling', //
        'dating',
      });
    });

    test('no template blocks a vital domain or a messaging app', () {
      const others = {
        'aws.amazon.com', 'login.microsoftonline.com', 'fbcdn.net', //
        'whatsapp.com', 'whatsapp.net', 'messenger.com', 'telegram.org',
        'discord.com', 'signal.org', 'linkedin.com',
      };
      for (final t in templates.values) {
        for (final vital in {...kBypassListExceptions, ...others}) {
          expect(
            t.domains.where((d) => Domains.covers(d, vital)),
            isEmpty,
            reason: '${t.id} blocks $vital',
          );
        }
      }
    });

    test('a category contains the services of its theme', () {
      for (final id in ['instagram', 'reddit', 'tiktok', 'x']) {
        expect(
          templates['social']!.domains,
          containsAll(templates[id]!.domains),
        );
      }
      expect(
        templates['video']!.domains,
        containsAll(templates['youtube']!.domains),
      );
    });

    test('all templates together stay far below the 5,000 domains', () {
      final all = {for (final t in templates.values) ...t.domains};
      expect(all.length, lessThan(1000));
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

    test('kind round-trips, and a missing or unknown one is a service', () {
      final json = BlockTemplate(
        id: 'demo',
        name: 'Démo',
        domains: const ['a.com'],
        kind: TemplateKind.category,
      ).toJson();
      expect(BlockTemplate.fromJson(json).kind, TemplateKind.category);
      expect(
        BlockTemplate.fromJson({...json}..remove('kind')).kind,
        TemplateKind.service,
      );
      expect(
        BlockTemplate.fromJson({...json, 'kind': 'later'}).kind,
        TemplateKind.service,
      );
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
