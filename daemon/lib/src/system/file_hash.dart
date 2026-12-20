import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// SHA-256 of [file] in hex, `null` when it is missing or unreadable. The
/// guardians compare installed binaries with their spare copies with it
/// (decision 015, F14).
Future<String?> sha256Of(File file) async {
  try {
    if (!file.existsSync()) return null;
    return (await sha256.bind(file.openRead()).first).toString();
  } on Object {
    return null;
  }
}

/// Whether [file] exists and its bytes match the UTF-8 encoding of [expected].
///
/// Returns `false` when the file is missing, unreadable, or holds invalid
/// UTF-8 bytes so the guardians overwrite corrupted configs instead of
/// throwing on `readAsStringSync`.
bool fileMatchesUtf8(File file, String expected) {
  try {
    if (!file.existsSync()) return false;
    final actual = file.readAsBytesSync();
    final wanted = utf8.encode(expected);
    if (actual.length != wanted.length) return false;
    for (var i = 0; i < actual.length; i++) {
      if (actual[i] != wanted[i]) return false;
    }
    return true;
  } on Object {
    return false;
  }
}
