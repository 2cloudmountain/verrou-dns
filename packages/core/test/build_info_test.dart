import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

void main() {
  group('build info', () {
    test('kVerrouVersion matches the core pubspec version', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final match = RegExp(
        r'^version:\s*(\S+)\s*$',
        multiLine: true,
      ).firstMatch(pubspec);

      expect(match, isNotNull, reason: 'core pubspec has no version field');
      expect(kVerrouVersion, match!.group(1));
    });

    test('kBuildModeLabel reflects kVerrouDev', () {
      expect(kBuildModeLabel, kVerrouDev ? 'dev' : 'final');
    });
  });
}
