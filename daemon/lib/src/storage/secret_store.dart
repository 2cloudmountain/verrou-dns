import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Where the NextDNS API key is kept (PLAN §5.2, §5.3).
///
/// [FileSecretStore] in user mode (`run --dry-run`), [DpapiSecretStore] for
/// the Windows service; a root-only file comes with macOS (M6).
abstract interface class SecretStore {
  /// Short name for the status and logs.
  String get label;

  /// The stored key, or `null` before setup.
  Future<String?> readApiKey();

  Future<void> writeApiKey(String apiKey);
}

/// Plain file in the data directory. **M4 user mode only**: the key is
/// protected by the user's own file permissions, nothing more.
final class FileSecretStore implements SecretStore {
  FileSecretStore(this.file);

  final File file;

  @override
  String get label => 'fichier (mode utilisateur M4)';

  @override
  Future<String?> readApiKey() async {
    if (!file.existsSync()) return null;
    final key = (await file.readAsString()).trim();
    return key.isEmpty ? null : key;
  }

  @override
  Future<void> writeApiKey(String apiKey) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(apiKey.trim(), flush: true);
    await temp.rename(file.path);
  }

  @override
  String toString() => 'FileSecretStore(${file.path})';
}

/// In-memory store, for tests.
final class MemorySecretStore implements SecretStore {
  MemorySecretStore([this.apiKey]);

  String? apiKey;

  @override
  String get label => 'mémoire';

  @override
  Future<String?> readApiKey() async => apiKey;

  @override
  Future<void> writeApiKey(String apiKey) async => this.apiKey = apiKey;
}

/// Encrypts and decrypts with machine DPAPI (injectable for tests on other
/// platforms).
abstract interface class SecretCipher {
  Uint8List protect(Uint8List data);
  Uint8List unprotect(Uint8List blob);
}

/// The key encrypted with machine DPAPI (Windows service, decision 007): the
/// real protection is the SYSTEM-only ACL of the data folder; DPAPI keeps
/// the key out of plain text (backups, copies of the folder).
final class DpapiSecretStore implements SecretStore {
  DpapiSecretStore(this.file, this.cipher);

  final File file;
  final SecretCipher cipher;

  @override
  String get label => 'DPAPI machine';

  @override
  Future<String?> readApiKey() async {
    if (!file.existsSync()) return null;
    final key = utf8.decode(cipher.unprotect(await file.readAsBytes())).trim();
    return key.isEmpty ? null : key;
  }

  @override
  Future<void> writeApiKey(String apiKey) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    final plain = Uint8List.fromList(utf8.encode(apiKey.trim()));
    try {
      await temp.writeAsBytes(cipher.protect(plain), flush: true);
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
    await temp.rename(file.path);
  }

  @override
  String toString() => 'DpapiSecretStore(${file.path})';
}
