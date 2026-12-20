import 'dart:io';

/// `flutter` next to this `dart` when it is Flutter's
/// (`<flutter>/bin/cache/dart-sdk/bin/dart` → `<flutter>/bin/flutter`),
/// else from the PATH.
String flutterExecutable() {
  final name = Platform.isWindows ? 'flutter.bat' : 'flutter';
  var directory = File(Platform.resolvedExecutable).parent;
  for (var i = 0; i < 3; i++) {
    directory = directory.parent;
  }
  final beside = File('${directory.path}${Platform.pathSeparator}$name');
  return beside.existsSync() ? beside.path : name;
}
