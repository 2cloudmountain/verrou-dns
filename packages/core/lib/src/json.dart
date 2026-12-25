/// Small helpers for explicit, strict JSON decoding.
///
/// Every reader throws a [FormatException] naming the offending key, so a
/// corrupted state file is reported precisely (and the daemon fails closed).
library;

typedef JsonMap = Map<String, Object?>;

/// The kind of a JSON [value], for error messages. The value itself is never
/// quoted: printing one nested very deep overflows the stack, and it may be
/// a secret.
String describeJson(Object? value) => switch (value) {
  null => 'null',
  String() => 'a string',
  num() => 'a number',
  bool() => 'a boolean',
  List() => 'a list',
  Map() => 'an object',
  _ => 'an unknown value',
};

/// Casts [value] to a JSON object or throws.
JsonMap asJsonMap(Object? value, String context) {
  if (value is Map<String, Object?>) return value;
  throw FormatException(
    '$context: expected a JSON object, got ${describeJson(value)}',
  );
}

/// Reads a required field of type [T] (which may itself be nullable).
T readField<T>(JsonMap json, String key) {
  if (!json.containsKey(key) && null is! T) {
    throw FormatException('Missing field "$key"');
  }
  final value = json[key];
  if (value is T) return value;
  throw FormatException(
    'Field "$key": expected $T, got ${describeJson(value)}',
  );
}

/// Reads a required list whose items are all of type [T].
List<T> readList<T>(JsonMap json, String key) {
  final raw = readField<List<Object?>>(json, key);
  return [
    for (final (i, item) in raw.indexed)
      if (item is T)
        item
      else
        throw FormatException(
          'Field "$key[$i]": expected $T, got ${describeJson(item)}',
        ),
  ];
}

/// Throws a [FormatException] if [json] holds a key outside [known].
///
/// For documents where a field added by a newer version could make a rule
/// stricter: silently dropping it would read them as more lenient.
void checkKnownFields(JsonMap json, Set<String> known, String context) {
  for (final key in json.keys) {
    if (!known.contains(key)) {
      throw FormatException('$context: unknown field "$key"');
    }
  }
}

/// Largest duration read from JSON, in seconds (10,000 years): far beyond
/// any real lock, and small enough for `DateTime` arithmetic, which throws a
/// `RangeError` past year 275760.
const int maxJsonSeconds = 10000 * 366 * 24 * 3600;

/// Reads an optional duration given in whole seconds (missing or `null`
/// gives `null`). Throws a [FormatException] beyond [maxJsonSeconds].
Duration? readOptionalSeconds(JsonMap json, String key) {
  final seconds = readField<int?>(json, key);
  if (seconds == null) return null;
  if (seconds.abs() > maxJsonSeconds) {
    throw FormatException('Field "$key": $seconds seconds is out of range');
  }
  return Duration(seconds: seconds);
}

/// Reads an ISO 8601 instant and returns it in UTC.
DateTime readInstant(JsonMap json, String key) =>
    _parseInstant(readField<String>(json, key), key);

/// Reads an optional ISO 8601 instant (missing or `null` gives `null`).
DateTime? readOptionalInstant(JsonMap json, String key) {
  final raw = readField<String?>(json, key);
  return raw == null ? null : _parseInstant(raw, key);
}

DateTime _parseInstant(String raw, String key) {
  final parsed = DateTime.tryParse(raw);
  // Require an explicit offset or `Z`: a bare local time would be ambiguous.
  if (parsed == null || !parsed.isUtc) {
    throw FormatException('Field "$key": expected a UTC ISO 8601 instant');
  }
  return parsed;
}

/// Serializes an instant as UTC ISO 8601 (`...Z`).
String writeInstant(DateTime instant) => instant.toUtc().toIso8601String();

/// Checks the `schemaVersion` of a persisted document.
///
/// Throws if it is missing or newer than [supported]: data written by a
/// future version must never be silently misread.
int checkSchemaVersion(JsonMap json, {required int supported}) {
  final version = readField<int>(json, 'schemaVersion');
  if (version < 1 || version > supported) {
    throw FormatException(
      'Unsupported schemaVersion $version (supported: 1..$supported)',
    );
  }
  return version;
}

/// Casts [value] to a JSON array or throws.
List<Object?> asJsonList(Object? value, String context) {
  if (value is List<Object?>) return value;
  throw FormatException(
    '$context: expected a JSON array, got ${describeJson(value)}',
  );
}
