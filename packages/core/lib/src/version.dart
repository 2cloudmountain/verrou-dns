/// VerrouDNS version. Must match the `version` field of
/// `packages/core/pubspec.yaml` (checked by a test).
const String kVerrouVersion = '0.0.1';

/// Build number, given by `tool/build.dart` (`-DVERROU_BUILD=n`). With
/// [kVerrouVersion], it orders the releases of the locked update
/// (decision 018): `0.0.1+3` replaces `0.0.1+2`.
const int kVerrouBuild = int.fromEnvironment('VERROU_BUILD');
