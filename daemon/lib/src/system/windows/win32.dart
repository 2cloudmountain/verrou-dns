import 'dart:ffi';

// Small shared helpers for the Windows FFI code (decision 009 §3): native
// memory from `LocalAlloc`, UTF-16 strings, errors. Plain `dart:ffi`, no
// added dependency (same choice as `dpapi.dart`).

/// A Windows API call failed; [code] is the Win32 error code.
final class Win32Exception implements Exception {
  Win32Exception(this.operation, this.code);

  final String operation;
  final int code;

  @override
  String toString() => 'Win32Exception: $operation failed (error $code)';
}

/// `ERROR_SUCCESS`.
const int errorSuccess = 0;

/// `ERROR_FILE_NOT_FOUND`: missing registry key or value.
const int errorFileNotFound = 2;

/// `ERROR_ACCESS_DENIED`.
const int errorAccessDenied = 5;

/// `ERROR_MORE_DATA`.
const int errorMoreData = 234;

/// `ERROR_NO_MORE_ITEMS`.
const int errorNoMoreItems = 259;

/// `ERROR_BUFFER_OVERFLOW`.
const int errorBufferOverflow = 111;

/// `ERROR_INSUFFICIENT_BUFFER`.
const int errorInsufficientBuffer = 122;

const int _lptr = 0x0040; // LMEM_FIXED | LMEM_ZEROINIT

final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');

final Pointer<Void> Function(int flags, int bytes) _localAlloc = _kernel32
    .lookupFunction<
      Pointer<Void> Function(Uint32, IntPtr),
      Pointer<Void> Function(int, int)
    >('LocalAlloc');

final Pointer<Void> Function(Pointer<Void> memory) _localFree = _kernel32
    .lookupFunction<
      Pointer<Void> Function(Pointer<Void>),
      Pointer<Void> Function(Pointer<Void>)
    >('LocalFree');

/// `GetLastError` of the calling thread.
final int Function() getLastError = _kernel32
    .lookupFunction<Uint32 Function(), int Function()>(
      'GetLastError',
      isLeaf: true,
    );

/// Native allocations freed together by [freeAll] (use in `try/finally`).
final class NativeArena {
  final List<Pointer<Void>> _allocated = [];

  /// Zeroed native memory of [bytes] bytes (at least 1).
  Pointer<T> alloc<T extends NativeType>(int bytes) {
    final memory = _localAlloc(_lptr, bytes < 1 ? 1 : bytes);
    if (memory == nullptr) throw Win32Exception('LocalAlloc', getLastError());
    _allocated.add(memory);
    return memory.cast();
  }

  /// [text] as a NUL-terminated UTF-16 string.
  Pointer<Uint16> utf16(String text) {
    final units = text.codeUnits;
    final memory = alloc<Uint16>((units.length + 1) * 2);
    memory.asTypedList(units.length + 1)
      ..setAll(0, units)
      ..[units.length] = 0;
    return memory;
  }

  void freeAll() {
    _allocated.reversed.forEach(_localFree);
    _allocated.clear();
  }
}

/// Reads a NUL-terminated UTF-16 string ([maxUnits] caps a missing NUL).
String readUtf16(Pointer<Uint16> text, {int maxUnits = 1 << 16}) {
  if (text == nullptr) return '';
  var length = 0;
  while (length < maxUnits && text[length] != 0) {
    length++;
  }
  return String.fromCharCodes(text.asTypedList(length));
}

/// Reads [units] UTF-16 code units, without the trailing NULs.
String readUtf16Units(Pointer<Uint16> text, int units) {
  if (text == nullptr || units <= 0) return '';
  final list = text.asTypedList(units);
  var end = units;
  while (end > 0 && list[end - 1] == 0) {
    end--;
  }
  return String.fromCharCodes(list.sublist(0, end));
}

/// Reads a NUL-terminated ANSI (here: ASCII) string.
String readAscii(Pointer<Uint8> text, {int maxBytes = 1024}) {
  if (text == nullptr) return '';
  var length = 0;
  while (length < maxBytes && text[length] != 0) {
    length++;
  }
  return String.fromCharCodes(text.asTypedList(length));
}
