import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';

// WinSW v2.12.0, decision 007: kept out of git, checked by SHA-256 before
// any use; one copy per service, each with the XML of the same name.

/// SHA-256 of `WinSW-x64.exe` v2.12.0 (decision 007, lowercase hex).
const String kWinswSha256 =
    '05b82d46ad331cc16bdc00de5c6332c1ef818df8ceefcd49c726553209b3a0da';

/// SDDL of both services (decision 007): SYSTEM may do everything;
/// Administrators may query and **start** only (no stop, change, delete,
/// WRITE_DAC or WRITE_OWNER); interactive users and services may query.
const String kServiceSddl =
    'D:(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;SY)(A;;CCLCSWRPLOCRRC;;;BA)'
    '(A;;CCLCSWLOCRRC;;;IU)(A;;CCLCSWLOCRRC;;;SU)';

/// PowerShell arguments that give the registry key of the service [name]
/// the ACL of the SDDL above (decision 015, F7): SYSTEM full control, the
/// Administrators and the Users read only, nothing inherited. The SDDL
/// protects the service object, not its key: an administrator could
/// otherwise set `Start=4` on both services and reboot.
List<String> serviceKeyAclArguments(String name) => [
  '-NoProfile',
  '-NonInteractive',
  '-Command',
  [
    "\$key = 'HKLM:\\SYSTEM\\CurrentControlSet\\Services\\$name';",
    r'$acl = New-Object System.Security.AccessControl.RegistrySecurity;',
    r'$acl.SetAccessRuleProtection($true, $false);',
    r"foreach ($e in @(@('S-1-5-18', 'FullControl'),",
    "  @('S-1-5-32-544', 'ReadKey'), @('S-1-5-32-545', 'ReadKey'))) {",
    r'  $sid = New-Object System.Security.Principal.SecurityIdentifier($e[0]);',
    r'  $acl.AddAccessRule((New-Object',
    r'    System.Security.AccessControl.RegistryAccessRule($sid, $e[1],',
    "    'ContainerInherit', 'None', 'Allow')))",
    '};',
    r'Set-Acl -LiteralPath $key -AclObject $acl -ErrorAction Stop',
  ].join(' '),
];

/// Whether [file] is the expected WinSW binary.
Future<bool> isTrustedWinsw(File file) async {
  if (!file.existsSync()) return false;
  final digest = await sha256.bind(file.openRead()).first;
  return digest.toString() == kWinswSha256;
}

/// The two services and what they run.
enum VerrouService {
  engine,
  guardian;

  String nameIn(WindowsLayout layout) => switch (this) {
    engine => layout.engineService,
    guardian => layout.guardianService,
  };

  String get arguments => switch (this) {
    engine => 'run --service',
    guardian => 'guardian',
  };

  String get description => switch (this) {
    engine => 'VerrouDNS : moteur (DNS local, blocs et verrous).',
    guardian => 'VerrouDNS : gardien (redémarre le moteur s’il est arrêté).',
  };

  /// The other service, which watches this one.
  VerrouService get peer => this == engine ? guardian : engine;
}

/// WinSW v2 configuration of [service]: LocalSystem (the default), automatic
/// start (not delayed: port 53 must be taken early, decision 008), restart
/// 5 s after a failure, logs rolled by size in the data folder.
String winswXml(VerrouService service, WindowsLayout layout) {
  final name = service.nameIn(layout);
  return '''
<service>
  <id>${_xml(name)}</id>
  <name>${_xml(name)}</name>
  <description>${_xml(service.description)}</description>
  <executable>${_xml(layout.installedExecutable)}</executable>
  <arguments>${_xml(service.arguments)}</arguments>
  <startmode>Automatic</startmode>
  <onfailure action="restart" delay="5 sec"/>
  <resetfailure>1 hour</resetfailure>
  <stoptimeout>15 sec</stoptimeout>
  <logpath>${_xml(layout.dataPaths.logs.path)}</logpath>
  <log mode="roll-by-size">
    <sizeThreshold>10240</sizeThreshold>
    <keepFiles>8</keepFiles>
  </log>
</service>
''';
}

String _xml(String text) => text
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');
