@TestOn('windows')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/storage/secret_store.dart';
import 'package:verroudns_daemon/src/system/windows/dpapi.dart';

/// Machine-level DPAPI in user mode: in-memory encryption only, nothing is
/// changed on the system and no admin right is needed.
void main() {
  final dpapi = MachineDpapi();

  test('round-trips a secret', () {
    final secret = Uint8List.fromList(utf8.encode('fake-api-key-0123'));

    final blob = dpapi.protect(secret);

    expect(blob, isNot(containsAllInOrder(secret)));
    expect(blob.length, greaterThan(secret.length));
    expect(utf8.decode(dpapi.unprotect(blob)), 'fake-api-key-0123');
  });

  test('two encryptions of the same secret differ', () {
    final secret = Uint8List.fromList(utf8.encode('same'));

    expect(dpapi.protect(secret), isNot(dpapi.protect(secret)));
  });

  test('a corrupted blob is refused', () {
    final blob = dpapi.protect(Uint8List.fromList(utf8.encode('x')));
    blob[blob.length - 1] ^= 0xff;

    expect(() => dpapi.unprotect(blob), throwsA(isA<DpapiException>()));
  });

  test('an empty secret round-trips', () {
    expect(dpapi.unprotect(dpapi.protect(Uint8List(0))), isEmpty);
  });

  test('DpapiSecretStore round-trips through a file', () async {
    final dir = await Directory.systemTemp.createTemp('verroudns_dpapi_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}${Platform.pathSeparator}api_key.dpapi');
    final store = DpapiSecretStore(file, dpapi);

    await store.writeApiKey('fake-api-key-0123');

    expect(await store.readApiKey(), 'fake-api-key-0123');
    expect(
      utf8.decode(file.readAsBytesSync(), allowMalformed: true),
      isNot(contains('fake-api-key')),
    );
  });
}
