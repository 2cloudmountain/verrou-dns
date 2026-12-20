// Writes sample challenge images to check their readability (spike S7).
// No system change, no network.
//
//   dart run daemon/tool/challenge_image_preview.dart [output-dir]
//
// The sample texts are printed so the owner can compare with the image.
// Dev tool only: the daemon itself never prints a challenge text.
import 'dart:io';
import 'dart:math';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

void main(List<String> args) {
  final dir = Directory(args.isEmpty ? 'build/challenge-preview' : args.first)
    ..createSync(recursive: true);
  final random = Random.secure();
  final renderer = ChallengeImageRenderer(random: random);
  for (final length in [20, 200, 500]) {
    final text = generateChallengeText(length, random);
    final file = File('${dir.path}/challenge-$length.png');
    final sw = Stopwatch()..start();
    final png = renderer.renderPng(text);
    sw.stop();
    file.writeAsBytesSync(png);
    stdout
      ..writeln(
        '${file.path} (${png.length ~/ 1024} Kio, '
        '${sw.elapsedMilliseconds} ms)',
      )
      ..writeln('  texte : ${groupForDisplay(text)}');
  }
}
