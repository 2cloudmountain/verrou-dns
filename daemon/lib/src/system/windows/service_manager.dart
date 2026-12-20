import 'dart:ffi';

import 'package:verroudns_daemon/src/system/windows/win32.dart';
import 'package:verroudns_daemon/src/system/windows/windows_api.dart';

// Service control manager (`advapi32.dll`), decision 009 §4: the guardian
// and the engine watch and restart each other; the engine (SYSTEM) stops and
// deletes the services at uninstall. Querying needs no admin right.

typedef _OpenScManagerN = IntPtr Function(
  Pointer<Uint16> machine,
  Pointer<Uint16> db,
  Uint32 access,
);
typedef _OpenScManagerD = int Function(
  Pointer<Uint16> machine,
  Pointer<Uint16> db,
  int access,
);
typedef _OpenServiceN = IntPtr Function(
  IntPtr manager,
  Pointer<Uint16> name,
  Uint32 access,
);
typedef _OpenServiceD = int Function(
  int manager,
  Pointer<Uint16> name,
  int access,
);
typedef _QueryStatusExN = Int32 Function(
  IntPtr service,
  Uint32 level,
  Pointer<Uint8> buffer,
  Uint32 size,
  Pointer<Uint32> needed,
);
typedef _QueryStatusExD = int Function(
  int service,
  int level,
  Pointer<Uint8> buffer,
  int size,
  Pointer<Uint32> needed,
);
typedef _StartServiceN = Int32 Function(
  IntPtr service,
  Uint32 argc,
  Pointer<Void> argv,
);
typedef _StartServiceD = int Function(
  int service,
  int argc,
  Pointer<Void> argv,
);
typedef _ControlServiceN = Int32 Function(
  IntPtr service,
  Uint32 control,
  Pointer<Uint8> status,
);
typedef _ControlServiceD = int Function(
  int service,
  int control,
  Pointer<Uint8> status,
);
typedef _HandleN = Int32 Function(IntPtr handle);
typedef _HandleD = int Function(int handle);

const int _scManagerConnect = 0x0001;
const int _serviceQueryStatus = 0x0004;
const int _serviceStart = 0x0010;
const int _serviceStop = 0x0020;
const int _delete = 0x00010000;
const int _scStatusProcessInfo = 0;
const int _serviceStatusProcessSize = 36;
const int _serviceStatusSize = 28;
const int _serviceControlStop = 1;

/// `ERROR_SERVICE_DOES_NOT_EXIST`.
const int errorServiceDoesNotExist = 1060;
const int _errorServiceAlreadyRunning = 1056;
const int _errorServiceNotActive = 1062;
const int _errorServiceMarkedForDelete = 1072;

/// [ServiceControl] on the real service control manager.
final class Win32ServiceControl implements ServiceControl {
  Win32ServiceControl() : _advapi = DynamicLibrary.open('advapi32.dll') {
    // Resolve GetLastError now: its lazy lookup would reset the last error.
    getLastError();
    _openManager = _advapi.lookupFunction<_OpenScManagerN, _OpenScManagerD>(
      'OpenSCManagerW',
      isLeaf: true,
    );
    _openService = _advapi.lookupFunction<_OpenServiceN, _OpenServiceD>(
      'OpenServiceW',
      isLeaf: true,
    );
    _queryStatus = _advapi.lookupFunction<_QueryStatusExN, _QueryStatusExD>(
      'QueryServiceStatusEx',
      isLeaf: true,
    );
    _startService = _advapi.lookupFunction<_StartServiceN, _StartServiceD>(
      'StartServiceW',
      isLeaf: true,
    );
    _controlService = _advapi
        .lookupFunction<_ControlServiceN, _ControlServiceD>(
          'ControlService',
          isLeaf: true,
        );
    _deleteService = _advapi.lookupFunction<_HandleN, _HandleD>(
      'DeleteService',
      isLeaf: true,
    );
    _closeHandle = _advapi.lookupFunction<_HandleN, _HandleD>(
      'CloseServiceHandle',
      isLeaf: true,
    );
  }

  final DynamicLibrary _advapi;
  late final _OpenScManagerD _openManager;
  late final _OpenServiceD _openService;
  late final _QueryStatusExD _queryStatus;
  late final _StartServiceD _startService;
  late final _ControlServiceD _controlService;
  late final _HandleD _deleteService;
  late final _HandleD _closeHandle;

  @override
  ServiceState? query(String name) =>
      _withService(name, _serviceQueryStatus, (service, arena) {
        final buffer = arena.alloc<Uint8>(_serviceStatusProcessSize);
        final needed = arena.alloc<Uint32>(4);
        final ok = _queryStatus(
          service,
          _scStatusProcessInfo,
          buffer,
          _serviceStatusProcessSize,
          needed,
        );
        if (ok == 0) {
          throw Win32Exception('QueryServiceStatusEx($name)', getLastError());
        }
        // dwCurrentState follows dwServiceType.
        return ServiceState.fromCode((buffer + 4).cast<Uint32>().value);
      });

  @override
  void start(String name) => _require(
    name,
    _withService(name, _serviceStart, (service, _) {
      if (_startService(service, 0, nullptr) == 0) {
        final error = getLastError();
        if (error != _errorServiceAlreadyRunning) {
          throw Win32Exception('StartServiceW($name)', error);
        }
      }
      return true;
    }),
  );

  @override
  void stop(String name) => _require(
    name,
    _withService(name, _serviceStop, (service, arena) {
      final status = arena.alloc<Uint8>(_serviceStatusSize);
      if (_controlService(service, _serviceControlStop, status) == 0) {
        final error = getLastError();
        if (error != _errorServiceNotActive) {
          throw Win32Exception('ControlService($name, STOP)', error);
        }
      }
      return true;
    }),
  );

  @override
  void delete(String name) => _require(
    name,
    _withService(name, _delete, (service, _) {
      if (_deleteService(service) == 0) {
        final error = getLastError();
        if (error != _errorServiceMarkedForDelete) {
          throw Win32Exception('DeleteService($name)', error);
        }
      }
      return true;
    }),
  );

  /// Runs [body] with service [name] opened; `null` when it does not exist.
  T? _withService<T>(
    String name,
    int access,
    T Function(int service, NativeArena arena) body,
  ) {
    final arena = NativeArena();
    try {
      final manager = _openManager(nullptr, nullptr, _scManagerConnect);
      if (manager == 0) {
        throw Win32Exception('OpenSCManagerW', getLastError());
      }
      try {
        final service = _openService(manager, arena.utf16(name), access);
        if (service == 0) {
          final error = getLastError();
          if (error == errorServiceDoesNotExist) return null;
          throw Win32Exception('OpenServiceW($name)', error);
        }
        try {
          return body(service, arena);
        } finally {
          _closeHandle(service);
        }
      } finally {
        _closeHandle(manager);
      }
    } finally {
      arena.freeAll();
    }
  }

  static void _require(String name, bool? done) {
    if (done == null) {
      throw Win32Exception('OpenServiceW($name)', errorServiceDoesNotExist);
    }
  }
}
