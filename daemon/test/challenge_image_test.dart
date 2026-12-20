import 'dart:math';

import 'package:image/image.dart' as img;
import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

void main() {
  ChallengeImageRenderer renderer([int seed = 1]) =>
      ChallengeImageRenderer(random: Random(seed));

  test('produces a valid PNG', () {
    final png = renderer().renderPng(generateChallengeText(20, Random(2)));
    final decoded = img.decodePng(png);
    expect(decoded, isNotNull);
    expect(decoded!.width, greaterThan(100));
  });

  test('the image grows with the text length (500 characters fit)', () {
    final short = renderer().render(generateChallengeText(20, Random(3)));
    final long = renderer().render(generateChallengeText(500, Random(3)));
    expect(long.width, short.width, reason: 'fixed number of groups per line');
    expect(long.height, greaterThan(short.height * 5));
    expect(long.height, lessThan(1200), reason: 'stays on one screen');
  });

  test('every challenge character can be drawn', () {
    expect(
      () => renderer().render(ChallengeAlphabet.characters),
      returnsNormally,
    );
  });

  test('two renderings of the same text differ (random noise)', () {
    final text = generateChallengeText(30, Random(4));
    final a = renderer(7).renderPng(text);
    final b = renderer(8).renderPng(text);
    expect(a, isNot(equals(b)));
  });

  test('rejects an empty text and characters without a glyph', () {
    expect(() => renderer().render(''), throwsArgumentError);
    expect(() => renderer().render('abc€'), throwsArgumentError);
  });

  test('the PNG does not carry the text as metadata', () {
    final text = generateChallengeText(40, Random(5));
    final png = renderer().renderPng(text);
    final asLatin1 = String.fromCharCodes(png);
    expect(asLatin1.contains(text.substring(0, 10)), isFalse);
  });
}
