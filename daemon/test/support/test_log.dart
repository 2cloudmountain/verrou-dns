import 'package:test/test.dart';

/// Forwards [line] to `package:test`'s [printOnFailure], ignoring the error
/// thrown when called outside a running test.
void logOnFailure(String line) {
  try {
    printOnFailure(line);
  } on Object {
    // Outside a running test: ignore.
  }
}
