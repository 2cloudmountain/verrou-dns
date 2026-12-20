import 'dart:ffi';

import 'package:verroudns_daemon/src/system/windows/win32.dart';
import 'package:verroudns_daemon/src/system/windows/windows_api.dart';

// `HKEY_LOCAL_MACHINE` through advapi32 (decision 009 §3). Reads need no
// admin right; writes run only inside the engine (SYSTEM), never in tests.

typedef _RegOpenKeyExN = Int32 Function(
  IntPtr key,
  Pointer<Uint16> subKey,
  Uint32 options,
  Uint32 sam,
  Pointer<IntPtr> result,
);
typedef _RegOpenKeyExD = int Function(
  int key,
  Pointer<Uint16> subKey,
  int options,
  int sam,
  Pointer<IntPtr> result,
);
typedef _RegCreateKeyExN = Int32 Function(
  IntPtr key,
  Pointer<Uint16> subKey,
  Uint32 reserved,
  Pointer<Uint16> className,
  Uint32 options,
  Uint32 sam,
  Pointer<Void> security,
  Pointer<IntPtr> result,
  Pointer<Uint32> disposition,
);
typedef _RegCreateKeyExD = int Function(
  int key,
  Pointer<Uint16> subKey,
  int reserved,
  Pointer<Uint16> className,
  int options,
  int sam,
  Pointer<Void> security,
  Pointer<IntPtr> result,
  Pointer<Uint32> disposition,
);
typedef _RegQueryValueExN = Int32 Function(
  IntPtr key,
  Pointer<Uint16> name,
  Pointer<Uint32> reserved,
  Pointer<Uint32> type,
  Pointer<Uint8> data,
  Pointer<Uint32> size,
);
typedef _RegQueryValueExD = int Function(
  int key,
  Pointer<Uint16> name,
  Pointer<Uint32> reserved,
  Pointer<Uint32> type,
  Pointer<Uint8> data,
  Pointer<Uint32> size,
);
typedef _RegEnumValueN = Int32 Function(
  IntPtr key,
  Uint32 index,
  Pointer<Uint16> name,
  Pointer<Uint32> nameLength,
  Pointer<Uint32> reserved,
  Pointer<Uint32> type,
  Pointer<Uint8> data,
  Pointer<Uint32> size,
);
typedef _RegEnumValueD = int Function(
  int key,
  int index,
  Pointer<Uint16> name,
  Pointer<Uint32> nameLength,
  Pointer<Uint32> reserved,
  Pointer<Uint32> type,
  Pointer<Uint8> data,
  Pointer<Uint32> size,
);
typedef _RegEnumKeyExN = Int32 Function(
  IntPtr key,
  Uint32 index,
  Pointer<Uint16> name,
  Pointer<Uint32> nameLength,
  Pointer<Uint32> reserved,
  Pointer<Uint16> className,
  Pointer<Uint32> classLength,
  Pointer<Void> lastWriteTime,
);
typedef _RegEnumKeyExD = int Function(
  int key,
  int index,
  Pointer<Uint16> name,
  Pointer<Uint32> nameLength,
  Pointer<Uint32> reserved,
  Pointer<Uint16> className,
  Pointer<Uint32> classLength,
  Pointer<Void> lastWriteTime,
);
typedef _RegQueryInfoKeyN = Int32 Function(
  IntPtr key,
  Pointer<Uint16> className,
  Pointer<Uint32> classLength,
  Pointer<Uint32> reserved,
  Pointer<Uint32> subKeys,
  Pointer<Uint32> maxSubKeyLength,
  Pointer<Uint32> maxClassLength,
  Pointer<Uint32> values,
  Pointer<Uint32> maxValueNameLength,
  Pointer<Uint32> maxValueLength,
  Pointer<Uint32> securityDescriptor,
  Pointer<Void> lastWriteTime,
);
typedef _RegQueryInfoKeyD = int Function(
  int key,
  Pointer<Uint16> className,
  Pointer<Uint32> classLength,
  Pointer<Uint32> reserved,
  Pointer<Uint32> subKeys,
  Pointer<Uint32> maxSubKeyLength,
  Pointer<Uint32> maxClassLength,
  Pointer<Uint32> values,
  Pointer<Uint32> maxValueNameLength,
  Pointer<Uint32> maxValueLength,
  Pointer<Uint32> securityDescriptor,
  Pointer<Void> lastWriteTime,
);
typedef _RegSetValueExN = Int32 Function(
  IntPtr key,
  Pointer<Uint16> name,
  Uint32 reserved,
  Uint32 type,
  Pointer<Uint8> data,
  Uint32 size,
);
typedef _RegSetValueExD = int Function(
  int key,
  Pointer<Uint16> name,
  int reserved,
  int type,
  Pointer<Uint8> data,
  int size,
);
typedef _RegDeleteValueN = Int32 Function(IntPtr key, Pointer<Uint16> name);
typedef _RegDeleteValueD = int Function(int key, Pointer<Uint16> name);
typedef _RegDeleteKeyExN = Int32 Function(
  IntPtr key,
  Pointer<Uint16> subKey,
  Uint32 sam,
  Uint32 reserved,
);
typedef _RegDeleteKeyExD = int Function(
  int key,
  Pointer<Uint16> subKey,
  int sam,
  int reserved,
);
typedef _RegCloseKeyN = Int32 Function(IntPtr key);
typedef _RegCloseKeyD = int Function(int key);

/// `HKEY_LOCAL_MACHINE`: `(HKEY)(LONG)0x80000002`, sign-extended.
const int _hkeyLocalMachine = -0x7FFFFFFE;
const int _keyRead = 0x20019;
const int _keyWrite = 0x20006;
const int _keyWow64_64 = 0x0100;
const int _regSz = 1;
const int _regExpandSz = 2;
const int _regDword = 4;
const int _regMultiSz = 7;

/// [RegistryAccess] on the real registry (`advapi32.dll`).
final class Win32Registry implements RegistryAccess {
  Win32Registry() : _advapi = DynamicLibrary.open('advapi32.dll') {
    _open = _advapi.lookupFunction<_RegOpenKeyExN, _RegOpenKeyExD>(
      'RegOpenKeyExW',
    );
    _create = _advapi.lookupFunction<_RegCreateKeyExN, _RegCreateKeyExD>(
      'RegCreateKeyExW',
    );
    _query = _advapi.lookupFunction<_RegQueryValueExN, _RegQueryValueExD>(
      'RegQueryValueExW',
    );
    _enum = _advapi.lookupFunction<_RegEnumValueN, _RegEnumValueD>(
      'RegEnumValueW',
    );
    _enumKey = _advapi.lookupFunction<_RegEnumKeyExN, _RegEnumKeyExD>(
      'RegEnumKeyExW',
    );
    _info = _advapi.lookupFunction<_RegQueryInfoKeyN, _RegQueryInfoKeyD>(
      'RegQueryInfoKeyW',
    );
    _set = _advapi.lookupFunction<_RegSetValueExN, _RegSetValueExD>(
      'RegSetValueExW',
    );
    _deleteValue = _advapi.lookupFunction<_RegDeleteValueN, _RegDeleteValueD>(
      'RegDeleteValueW',
    );
    _deleteKey = _advapi.lookupFunction<_RegDeleteKeyExN, _RegDeleteKeyExD>(
      'RegDeleteKeyExW',
    );
    _close = _advapi.lookupFunction<_RegCloseKeyN, _RegCloseKeyD>(
      'RegCloseKey',
    );
  }

  final DynamicLibrary _advapi;
  late final _RegOpenKeyExD _open;
  late final _RegCreateKeyExD _create;
  late final _RegQueryValueExD _query;
  late final _RegEnumValueD _enum;
  late final _RegEnumKeyExD _enumKey;
  late final _RegQueryInfoKeyD _info;
  late final _RegSetValueExD _set;
  late final _RegDeleteValueD _deleteValue;
  late final _RegDeleteKeyExD _deleteKey;
  late final _RegCloseKeyD _close;

  @override
  bool keyExists(String path) =>
      _withKey(path, _keyRead, (_, _) => true) ?? false;

  @override
  RegistryValue? read(String path, String name) =>
      _withKey<RegistryValue?>(path, _keyRead, (key, arena) {
        final namePtr = arena.utf16(name);
        final type = arena.alloc<Uint32>(4);
        final size = arena.alloc<Uint32>(4);
        var status = _query(key, namePtr, nullptr, type, nullptr, size);
        if (status == errorFileNotFound) return null;
        _check('RegQueryValueExW', status);
        // The value may grow between the two calls: retry a few times.
        for (var attempt = 0; attempt < 4; attempt++) {
          final capacity = size.value + 2;
          final data = arena.alloc<Uint8>(capacity);
          size.value = capacity;
          status = _query(key, namePtr, nullptr, type, data, size);
          if (status == errorMoreData) continue;
          if (status == errorFileNotFound) return null;
          _check('RegQueryValueExW', status);
          return _decode(type.value, data, size.value);
        }
        throw Win32Exception('RegQueryValueExW', errorMoreData);
      });

  @override
  Map<String, RegistryValue> readAll(String path) =>
      _withKey(path, _keyRead, (key, arena) {
        final count = arena.alloc<Uint32>(4);
        final maxName = arena.alloc<Uint32>(4);
        final maxData = arena.alloc<Uint32>(4);
        _check(
          'RegQueryInfoKeyW',
          _info(
            key,
            nullptr,
            nullptr,
            nullptr,
            nullptr,
            nullptr,
            nullptr,
            count,
            maxName,
            maxData,
            nullptr,
            nullptr,
          ),
        );
        final nameCapacity = maxName.value + 1;
        final dataCapacity = maxData.value + 2;
        final name = arena.alloc<Uint16>(nameCapacity * 2);
        final data = arena.alloc<Uint8>(dataCapacity);
        final nameLength = arena.alloc<Uint32>(4);
        final type = arena.alloc<Uint32>(4);
        final size = arena.alloc<Uint32>(4);
        final values = <String, RegistryValue>{};
        for (var index = 0; ; index++) {
          nameLength.value = nameCapacity;
          size.value = dataCapacity;
          final status = _enum(
            key,
            index,
            name,
            nameLength,
            nullptr,
            type,
            data,
            size,
          );
          if (status == errorNoMoreItems) break;
          // A value added while enumerating: skip it, the next cycle sees it.
          if (status == errorMoreData) continue;
          _check('RegEnumValueW', status);
          final decoded = _decode(type.value, data, size.value);
          if (decoded != null) {
            values[readUtf16Units(name, nameLength.value)] = decoded;
          }
        }
        return values;
      }) ??
      const {};

  @override
  void writeString(String path, String name, String value) =>
      _withCreatedKey(path, (key, arena) {
        final data = arena.utf16(value);
        _check(
          'RegSetValueExW',
          _set(
            key,
            arena.utf16(name),
            0,
            _regSz,
            data.cast(),
            (value.length + 1) * 2,
          ),
        );
      });

  @override
  void writeDword(String path, String name, int value) =>
      _withCreatedKey(path, (key, arena) {
        final data = arena.alloc<Uint32>(4)..value = value;
        _check(
          'RegSetValueExW',
          _set(key, arena.utf16(name), 0, _regDword, data.cast(), 4),
        );
      });

  @override
  void deleteValue(String path, String name) {
    _withKey(path, _keyWrite, (key, arena) {
      final status = _deleteValue(key, arena.utf16(name));
      if (status != errorFileNotFound) _check('RegDeleteValueW', status);
      return true;
    });
  }

  @override
  void deleteKeyIfEmpty(String path) {
    final empty = _withKey(path, _keyRead, (key, arena) {
      final subKeys = arena.alloc<Uint32>(4);
      final values = arena.alloc<Uint32>(4);
      _check(
        'RegQueryInfoKeyW',
        _info(
          key,
          nullptr,
          nullptr,
          nullptr,
          subKeys,
          nullptr,
          nullptr,
          values,
          nullptr,
          nullptr,
          nullptr,
          nullptr,
        ),
      );
      return subKeys.value == 0 && values.value == 0;
    });
    if (empty == true) deleteKey(path);
  }

  @override
  List<String> subKeys(String path) =>
      _withKey(path, _keyRead, (key, arena) {
        final maxName = arena.alloc<Uint32>(4);
        _check(
          'RegQueryInfoKeyW',
          _info(
            key,
            nullptr,
            nullptr,
            nullptr,
            nullptr,
            maxName,
            nullptr,
            nullptr,
            nullptr,
            nullptr,
            nullptr,
            nullptr,
          ),
        );
        final capacity = maxName.value + 1;
        final name = arena.alloc<Uint16>(capacity * 2);
        final nameLength = arena.alloc<Uint32>(4);
        final names = <String>[];
        for (var index = 0; ; index++) {
          nameLength.value = capacity;
          final status = _enumKey(
            key,
            index,
            name,
            nameLength,
            nullptr,
            nullptr,
            nullptr,
            nullptr,
          );
          if (status == errorNoMoreItems) break;
          // A longer key added while enumerating: the next cycle sees it.
          if (status == errorMoreData) continue;
          _check('RegEnumKeyExW', status);
          names.add(readUtf16Units(name, nameLength.value));
        }
        return names;
      }) ??
      const [];

  @override
  void deleteKey(String path) {
    final arena = NativeArena();
    try {
      final status = _deleteKey(
        _hkeyLocalMachine,
        arena.utf16(path),
        _keyWow64_64,
        0,
      );
      if (status != errorFileNotFound) _check('RegDeleteKeyExW', status);
    } finally {
      arena.freeAll();
    }
  }

  /// Runs [body] with [path] opened; `null` when the key is missing.
  T? _withKey<T>(
    String path,
    int access,
    T Function(int key, NativeArena arena) body,
  ) {
    final arena = NativeArena();
    try {
      final handle = arena.alloc<IntPtr>(sizeOf<IntPtr>());
      final status = _open(
        _hkeyLocalMachine,
        arena.utf16(path),
        0,
        access | _keyWow64_64,
        handle,
      );
      if (status == errorFileNotFound) return null;
      _check('RegOpenKeyExW($path)', status);
      try {
        return body(handle.value, arena);
      } finally {
        _close(handle.value);
      }
    } finally {
      arena.freeAll();
    }
  }

  void _withCreatedKey(
    String path,
    void Function(int key, NativeArena arena) body,
  ) {
    final arena = NativeArena();
    try {
      final handle = arena.alloc<IntPtr>(sizeOf<IntPtr>());
      _check(
        'RegCreateKeyExW($path)',
        _create(
          _hkeyLocalMachine,
          arena.utf16(path),
          0,
          nullptr,
          0,
          _keyRead | _keyWrite | _keyWow64_64,
          nullptr,
          handle,
          nullptr,
        ),
      );
      try {
        body(handle.value, arena);
      } finally {
        _close(handle.value);
      }
    } finally {
      arena.freeAll();
    }
  }

  static RegistryValue? _decode(int type, Pointer<Uint8> data, int size) {
    switch (type) {
      case _regSz || _regExpandSz:
        return readUtf16Units(data.cast(), size ~/ 2);
      case _regDword:
        return size >= 4 ? data.cast<Uint32>().value : null;
      case _regMultiSz:
        return readUtf16Units(
          data.cast(),
          size ~/ 2,
        ).split('\u0000').where((s) => s.isNotEmpty).toList();
      default:
        return null;
    }
  }

  static void _check(String operation, int status) {
    if (status != errorSuccess) throw Win32Exception(operation, status);
  }
}
