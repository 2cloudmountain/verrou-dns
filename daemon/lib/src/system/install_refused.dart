/// `install` refused to start: [reasons] in French, for the owner. Nothing
/// was changed.
final class InstallRefused implements Exception {
  InstallRefused(this.reasons);

  final List<String> reasons;

  @override
  String toString() => reasons.join('\n');
}
