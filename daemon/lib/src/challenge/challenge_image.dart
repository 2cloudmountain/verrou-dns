import 'dart:math';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:verroudns_core/verroudns_core.dart';

/// Renders a challenge text as a noisy PNG (PLAN §3.4.1, spike S7, decision
/// 005). The text never leaves the daemon in clear: only this image does.
///
/// Layout: groups of 5 characters ([groupForDisplay]), [groupsPerLine] groups
/// per line. Each character gets a small random offset and a dark color;
/// then light lines and speckles are added, and rows are shifted by a gentle
/// sine wave. The noise is kept light: the owner must read 500 characters.
final class ChallengeImageRenderer {
  ChallengeImageRenderer({
    required this._random,
    this.groupsPerLine = kChallengeGroupsPerLine,
  });

  final Random _random;

  /// Number of 5-character groups per line.
  final int groupsPerLine;

  static const int _margin = 24;
  static const int _groupGap = 22;
  static const int _charSpacing = 3;
  static const int _lineSpacing = 18;
  // Kept small: a larger vertical offset makes c/C, s/S, v/V... ambiguous
  // (the challenge is case-sensitive).
  static const int _jitterX = 2;
  static const int _jitterY = 1;

  /// Renders [text] (already validated: ASCII challenge characters only).
  Uint8List renderPng(String text) => img.encodePng(render(text));

  /// Renders [text] as an image (exposed for tests).
  img.Image render(String text) {
    if (text.isEmpty) throw ArgumentError.value(text, 'text', 'is empty');
    final font = img.arial24;
    final groups = groupForDisplay(text).split(' ');
    final lines = <List<String>>[
      for (var i = 0; i < groups.length; i += groupsPerLine)
        groups.sublist(i, min(i + groupsPerLine, groups.length)),
    ];

    final advance = _maxAdvance(font) + _charSpacing;
    final groupWidth = 5 * advance;
    final width =
        2 * _margin +
        groupsPerLine * groupWidth +
        (groupsPerLine - 1) * _groupGap;
    final lineHeight = font.lineHeight + _lineSpacing;
    final height = 2 * _margin + lines.length * lineHeight;

    final image = img.Image(width: width, height: height)
      ..clear(img.ColorRgb8(250, 248, 240));

    // Background lines first, so the text stays on top of most of them.
    // Noise lowered after the owner's M3 check ("un peu trop fort").
    _noiseLines(image, count: lines.length * 2, light: true);

    for (var row = 0; row < lines.length; row++) {
      var x = _margin;
      final y = _margin + row * lineHeight;
      for (final group in lines[row]) {
        for (final unit in group.codeUnits) {
          final glyph = font.characters[unit];
          if (glyph == null) {
            throw ArgumentError.value(text, 'text', 'unsupported character');
          }
          // Center the glyph in a fixed-width cell (monospace layout makes
          // the groups line up and keeps every character readable).
          final cellX = x + (advance - glyph.xAdvance) ~/ 2;
          img.drawChar(
            image,
            String.fromCharCode(unit),
            font: font,
            x: cellX + glyph.xOffset + _offset(_jitterX),
            y: y + glyph.yOffset + _offset(_jitterY),
            color: _inkColor(),
          );
          x += advance;
        }
        x += _groupGap;
      }
    }

    // A few lines over the text, thin and lighter than the ink.
    _noiseLines(image, count: (lines.length + 1) ~/ 2, light: false);
    _speckles(image, density: 0.005);
    return _wave(image);
  }

  int _maxAdvance(img.BitmapFont font) => ChallengeAlphabet.characters.codeUnits
      .map((c) => font.characters[c]?.xAdvance ?? 0)
      .reduce(max);

  int _offset(int jitter) => _random.nextInt(2 * jitter + 1) - jitter;

  img.Color _inkColor() => img.ColorRgb8(
    _random.nextInt(60),
    _random.nextInt(60),
    40 + _random.nextInt(80),
  );

  void _noiseLines(img.Image image, {required int count, required bool light}) {
    for (var i = 0; i < count; i++) {
      final shade = light
          ? 185 + _random.nextInt(45)
          : 150 + _random.nextInt(50);
      img.drawLine(
        image,
        x1: _random.nextInt(image.width),
        y1: _random.nextInt(image.height),
        x2: _random.nextInt(image.width),
        y2: _random.nextInt(image.height),
        color: img.ColorRgb8(shade, shade, shade + _random.nextInt(25)),
        antialias: true,
      );
    }
  }

  void _speckles(img.Image image, {required double density}) {
    final count = (image.width * image.height * density).round();
    for (var i = 0; i < count; i++) {
      final shade = 140 + _random.nextInt(90);
      image.setPixelRgb(
        _random.nextInt(image.width),
        _random.nextInt(image.height),
        shade,
        shade,
        shade,
      );
    }
  }

  /// Shifts each row horizontally by a gentle sine wave (light distortion).
  img.Image _wave(img.Image src) {
    final out = img.Image(width: src.width, height: src.height);
    final amplitude = 1 + _random.nextDouble() * 0.8;
    final period = 25 + _random.nextDouble() * 20;
    final phase = _random.nextDouble() * 2 * pi;
    for (var y = 0; y < src.height; y++) {
      final dx = (amplitude * sin(y / period + phase)).round();
      for (var x = 0; x < src.width; x++) {
        final sx = (x + dx).clamp(0, src.width - 1);
        out.setPixel(x, y, src.getPixel(sx, y));
      }
    }
    return out;
  }
}
