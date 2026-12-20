import 'package:flutter_test/flutter_test.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_core/verroudns_core.dart';

void main() {
  test('unknown mode has a non-empty label and explanation', () {
    expect(modeLabel(EngineMode.unknown), isNotEmpty);
    expect(modeExplanation(EngineMode.unknown), isNotEmpty);
  });
}
