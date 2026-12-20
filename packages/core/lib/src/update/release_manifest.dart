import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:meta/meta.dart';
import 'package:verroudns_core/src/json.dart';

// Signed release manifest of the locked update (option B,
// docs/propositions/mise-a-jour-v1.md §4.1, decision 018).

/// Name of the manifest next to the binaries of a release.
const String kReleaseManifestFileName = 'release.json';

/// Name of the detached Ed25519 signature of [kReleaseManifestFileName]
/// (64 raw bytes, base64 text).
const String kReleaseSignatureFileName = 'release.json.sig';

/// Version of the manifest format.
const int kReleaseManifestSchemaVersion = 1;

/// Product name written in every manifest.
const String kReleaseProduct = 'verroudns';

/// A version and its build number, ordered: `1.0.3+7 < 1.0.3+8 < 1.0.4+1`.
@immutable
final class ReleaseVersion implements Comparable<ReleaseVersion> {
  const ReleaseVersion(this.major, this.minor, this.patch, this.build);

  /// Parses `major.minor.patch` (digits only) and a build number.
  factory ReleaseVersion.parse(String version, int build) {
    final parts = version.split('.');
    if (parts.length != 3 || build < 0) {
      throw FormatException('Invalid release version "$version+$build"');
    }
    final numbers = [
      for (final part in parts)
        if (RegExp(r'^\d{1,6}$').hasMatch(part))
          int.parse(part)
        else
          throw FormatException('Invalid release version "$version"'),
    ];
    return ReleaseVersion(numbers[0], numbers[1], numbers[2], build);
  }

  factory ReleaseVersion.fromJson(JsonMap json) => ReleaseVersion.parse(
    readField<String>(json, 'version'),
    readField<int>(json, 'build'),
  );

  final int major;
  final int minor;
  final int patch;
  final int build;

  /// `major.minor.patch`, without the build.
  String get version => '$major.$minor.$patch';

  @override
  int compareTo(ReleaseVersion other) {
    for (final (a, b) in [
      (major, other.major),
      (minor, other.minor),
      (patch, other.patch),
      (build, other.build),
    ]) {
      if (a != b) return a.compareTo(b);
    }
    return 0;
  }

  bool operator >(ReleaseVersion other) => compareTo(other) > 0;

  @override
  bool operator ==(Object other) =>
      other is ReleaseVersion && compareTo(other) == 0;

  @override
  int get hashCode => Object.hash(major, minor, patch, build);

  JsonMap toJson() => {'version': version, 'build': build};

  @override
  String toString() => '$version+$build';
}

/// What a release says about itself. Its exact bytes are signed: the
/// engine verifies the signature on the bytes read, then parses them.
@immutable
final class ReleaseManifest {
  const ReleaseManifest({
    required this.version,
    required this.buildMode,
    required this.platform,
    required this.stateSchemaReads,
    required this.stateSchemaWrites,
    required this.apiVersion,
    required this.files,
  });

  factory ReleaseManifest.fromJson(JsonMap json) {
    final schema = checkSchemaVersion(
      json,
      supported: kReleaseManifestSchemaVersion,
    );
    if (schema != kReleaseManifestSchemaVersion) {
      throw FormatException('Unsupported release manifest schema $schema');
    }
    if (readField<String>(json, 'product') != kReleaseProduct) {
      throw const FormatException('Not a VerrouDNS release manifest');
    }
    final buildMode = readField<String>(json, 'buildMode');
    if (buildMode != 'dev' && buildMode != 'final') {
      throw FormatException('Unknown build mode "$buildMode"');
    }
    final stateSchema = asJsonMap(json['stateSchema'], 'stateSchema');
    final rawFiles = asJsonMap(json['files'], 'files');
    final files = <String, String>{};
    for (final MapEntry(:key, :value) in rawFiles.entries) {
      if (!isSafeReleaseFileName(key)) {
        throw FormatException('Unsafe file name "$key" in the manifest');
      }
      if (value is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(value)) {
        throw FormatException('Invalid SHA-256 for "$key"');
      }
      files[key] = value;
    }
    if (files.isEmpty) throw const FormatException('No file in the manifest');
    return ReleaseManifest(
      version: ReleaseVersion.parse(
        readField<String>(json, 'version'),
        readField<int>(json, 'build'),
      ),
      buildMode: buildMode,
      platform: readField<String>(json, 'platform'),
      stateSchemaReads: readList<int>(stateSchema, 'reads'),
      stateSchemaWrites: readField<int>(stateSchema, 'writes'),
      apiVersion: readField<int>(json, 'apiVersion'),
      files: Map.unmodifiable(files),
    );
  }

  /// Parses the exact bytes of `release.json`.
  factory ReleaseManifest.parse(List<int> bytes) => ReleaseManifest.fromJson(
    asJsonMap(jsonDecode(utf8.decode(bytes)), 'release.json'),
  );

  final ReleaseVersion version;

  /// `dev` or `final`.
  final String buildMode;

  /// `windows-x64`, `macos-arm64`… (see `releasePlatform` in the daemon).
  final String platform;

  /// State schema versions the release can read.
  final List<int> stateSchemaReads;

  /// State schema version the release writes.
  final int stateSchemaWrites;

  /// Version of the local API the release serves.
  final int apiVersion;

  /// File name (no folder) to its lowercase hex SHA-256.
  final Map<String, String> files;

  JsonMap toJson() => {
    'schemaVersion': kReleaseManifestSchemaVersion,
    'product': kReleaseProduct,
    'version': version.version,
    'build': version.build,
    'buildMode': buildMode,
    'platform': platform,
    'stateSchema': {'reads': stateSchemaReads, 'writes': stateSchemaWrites},
    'apiVersion': apiVersion,
    'files': files,
  };

  /// Bytes to write as `release.json` (and to sign).
  Uint8List encode() => Uint8List.fromList(
    utf8.encode('${const JsonEncoder.withIndent('  ').convert(toJson())}\n'),
  );
}

/// A plain file name: no folder, no `..`, nothing a path could hide behind.
bool isSafeReleaseFileName(String name) =>
    RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$').hasMatch(name) &&
    !name.contains('..');

/// Whether [signature] (64 bytes) is a valid Ed25519 signature of
/// [manifestBytes] by one of [publicKeys] (32 bytes each).
Future<bool> verifyReleaseSignature(
  List<int> manifestBytes,
  List<int> signature,
  Iterable<List<int>> publicKeys,
) async {
  if (signature.length != 64) return false;
  final algorithm = Ed25519();
  for (final key in publicKeys) {
    if (key.length != 32) continue;
    final ok = await algorithm.verify(
      manifestBytes,
      signature: Signature(
        signature,
        publicKey: SimplePublicKey(key, type: KeyPairType.ed25519),
      ),
    );
    if (ok) return true;
  }
  return false;
}

/// Decodes the text of `release.json.sig` (base64, surrounding blanks
/// ignored); `null` when it is not 64 bytes of base64.
Uint8List? decodeReleaseSignature(String text) {
  try {
    final bytes = base64.decode(text.trim());
    return bytes.length == 64 ? bytes : null;
  } on FormatException {
    return null;
  }
}
