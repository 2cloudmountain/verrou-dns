import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:verroudns_daemon/src/system/windows/win32.dart';
import 'package:verroudns_daemon/src/system/windows/windows_api.dart';

// IP Helper (`iphlpapi.dll`), decision 009 §3: `GetAdaptersAddresses` to list
// the adapters and their DNS servers, `SetInterfaceDnsSettings` (Windows 10
// 2004+) to change them. No process is started, and the output does not
// depend on the language of Windows.

/// Leading fields of `IP_ADAPTER_ADDRESSES_LH` (x64 layout), up to
/// `Ipv6IfIndex`; the rest is never read.
final class _AdapterAddresses extends Struct {
  @Uint32()
  external int length;

  @Uint32()
  external int ifIndex;

  external Pointer<_AdapterAddresses> next;
  external Pointer<Uint8> adapterName;
  external Pointer<Void> firstUnicastAddress;
  external Pointer<Void> firstAnycastAddress;
  external Pointer<Void> firstMulticastAddress;
  external Pointer<_DnsServerAddress> firstDnsServerAddress;
  external Pointer<Uint16> dnsSuffix;
  external Pointer<Uint16> description;
  external Pointer<Uint16> friendlyName;

  @Array(8)
  external Array<Uint8> physicalAddress;

  @Uint32()
  external int physicalAddressLength;

  @Uint32()
  external int flags;

  @Uint32()
  external int mtu;

  @Uint32()
  external int ifType;

  @Int32()
  external int operStatus;

  @Uint32()
  external int ipv6IfIndex;
}

/// `IP_ADAPTER_DNS_SERVER_ADDRESS_XP`.
final class _DnsServerAddress extends Struct {
  @Uint32()
  external int length;

  @Uint32()
  external int reserved;

  external Pointer<_DnsServerAddress> next;

  /// `SOCKET_ADDRESS.lpSockaddr`.
  external Pointer<Uint8> sockaddr;

  @Int32()
  external int sockaddrLength;
}

/// `GUID`, passed by value to `SetInterfaceDnsSettings`.
final class _Guid extends Struct {
  @Uint32()
  external int data1;

  @Uint16()
  external int data2;

  @Uint16()
  external int data3;

  @Array(8)
  external Array<Uint8> data4;
}

/// `DNS_INTERFACE_SETTINGS` (version 1).
final class _DnsInterfaceSettings extends Struct {
  @Uint32()
  external int version;

  @Uint64()
  external int flags;

  external Pointer<Uint16> domain;
  external Pointer<Uint16> nameServer;
  external Pointer<Uint16> searchList;

  @Uint32()
  external int registrationEnabled;

  @Uint32()
  external int registerAdapterName;

  @Uint32()
  external int enableLlmnr;

  @Uint32()
  external int queryAdapterName;

  external Pointer<Uint16> profileNameServer;
}

typedef _GetAdaptersAddressesN = Uint32 Function(
  Uint32 family,
  Uint32 flags,
  Pointer<Void> reserved,
  Pointer<_AdapterAddresses> addresses,
  Pointer<Uint32> size,
);
typedef _GetAdaptersAddressesD = int Function(
  int family,
  int flags,
  Pointer<Void> reserved,
  Pointer<_AdapterAddresses> addresses,
  Pointer<Uint32> size,
);
typedef _SetInterfaceDnsSettingsN = Uint32 Function(
  _Guid guid,
  Pointer<_DnsInterfaceSettings> settings,
);
typedef _SetInterfaceDnsSettingsD = int Function(
  _Guid guid,
  Pointer<_DnsInterfaceSettings> settings,
);

const int _afUnspec = 0;
const int _afInet = 2;
const int _afInet6 = 23;
const int _gaaSkipUnicast = 0x1;
const int _gaaSkipAnycast = 0x2;
const int _gaaSkipMulticast = 0x4;
const int _ifOperStatusUp = 1;
const int _dnsSettingIpv6 = 0x1;
const int _dnsSettingNameServer = 0x2;
const int _dnsInterfaceSettingsVersion1 = 1;

/// [NetworkDns] on the real IP Helper API.
final class Win32NetworkDns implements NetworkDns {
  Win32NetworkDns() : _iphlpapi = DynamicLibrary.open('iphlpapi.dll') {
    _getAdapters = _iphlpapi
        .lookupFunction<_GetAdaptersAddressesN, _GetAdaptersAddressesD>(
          'GetAdaptersAddresses',
        );
  }

  final DynamicLibrary _iphlpapi;
  late final _GetAdaptersAddressesD _getAdapters;

  // Windows 10 2004+ only: looked up on first use.
  late final _SetInterfaceDnsSettingsD _setDns = _iphlpapi
      .lookupFunction<_SetInterfaceDnsSettingsN, _SetInterfaceDnsSettingsD>(
        'SetInterfaceDnsSettings',
      );

  @override
  List<NetworkAdapter> adapters() {
    var capacity = 16 * 1024;
    for (var attempt = 0; attempt < 4; attempt++) {
      final arena = NativeArena();
      try {
        final size = arena.alloc<Uint32>(4)..value = capacity;
        final buffer = arena.alloc<_AdapterAddresses>(capacity);
        final status = _getAdapters(
          _afUnspec,
          _gaaSkipUnicast | _gaaSkipAnycast | _gaaSkipMulticast,
          nullptr,
          buffer,
          size,
        );
        if (status == errorBufferOverflow) {
          capacity = size.value + 1024;
          continue;
        }
        if (status != errorSuccess) {
          throw Win32Exception('GetAdaptersAddresses', status);
        }
        return _read(buffer);
      } finally {
        arena.freeAll();
      }
    }
    throw Win32Exception('GetAdaptersAddresses', errorBufferOverflow);
  }

  List<NetworkAdapter> _read(Pointer<_AdapterAddresses> first) {
    final adapters = <NetworkAdapter>[];
    for (var p = first; p != nullptr; p = p.ref.next) {
      final a = p.ref;
      final servers = <String>[];
      for (var d = a.firstDnsServerAddress; d != nullptr; d = d.ref.next) {
        final address = _sockaddrToString(d.ref.sockaddr);
        if (address != null) servers.add(address);
      }
      adapters.add(
        NetworkAdapter(
          guid: readAscii(a.adapterName),
          friendlyName: readUtf16(a.friendlyName),
          description: readUtf16(a.description),
          ifType: a.ifType,
          isUp: a.operStatus == _ifOperStatusUp,
          dnsServers: servers,
        ),
      );
    }
    return adapters;
  }

  @override
  void setDnsServers(String guid, String nameServers, {required bool ipv6}) {
    final arena = NativeArena();
    try {
      final settings = arena.alloc<_DnsInterfaceSettings>(
        sizeOf<_DnsInterfaceSettings>(),
      );
      settings.ref
        ..version = _dnsInterfaceSettingsVersion1
        ..flags = _dnsSettingNameServer | (ipv6 ? _dnsSettingIpv6 : 0)
        ..nameServer = arena.utf16(nameServers);
      final guidPtr = arena.alloc<_Guid>(sizeOf<_Guid>());
      _writeGuid(guidPtr, guid);
      final status = _setDns(guidPtr.ref, settings);
      if (status != errorSuccess) {
        throw Win32Exception('SetInterfaceDnsSettings($guid)', status);
      }
    } finally {
      arena.freeAll();
    }
  }

  static String? _sockaddrToString(Pointer<Uint8> sockaddr) {
    if (sockaddr == nullptr) return null;
    final family = sockaddr.cast<Uint16>().value;
    if (family == _afInet) {
      return InternetAddress.fromRawAddress(
        Uint8List.fromList((sockaddr + 4).asTypedList(4)),
        type: InternetAddressType.IPv4,
      ).address;
    }
    if (family == _afInet6) {
      return InternetAddress.fromRawAddress(
        Uint8List.fromList((sockaddr + 8).asTypedList(16)),
        type: InternetAddressType.IPv6,
      ).address;
    }
    return null;
  }

  static void _writeGuid(Pointer<_Guid> target, String text) {
    final bytes = parseGuid(text);
    // GUID text is big-endian, like ByteData by default.
    final data = ByteData.sublistView(bytes);
    target.ref
      ..data1 = data.getUint32(0)
      ..data2 = data.getUint16(4)
      ..data3 = data.getUint16(6);
    for (var i = 0; i < 8; i++) {
      target.ref.data4[i] = bytes[8 + i];
    }
  }
}

/// The 16 bytes of `{XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}` in text order.
/// Throws [FormatException] for anything else.
Uint8List parseGuid(String text) {
  final match = RegExp(
    r'^\{?([0-9a-fA-F]{8})-([0-9a-fA-F]{4})-([0-9a-fA-F]{4})-'
    r'([0-9a-fA-F]{4})-([0-9a-fA-F]{12})\}?$',
  ).firstMatch(text);
  if (match == null) throw FormatException('Invalid GUID "$text"');
  final hex = [for (var i = 1; i <= 5; i++) match.group(i)!].join();
  return Uint8List.fromList([
    for (var i = 0; i < 32; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ]);
}
