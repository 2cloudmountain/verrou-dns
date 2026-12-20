import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:meta/meta.dart';
import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/lock/lock.dart';

// Exit by a third party's password (docs/propositions/options-de-verrou.md
// §3.4). Only a salted PBKDF2-HMAC-SHA256 hash is kept; the password itself
// never reaches the state, the logs or an API answer.

/// Salted hash of an exit password.
@immutable
final class ExitPassword {
  ExitPassword._({
    required this.iterations,
    required List<int> salt,
    required List<int> hash,
  }) : salt = Uint8List.fromList(salt),
       hash = Uint8List.fromList(hash),
       redacted = false;

  /// What an API answer holds instead of the hash: the client only learns
  /// that a password is set.
  ExitPassword.redactedMarker()
    : iterations = 0,
      salt = Uint8List(0),
      hash = Uint8List(0),
      redacted = true;

  /// Reads the state form, or the API marker ([redactedJson]).
  factory ExitPassword.fromJson(JsonMap json) {
    if (json.length == 1 && json['set'] == true) {
      return ExitPassword.redactedMarker();
    }
    checkKnownFields(json, _jsonFields, 'exitPolicy.password');
    final algorithm = readField<String>(json, 'algorithm');
    if (algorithm != _algorithm) {
      throw FormatException('Unknown password algorithm "$algorithm"');
    }
    final iterations = readField<int>(json, 'iterations');
    final salt = _decode(json, 'salt');
    final hash = _decode(json, 'hash');
    if (iterations < 1 || salt.length < 16 || hash.length != _hashBytes) {
      throw const FormatException('Invalid exit password hash');
    }
    return ExitPassword._(iterations: iterations, salt: salt, hash: hash);
  }

  static const _algorithm = 'pbkdf2-hmac-sha256';
  static const _jsonFields = {'algorithm', 'iterations', 'salt', 'hash'};
  static const _hashBytes = 32;

  /// Iterations used for new hashes: a few hundred milliseconds per try in
  /// pure Dart, which also slows down guessing through the API.
  static const defaultIterations = 120000;

  /// The marker sent by the API in place of the hash.
  static const JsonMap redactedJson = {'set': true};

  final int iterations;
  final Uint8List salt;
  final Uint8List hash;

  /// A marker read from an API answer: it cannot verify anything.
  final bool redacted;

  /// Hashes [password] with a fresh random salt.
  static Future<ExitPassword> create(
    String password, {
    int iterations = defaultIterations,
    Random? random,
  }) async {
    final rng = random ?? Random.secure();
    final salt = [for (var i = 0; i < 16; i++) rng.nextInt(256)];
    return ExitPassword._(
      iterations: iterations,
      salt: salt,
      hash: await _derive(password, salt, iterations),
    );
  }

  /// Whether [candidate] is the password. Constant-time comparison.
  Future<bool> verify(String candidate) async {
    if (redacted) {
      throw StateError('A redacted exit password cannot verify anything');
    }
    final derived = await _derive(candidate, salt, iterations);
    var diff = derived.length ^ hash.length;
    for (var i = 0; i < derived.length && i < hash.length; i++) {
      diff |= derived[i] ^ hash[i];
    }
    return diff == 0;
  }

  JsonMap toJson() {
    if (redacted) return redactedJson;
    return {
      'algorithm': _algorithm,
      'iterations': iterations,
      'salt': base64Encode(salt),
      'hash': base64Encode(hash),
    };
  }

  static Future<List<int>> _derive(
    String password,
    List<int> salt,
    int iterations,
  ) async {
    final pbkdf2 = Pbkdf2(
      macAlgorithm: Hmac.sha256(),
      iterations: iterations,
      bits: _hashBytes * 8,
    );
    final key = await pbkdf2.deriveKeyFromPassword(
      password: password,
      nonce: salt,
    );
    return await key.extractBytes();
  }

  static List<int> _decode(JsonMap json, String key) {
    try {
      return base64Decode(readField<String>(json, key));
    } on FormatException {
      throw FormatException('Field "$key": invalid base64');
    }
  }

  @override
  bool operator ==(Object other) =>
      other is ExitPassword &&
      other.redacted == redacted &&
      other.iterations == iterations &&
      _sameBytes(other.salt, salt) &&
      _sameBytes(other.hash, hash);

  @override
  int get hashCode => Object.hash(redacted, iterations, Object.hashAll(hash));

  @override
  String toString() => 'ExitPassword(<hidden>)';

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// Wrong passwords allowed before a wait (question 5 of the proposal).
const int kFreePasswordAttempts = 5;

/// Longest wait between two tries.
const Duration kMaxPasswordWait = Duration(hours: 24);

/// Wait imposed after [failures] wrong passwords in a row: none for the
/// first [kFreePasswordAttempts] - 1, then 1 min, 2 min, 4 min… (doubling,
/// at most [kMaxPasswordWait]).
Duration passwordWaitAfter(int failures) {
  if (failures < kFreePasswordAttempts) return Duration.zero;
  final exponent = failures - kFreePasswordAttempts;
  if (exponent >= 11) return kMaxPasswordWait;
  final wait = Duration(minutes: 1 << exponent);
  return wait > kMaxPasswordWait ? kMaxPasswordWait : wait;
}

/// Checks that a password may be tried now on [lock].
///
/// Once the next failure would impose a wait, trying needs the trusted time
/// (the wait is counted on it, never on the system clock).
List<RuleViolation> validatePasswordAttempt(Lock lock, DateTime? trustedNow) {
  if (lock.exitPolicy.password == null) {
    return const [
      RuleViolation(
        ErrorCodes.exitNotAvailable,
        'Ce verrou ne prévoit pas de mot de passe.',
      ),
    ];
  }
  final retryAt = lock.passwordRetryAt;
  if (retryAt != null && (trustedNow == null || trustedNow.isBefore(retryAt))) {
    return [
      RuleViolation(
        ErrorCodes.exitPasswordRetryLater,
        trustedNow == null
            ? 'Trop d’essais : heure fiable indisponible, réessayez quand '
                  'NextDNS répondra.'
            : 'Trop d’essais : prochain essai possible dans '
                  '${_formatWait(retryAt.difference(trustedNow))}.',
      ),
    ];
  }
  if (trustedNow == null &&
      lock.passwordFailures >= kFreePasswordAttempts - 1) {
    return const [
      RuleViolation(
        ErrorCodes.exitRequiresTrustedTime,
        'Heure fiable indisponible (NextDNS injoignable ?) : après plusieurs '
        'erreurs, le mot de passe ne peut être réessayé qu’avec l’heure '
        'fiable.',
      ),
    ];
  }
  return const [];
}

/// [lock] after a wrong password at [trustedNow] (see
/// [validatePasswordAttempt], which guarantees the trusted time when a wait
/// starts).
Lock recordPasswordFailure(Lock lock, DateTime? trustedNow) {
  final failures = lock.passwordFailures + 1;
  final wait = passwordWaitAfter(failures);
  return lock.copyWith(
    passwordFailures: failures,
    passwordRetryAt: wait > Duration.zero && trustedNow != null
        ? trustedNow.add(wait)
        : null,
    clearPasswordRetryAt: wait == Duration.zero || trustedNow == null,
  );
}

/// [lock] after the right password: the failure count starts over.
Lock recordPasswordSuccess(Lock lock) =>
    lock.copyWith(passwordFailures: 0, clearPasswordRetryAt: true);

/// The French message for a wrong password: it tells nothing about the
/// password, only how many tries remain before a wait.
String wrongPasswordMessage(Lock lockAfterFailure) {
  final failures = lockAfterFailure.passwordFailures;
  final left = kFreePasswordAttempts - failures;
  if (left > 0) {
    return 'Mot de passe incorrect. Encore $left '
        '${left == 1 ? 'essai' : 'essais'} avant une attente.';
  }
  return 'Mot de passe incorrect. Prochain essai possible dans '
      '${_formatWait(passwordWaitAfter(failures))}.';
}

String _formatWait(Duration d) {
  if (d.inHours >= 1) {
    final minutes = d.inMinutes % 60;
    return minutes == 0 ? '${d.inHours} h' : '${d.inHours} h $minutes min';
  }
  if (d.inMinutes >= 1) {
    final seconds = d.inSeconds % 60;
    return seconds == 0
        ? '${d.inMinutes} min'
        : '${d.inMinutes} min $seconds s';
  }
  return '${d.inSeconds < 1 ? 1 : d.inSeconds} s';
}
