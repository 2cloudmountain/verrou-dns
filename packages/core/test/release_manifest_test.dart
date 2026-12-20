import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

void main() {
  const validHash =
      '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

  ReleaseManifest validManifest() => const ReleaseManifest(
    version: ReleaseVersion(1, 0, 3, 7),
    buildMode: 'final',
    platform: 'windows-x64',
    stateSchemaReads: [1],
    stateSchemaWrites: 1,
    apiVersion: 1,
    files: {'verroudns.exe': validHash},
  );

  List<int> encodeJson(JsonMap json) => utf8.encode(jsonEncode(json));

  group('ReleaseVersion', () {
    test('parses a valid version and build', () {
      final parsed = ReleaseVersion.parse('1.2.3', 4);

      expect(parsed.major, 1);
      expect(parsed.minor, 2);
      expect(parsed.patch, 3);
      expect(parsed.build, 4);
      expect(parsed.version, '1.2.3');
    });

    test('rejects malformed versions and negative builds', () {
      const invalidCases = <(String, int)>[
        ('1.2', 0),
        ('1.2.3.4', 0),
        ('a.b.c', 0),
        ('1.2.-3', 0),
        ('1.2.3', -1),
        ('1.2.3 ', 0),
      ];

      for (final (version, build) in invalidCases) {
        expect(
          () => ReleaseVersion.parse(version, build),
          throwsA(isA<FormatException>()),
          reason: 'Expected "$version+$build" to be rejected',
        );
      }
    });

    test('orders versions by major, minor, patch, then build', () {
      const ordered = [
        ReleaseVersion(1, 0, 3, 7),
        ReleaseVersion(1, 0, 3, 8),
        ReleaseVersion(1, 0, 4, 1),
        ReleaseVersion(1, 1, 0, 0),
        ReleaseVersion(2, 0, 0, 0),
      ];

      for (var i = 0; i < ordered.length; i++) {
        expect(ordered[i].compareTo(ordered[i]), 0);
        expect(ordered[i] > ordered[i], isFalse);
        for (var j = i + 1; j < ordered.length; j++) {
          expect(ordered[i].compareTo(ordered[j]), lessThan(0));
          expect(ordered[j].compareTo(ordered[i]), greaterThan(0));
          expect(ordered[j] > ordered[i], isTrue);
          expect(ordered[i] > ordered[j], isFalse);
        }
      }
    });

    test('compares equal versions by value and hashCode', () {
      const a = ReleaseVersion(1, 0, 3, 7);
      final b = ReleaseVersion.parse('1.0.3', 7);
      const different = ReleaseVersion(1, 0, 3, 8);

      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
      expect(a, isNot(equals(different)));
    });

    test('formats toString as major.minor.patch+build', () {
      expect(const ReleaseVersion(1, 0, 3, 7).toString(), '1.0.3+7');
    });

    test('round-trips through toJson and fromJson', () {
      const original = ReleaseVersion(1, 0, 3, 7);
      final decoded = ReleaseVersion.fromJson(original.toJson());

      expect(decoded, equals(original));
    });
  });

  group('ReleaseManifest', () {
    test('round-trips through encode and parse with every field equal', () {
      final original = validManifest();
      final bytes = original.encode();
      final parsed = ReleaseManifest.parse(bytes);

      expect(parsed.version, equals(original.version));
      expect(parsed.buildMode, equals(original.buildMode));
      expect(parsed.platform, equals(original.platform));
      expect(parsed.stateSchemaReads, equals(original.stateSchemaReads));
      expect(parsed.stateSchemaWrites, equals(original.stateSchemaWrites));
      expect(parsed.apiVersion, equals(original.apiVersion));
      expect(parsed.files, equals(original.files));
    });

    test('rejects an unexpected product', () {
      final json = validManifest().toJson()..['product'] = 'other';

      expect(
        () => ReleaseManifest.parse(encodeJson(json)),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects an unknown buildMode', () {
      final json = validManifest().toJson()..['buildMode'] = 'beta';

      expect(
        () => ReleaseManifest.parse(encodeJson(json)),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects an unsupported schemaVersion', () {
      final json = validManifest().toJson()..['schemaVersion'] = 2;

      expect(
        () => ReleaseManifest.parse(encodeJson(json)),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects an empty files map', () {
      final json = validManifest().toJson()..['files'] = <String, Object?>{};

      expect(
        () => ReleaseManifest.parse(encodeJson(json)),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects unsafe file names in files', () {
      final badNames = [
        'bin/verroudns.exe',
        r'bin\verroudns.exe',
        '..',
        '.hidden',
        'a' * 101,
      ];

      for (final name in badNames) {
        final json = validManifest().toJson()..['files'] = {name: validHash};

        expect(
          () => ReleaseManifest.parse(encodeJson(json)),
          throwsA(isA<FormatException>()),
          reason: 'Expected file name "$name" to be rejected',
        );
      }
    });

    test('rejects invalid SHA-256 hashes in files', () {
      final badHashes = [
        validHash.toUpperCase(),
        validHash.substring(0, 63),
        '${validHash.substring(0, 63)}g',
      ];

      for (final hash in badHashes) {
        final json = validManifest().toJson()
          ..['files'] = {'verroudns.exe': hash};

        expect(
          () => ReleaseManifest.parse(encodeJson(json)),
          throwsA(isA<FormatException>()),
          reason: 'Expected hash "$hash" to be rejected',
        );
      }
    });

    test('rejects input that is not JSON', () {
      expect(
        () => ReleaseManifest.parse(utf8.encode('not json at all')),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('isSafeReleaseFileName', () {
    test('accepts plain release file names', () {
      for (final name in ['verroudns.exe', 'WinSW-x64.exe', 'verroudns']) {
        expect(isSafeReleaseFileName(name), isTrue, reason: name);
      }
    });

    test('rejects empty names, paths, leading dots and double dots', () {
      for (final name in ['', '../x', 'a/b', r'a\b', '.x', 'a..b']) {
        expect(isSafeReleaseFileName(name), isFalse, reason: name);
      }
    });
  });

  group('signatures', () {
    test('verifies a valid Ed25519 signature over manifest bytes', () async {
      final bytes = validManifest().encode();
      final kp = await Ed25519().newKeyPair();
      final pub = (await kp.extractPublicKey()).bytes;
      final sig = (await Ed25519().sign(bytes, keyPair: kp)).bytes;

      expect(await verifyReleaseSignature(bytes, sig, [pub]), isTrue);
    });

    test('rejects modified manifest bytes', () async {
      final bytes = validManifest().encode();
      final kp = await Ed25519().newKeyPair();
      final pub = (await kp.extractPublicKey()).bytes;
      final sig = (await Ed25519().sign(bytes, keyPair: kp)).bytes;

      final modified = List<int>.of(bytes);
      modified[0] ^= 0xff;

      expect(await verifyReleaseSignature(modified, sig, [pub]), isFalse);
    });

    test('rejects a modified signature', () async {
      final bytes = validManifest().encode();
      final kp = await Ed25519().newKeyPair();
      final pub = (await kp.extractPublicKey()).bytes;
      final sig = (await Ed25519().sign(bytes, keyPair: kp)).bytes;

      final modifiedSig = List<int>.of(sig);
      modifiedSig[0] ^= 0xff;

      expect(await verifyReleaseSignature(bytes, modifiedSig, [pub]), isFalse);
    });

    test('rejects a signature checked against another key pair', () async {
      final bytes = validManifest().encode();
      final kp = await Ed25519().newKeyPair();
      final sig = (await Ed25519().sign(bytes, keyPair: kp)).bytes;
      final otherKp = await Ed25519().newKeyPair();
      final otherPub = (await otherKp.extractPublicKey()).bytes;

      expect(await verifyReleaseSignature(bytes, sig, [otherPub]), isFalse);
    });

    test('rejects when the key list is empty', () async {
      final bytes = validManifest().encode();
      final kp = await Ed25519().newKeyPair();
      final sig = (await Ed25519().sign(bytes, keyPair: kp)).bytes;

      expect(
        await verifyReleaseSignature(bytes, sig, const <List<int>>[]),
        isFalse,
      );
    });

    test('rejects a 63-byte signature', () async {
      final bytes = validManifest().encode();
      final kp = await Ed25519().newKeyPair();
      final pub = (await kp.extractPublicKey()).bytes;
      final sig = (await Ed25519().sign(bytes, keyPair: kp)).bytes;

      expect(
        await verifyReleaseSignature(bytes, sig.sublist(0, 63), [pub]),
        isFalse,
      );
    });

    test('succeeds when the matching key follows a non-matching key', () async {
      final bytes = validManifest().encode();
      final kp = await Ed25519().newKeyPair();
      final pub = (await kp.extractPublicKey()).bytes;
      final sig = (await Ed25519().sign(bytes, keyPair: kp)).bytes;
      final otherKp = await Ed25519().newKeyPair();
      final otherPub = (await otherKp.extractPublicKey()).bytes;

      expect(await verifyReleaseSignature(bytes, sig, [otherPub, pub]), isTrue);
    });

    test('skips keys of wrong length without throwing', () async {
      final bytes = validManifest().encode();
      final kp = await Ed25519().newKeyPair();
      final pub = (await kp.extractPublicKey()).bytes;
      final sig = (await Ed25519().sign(bytes, keyPair: kp)).bytes;
      final shortKey = List<int>.filled(31, 0);

      expect(await verifyReleaseSignature(bytes, sig, [shortKey]), isFalse);
      expect(await verifyReleaseSignature(bytes, sig, [shortKey, pub]), isTrue);
    });

    test('decodes a valid 64-byte base64 signature and trims whitespace', () {
      final raw = List<int>.generate(64, (i) => i);
      final encoded = '  ${base64Encode(raw)}\n ';

      expect(decodeReleaseSignature(encoded), equals(raw));
    });

    test('returns null for a 63-byte base64 signature or invalid base64', () {
      final shortBase64 = base64Encode(List<int>.filled(63, 1));

      expect(decodeReleaseSignature(shortBase64), isNull);
      expect(decodeReleaseSignature('not base64!!'), isNull);
    });

    test("exposes one 32-byte dev key and the owner's final key", () {
      expect(kDevReleasePublicKeys, hasLength(1));
      expect(kDevReleasePublicKeys.single, hasLength(32));
      expect(kFinalReleasePublicKeys, hasLength(1));
      expect(kFinalReleasePublicKeys.single, hasLength(32));
      expect(
        kFinalReleasePublicKeys.single,
        isNot(kDevReleasePublicKeys.single),
        reason: 'a final engine never trusts the development key',
      );
    });
  });
}
