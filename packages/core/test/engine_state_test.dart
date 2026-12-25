import 'dart:convert';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  Block block(String id, {Lock? lock}) => Block(
    id: id,
    name: 'Bloc $id',
    domains: const ['example.com'],
    schedule: weekly([(Weekday.friday, '20:00', '02:00')]),
    enabled: true,
    lock: lock,
  );

  final state = EngineState(
    blocks: [
      block('a'),
      block(
        'b',
        lock: Lock(
          timeZone: frozenUtc,
          until: monday(12, 0, 3),
          exitPolicy: ExitPolicy(randomTextLength: 200),
        ),
      ),
    ],
    lastKnownTrustedTime: monday(9),
  );

  group('EngineState', () {
    test('round-trips through its encoded form', () {
      final decoded = EngineState.parse(state.encode());
      expect(decoded.blocks, state.blocks);
      expect(decoded.lastKnownTrustedTime, monday(9));
      expect(decoded.encode(), state.encode());
    });

    test('writes its schema version', () {
      expect(state.toJson()['schemaVersion'], EngineState.schemaVersion);
    });

    test('initial state is empty', () {
      final initial = EngineState.initial();
      expect(initial.blocks, isEmpty);
      expect(initial.lastKnownTrustedTime, isNull);
      expect(EngineState.parse(initial.encode()).blocks, isEmpty);
    });

    test('finds blocks by id', () {
      expect(state.blockById('b')!.isLocked, isTrue);
      expect(state.blockById('zzz'), isNull);
    });

    test('rejects duplicate block ids', () {
      expect(
        () => EngineState(blocks: [block('a'), block('a')]),
        throwsA(
          isA<RuleViolationException>().having((e) => e.codes, 'codes', [
            ErrorCodes.duplicateBlockId,
          ]),
        ),
      );
    });

    test('refuses a missing or future schema version', () {
      final json = state.toJson();
      expect(
        () => EngineState.fromJson({...json}..remove('schemaVersion')),
        throwsFormatException,
      );
      expect(
        () => EngineState.fromJson({...json, 'schemaVersion': 3}),
        throwsFormatException,
      );
      expect(
        () => EngineState.fromJson({...json, 'schemaVersion': 0}),
        throwsFormatException,
      );
    });

    test('refuses malformed documents', () {
      expect(() => EngineState.parse('[]'), throwsFormatException);
      expect(() => EngineState.parse('{not json'), throwsFormatException);
      expect(
        () => EngineState.parse(
          jsonEncode({'schemaVersion': 1, 'blocks': 'none'}),
        ),
        throwsFormatException,
      );
    });

    test('refuses a lock whose exit policy has an unknown field', () {
      // Decision 015: unreadable state, so the engine enters the degraded
      // mode instead of reading an easier exit.
      final json = jsonDecode(state.encode()) as Map<String, Object?>;
      final locked = (json['blocks']! as List<Object?>)[1]! as Map;
      ((locked['lock']! as Map)['exitPolicy']! as Map)['cooldownSeconds'] =
          86400;
      expect(() => EngineState.parse(jsonEncode(json)), throwsFormatException);
    });

    test('stores the NextDNS profile id, optional for older files', () {
      final json = jsonDecode(state.encode()) as Map<String, Object?>;
      json['nextDnsProfileId'] = 'abc123';
      final withId = EngineState.parse(jsonEncode(json));
      // Kept by every write until the update is confirmed (decision 024, D9).
      final saved = withId.copyWith(blocks: withId.blocks).encode();
      expect(EngineState.parse(saved).nextDnsProfileId, 'abc123');
      expect(
        withId.copyWith(clearNextDnsProfile: true).nextDnsProfileId,
        isNull,
      );
      expect(EngineState.parse(state.encode()).nextDnsProfileId, isNull);
      expect(
        EngineState.parse(
          jsonEncode({'schemaVersion': 1, 'blocks': <Object?>[]}),
        ).nextDnsProfileId,
        isNull,
      );
    });

    test('refuses an invalid NextDNS profile id', () {
      // Regression (robustness tests, 2026-12-13): such an id was accepted,
      // then the daemon failed at start when building the DoH address,
      // instead of using a backup or the degraded mode.
      for (final id in ['', 'ABC123', 'abc/../x', 'abc 123', 'a' * 33]) {
        expect(
          () => EngineState.parse(
            jsonEncode({
              'schemaVersion': 1,
              'blocks': <Object?>[],
              'nextDnsProfileId': id,
            }),
          ),
          throwsFormatException,
          reason: id,
        );
      }
    });

    test('lastKnownTrustedTime is optional', () {
      final decoded = EngineState.parse(
        jsonEncode({'schemaVersion': 1, 'blocks': <Object?>[]}),
      );
      expect(decoded.lastKnownTrustedTime, isNull);
    });
  });
}
