import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/system/file_hash.dart';

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('verroudns_hash_'));

  tearDown(() => dir.deleteSync(recursive: true));

  group('fileMatchesUtf8', () {
    test('returns true only when the bytes match UTF-8 exactly', () {
      final file = File('${dir.path}${Platform.pathSeparator}config.xml');
      expect(fileMatchesUtf8(file, 'hello é'), isFalse);

      file.writeAsStringSync('hello é');
      expect(fileMatchesUtf8(file, 'hello é'), isTrue);
      expect(fileMatchesUtf8(file, 'hello e'), isFalse);
    });

    test('returns false without throwing on invalid UTF-8 bytes', () {
      final file = File('${dir.path}${Platform.pathSeparator}corrupt.xml')
        ..writeAsBytesSync([0xFF, 0xFE, 0x00, 0x80]);

      expect(fileMatchesUtf8(file, '<service/>'), isFalse);
    });
  });
}
