import 'dart:convert';

import 'package:test/test.dart';
import 'package:verroudns_core/src/json.dart';

void main() {
  group('a value of the wrong type', () {
    // Printing such a value overflows the stack (fuzzer, 2026-12-24).
    final deep = jsonDecode('${'[' * 200000}${']' * 200000}') as Object?;

    test('is a FormatException even when nested very deep', () {
      expect(() => asJsonMap(deep, 'x'), throwsFormatException);
      expect(() => readField<String>({'k': deep}, 'k'), throwsFormatException);
      expect(
        () => readList<String>({
          'k': [deep],
        }, 'k'),
        throwsFormatException,
      );
      expect(() => asJsonList({'k': deep}, 'x'), throwsFormatException);
    });

    test('is described by its type, never quoted', () {
      expect(
        () => readField<int>(const {'k': 'secret'}, 'k'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('"k"'),
              contains('a string'),
              isNot(contains('secret')),
            ),
          ),
        ),
      );
    });
  });
}
