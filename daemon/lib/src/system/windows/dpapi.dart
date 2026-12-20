import 'dart:ffi';
import 'dart:typed_data';

import 'package:verroudns_daemon/src/storage/secret_store.dart';

// Machine-level DPAPI (PLAN §5.2, spike S3, decision 007): the NextDNS API
// key is encrypted with `CryptProtectData` + `CRYPTPROTECT_LOCAL_MACHINE`.
//
// Any process of the machine can decrypt such a blob: the protection is the
// SYSTEM-only ACL of the data folder; DPAPI only keeps the key out of plain
// text (backups, copies of the folder to another machine).
//
// Plain `dart:ffi` (memory from `LocalAlloc`): no added dependency.

/// `DATA_BLOB`.
final class _DataBlob extends Struct {
  @Uint32()
  external int cbData;

  external Pointer<Uint8> pbData;
}

typedef _CryptNative = Int32 Function(
  Pointer<_DataBlob> dataIn,
  Pointer<Void> description,
  Pointer<_DataBlob> entropy,
  Pointer<Void> reserved,
  Pointer<Void> prompt,
  Uint32 flags,
  Pointer<_DataBlob> dataOut,
);
typedef _CryptDart = int Function(
  Pointer<_DataBlob> dataIn,
  Pointer<Void> description,
  Pointer<_DataBlob> entropy,
  Pointer<Void> reserved,
  Pointer<Void> prompt,
  int flags,
  Pointer<_DataBlob> dataOut,
);

const int _cryptProtectUiForbidden = 0x1;
const int _cryptProtectLocalMachine = 0x4;
const int _lptr = 0x0040; // LMEM_FIXED | LMEM_ZEROINIT

/// DPAPI failed; [code] is the Windows error (`GetLastError`).
final class DpapiException implements Exception {
  DpapiException(this.operation, this.code);

  final String operation;
  final int code;

  @override
  String toString() => 'DpapiException: $operation failed (error $code)';
}

/// Machine-level DPAPI. Windows only.
final class MachineDpapi implements SecretCipher {
  MachineDpapi()
    : _crypt32 = DynamicLibrary.open('crypt32.dll'),
      _kernel32 = DynamicLibrary.open('kernel32.dll') {
    _protect = _crypt32.lookupFunction<_CryptNative, _CryptDart>(
      'CryptProtectData',
    );
    _unprotect = _crypt32.lookupFunction<_CryptNative, _CryptDart>(
      'CryptUnprotectData',
    );
    _localAlloc = _kernel32
        .lookupFunction<
          Pointer<Void> Function(Uint32, IntPtr),
          Pointer<Void> Function(int, int)
        >('LocalAlloc');
    _localFree = _kernel32
        .lookupFunction<
          Pointer<Void> Function(Pointer<Void>),
          Pointer<Void> Function(Pointer<Void>)
        >('LocalFree');
    _getLastError = _kernel32.lookupFunction<Uint32 Function(), int Function()>(
      'GetLastError',
    );
  }

  final DynamicLibrary _crypt32;
  final DynamicLibrary _kernel32;
  late final _CryptDart _protect;
  late final _CryptDart _unprotect;
  late final Pointer<Void> Function(int flags, int bytes) _localAlloc;
  late final Pointer<Void> Function(Pointer<Void> memory) _localFree;
  late final int Function() _getLastError;

  /// Encrypts [data] for this machine.
  @override
  Uint8List protect(Uint8List data) => _run(
    'CryptProtectData',
    _protect,
    data,
    _cryptProtectUiForbidden | _cryptProtectLocalMachine,
  );

  /// Decrypts a blob made by [protect] on this machine. Throws
  /// [DpapiException] for a corrupted blob or one from another machine.
  @override
  Uint8List unprotect(Uint8List blob) =>
      _run('CryptUnprotectData', _unprotect, blob, _cryptProtectUiForbidden);

  Uint8List _run(String name, _CryptDart call, Uint8List input, int flags) {
    final inBlob = _alloc<_DataBlob>(sizeOf<_DataBlob>());
    final outBlob = _alloc<_DataBlob>(sizeOf<_DataBlob>());
    final inBytes = _alloc<Uint8>(input.isEmpty ? 1 : input.length);
    try {
      inBytes.asTypedList(input.length).setAll(0, input);
      inBlob.ref
        ..cbData = input.length
        ..pbData = inBytes;
      final ok = call(
        inBlob,
        nullptr,
        nullptr,
        nullptr,
        nullptr,
        flags,
        outBlob,
      );
      if (ok == 0) throw DpapiException(name, _getLastError());
      final out = outBlob.ref;
      try {
        return Uint8List.fromList(out.pbData.asTypedList(out.cbData));
      } finally {
        _localFree(out.pbData.cast());
      }
    } finally {
      // Clear the plain text before freeing it.
      inBytes.asTypedList(input.length).fillRange(0, input.length, 0);
      _localFree(inBytes.cast());
      _localFree(inBlob.cast());
      _localFree(outBlob.cast());
    }
  }

  Pointer<T> _alloc<T extends NativeType>(int bytes) {
    final memory = _localAlloc(_lptr, bytes);
    if (memory == nullptr) throw DpapiException('LocalAlloc', _getLastError());
    return memory.cast();
  }
}
