import 'dart:io';
import 'dart:math';

/// Bearer token of the local API (PLAN §6): 32 random bytes in hex.
///
/// Created at the first start when missing (decision 006). From M5 it is
/// regenerated at each installation.
String loadOrCreateClientToken(File file, Random random) {
  final existing = readClientToken(file);
  if (existing != null) return existing;
  final token = [
    for (var i = 0; i < 32; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(token, flush: true);
  return token;
}

/// The token stored in [file], or `null` when missing or empty.
String? readClientToken(File file) {
  if (!file.existsSync()) return null;
  final String token;
  try {
    token = file.readAsStringSync().trim();
  } on FileSystemException {
    // Not readable by this user (the admin token without sudo).
    return null;
  }
  return token.isEmpty ? null : token;
}

/// Compares two tokens in constant time (for equal lengths).
bool tokensEqual(String a, String b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return diff == 0;
}
