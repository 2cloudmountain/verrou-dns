/// Compile-time build mode switch.
///
/// Development builds are produced with `-DVERROU_DEV=true` (see
/// `tool/build.dart`). Anything else, including no define at all, yields a
/// final build.
///
/// This must stay a `const`: code guarded by `if (kVerrouDev) { ... }` is then
/// removed by the AOT compiler, so development-only features (kill switch,
/// `uninstall --force`, short locks) are absent from final binaries.
const bool kVerrouDev = bool.fromEnvironment('VERROU_DEV');

/// Short label of the current build mode, for `version` output and logs.
const String kBuildModeLabel = kVerrouDev ? 'dev' : 'final';
