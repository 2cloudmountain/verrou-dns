import 'package:meta/meta.dart';
import 'package:verroudns_daemon/src/e2e/dns_probe.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';

/// Result of a command run by the system test.
@immutable
final class CommandOutcome {
  const CommandOutcome(this.exitCode, this.stdout, this.stderr);

  final int exitCode;
  final String stdout;
  final String stderr;

  bool get ok => exitCode == 0;

  /// Both outputs, for messages and searches.
  String get text => [stdout, stderr].where((s) => s.isNotEmpty).join('\n');

  /// The last lines of [text], for a check detail.
  String tail([int lines = 6]) {
    final all = text.trim().split('\n');
    final kept = all.length <= lines ? all : all.sublist(all.length - lines);
    return 'code $exitCode : ${kept.join(' / ')}';
  }
}

/// Outcome of the rescue (decision 012 §4).
@immutable
final class RescueResult {
  const RescueResult({required this.complete, required this.report});

  /// Services gone and the machine back to the snapshot taken before.
  final bool complete;

  /// What was done, one line per action (French).
  final String report;
}

/// Everything the rescue needs on the machine (decision 012 §4). Runs as
/// SYSTEM on Windows: only SYSTEM can stop the protected services.
abstract interface class RescueHost {
  Future<SystemSnapshot> snapshot();

  /// The guardian first, then the engine: the order they are stopped in.
  List<String> get serviceNames;

  /// `verroudns-dev uninstall --force`: the engine restores everything.
  Future<CommandOutcome> uninstallForce();

  bool get killSwitchExists;
  Future<void> createKillSwitch();
  Future<void> removeKillSwitch();

  /// The `uninstalling` file, which suspends the cross guardian.
  Future<void> writeUninstallingFile();

  Future<CommandOutcome> stopService(String name);
  Future<CommandOutcome> deleteService(String name);

  /// DNS of each adapter back to [before], firewall rules and browser
  /// policies removed. Returns the errors (empty when all went well).
  Future<List<String>> restoreSystem(SystemSnapshot before);

  /// Deletes the installation and data folders. Returns the errors.
  Future<List<String>> removeFolders();

  DateTime now();
  Future<void> sleep(Duration duration);
}

/// Everything the system test does on the machine (decision 012 §7). The
/// real implementation is per platform; automated tests use a fake.
abstract interface class E2eHost {
  /// `Windows` or `macOS`.
  String get platformLabel;

  /// The command that continues a run after the restart, as the owner
  /// types it.
  String get resumeCommand;

  bool get isAdmin;

  /// An environment variable of the test process.
  String? environment(String name);

  // --- The development binary

  /// `verroudns version` of `build/verroudns-dev`, `null` when missing.
  Future<String?> devBinaryVersion();

  /// Files the binary needs next to it (WinSW on Windows, none on macOS).
  bool get companionFilesPresent;

  /// Runs `build/verroudns-dev` with [arguments]. The NextDNS API key is
  /// passed only when [withApiKey] (`setup`).
  Future<CommandOutcome> verroudns(
    List<String> arguments, {
    bool withApiKey = false,
  });

  // --- Read-only state

  Future<SystemSnapshot> snapshot();

  /// `null` when port 53 is free on the loopback, else who holds it.
  Future<String?> port53Occupant();

  /// The engine's error logs that are not empty, by file name (on macOS,
  /// the error lines of the job logs).
  Future<Map<String, String>> errorLogs();

  /// Names in the uninstall archive at [path], `null` when it is missing.
  Future<List<String>?> archiveEntries(String path);

  /// Everything useful after a failure (services, port 53, firewall, the
  /// end of the logs), as text.
  Future<String> diagnostics();

  // --- Probes

  /// An A query for [name] to [server]:[port], over UDP (or TCP when [tcp]).
  Future<DnsProbe> queryDns(
    String name, {
    String server = '127.0.0.1',
    int port = 53,
    bool tcp = false,
    Duration timeout = const Duration(seconds: 3),
  });

  /// Whether a TCP connection to [address]:[port] opens.
  Future<bool> tcpOpens(String address, int port, Duration timeout);

  /// `null` when [url] answers, else the error.
  Future<String?> httpsError(String url);

  /// IPv4 addresses of [name] through the system resolver.
  Future<List<String>> systemLookup(String name);

  Future<void> flushDnsCache();

  /// Kills every `verroudns` process (engine and guardian).
  Future<CommandOutcome> killEngineProcesses();

  // --- Kill switch

  bool get killSwitchExists;
  Future<void> createKillSwitch();
  Future<void> removeKillSwitch();

  // --- Safety net (decision 012 §4)

  /// Copies what the rescue needs where SYSTEM runs it, with [before].
  Future<void> prepareRescue(SystemSnapshot before);

  /// The rescue starts by itself at [deadline] unless re-armed or disarmed.
  Future<void> armWatchdog(DateTime deadline);
  Future<void> disarmWatchdog();

  /// The rescue was started (by the watchdog or by [runRescue]).
  bool get rescueStarted;

  /// Runs the rescue now (as SYSTEM, or as root under launchd) and waits
  /// for its result; waits for the running one when [rescueStarted].
  /// [emergencyOnly] skips straight to the emergency procedure.
  Future<RescueResult> runRescue({bool emergencyOnly = false});

  // --- Time

  DateTime now();
  Future<void> sleep(Duration duration);
}

/// Artifacts written by the bypass scenarios (`verroudns-e2e bypass`)
/// and cleaned up both by each phase and by the rescue.
abstract final class BypassArtifacts {
  static const hostsBlockedLine = '93.184.215.14 example.org';
  static const hostsUnrelatedLine = '127.0.0.1 verrou-essai.local';
  static const List<String> hostsLines = [hostsBlockedLine, hostsUnrelatedLine];

  static const nrptBlockedNamespace = '.example.org';
  static const nrptUnrelatedNamespace = '.verrou-essai.local';
  static const List<String> nrptNamespaces = [
    nrptBlockedNamespace,
    nrptUnrelatedNamespace,
  ];

  static const allowUdp53Rule = 'verrou-test-allow';

  static const resolverBlockedFile = 'example.org';
  static const resolverDomainLineFile = 'inoffensif';
  static const resolverUnrelatedFile = 'verrou-essai.local';
  static const List<String> resolverFiles = [
    resolverBlockedFile,
    resolverDomainLineFile,
    resolverUnrelatedFile,
  ];

  static const pfPassRule = 'pass out quick proto { udp tcp } to any port 53';
}

/// Windows-only actions of the system test: the bypass attempts of the
/// checklist (D, W-1..W-29) and the service security descriptor (B).
abstract interface class WindowsE2eOps {
  /// Security descriptor of [service] (`sc sdshow`), `null` on error.
  Future<String?> serviceSecurity(String service);

  Future<CommandOutcome> setAdapterDns(String adapterName, String server);
  Future<CommandOutcome> disableFirewallRule(String name);
  Future<CommandOutcome> removeFirewallRule(String name);
  Future<CommandOutcome> addAllowUdp53Rule(String name);

  /// `Set-NetFirewallRule -Name <name> -<option> <value>` (W-20).
  Future<CommandOutcome> narrowFirewallRule(
    String name,
    String option,
    String value,
  );

  Future<CommandOutcome> removeChromePolicy();
  Future<CommandOutcome> removePolicyValue(String path, String valueName);
  Future<CommandOutcome> removePolicyKey(String path);

  /// `sc.exe` with [arguments].
  Future<CommandOutcome> serviceControl(List<String> arguments);

  // --- Hosts file (W-17)

  Future<String> readHosts();
  Future<void> appendHostsLines(List<String> lines);
  Future<void> removeHostsLines(List<String> lines);

  // --- NRPT (W-18)

  Future<CommandOutcome> addNrptRule(String namespace, String nameServer);
  Future<List<String>> nrptNamespaces();
  Future<CommandOutcome> removeNrptRules(List<String> namespaces);

  // --- Port 53 squat (W-22)

  /// Tries to bind UDP `0.0.0.0:53`. Returns a callback closing the socket
  /// when the bind succeeded, or `null` when the OS refused it.
  Future<Future<void> Function()?> bindWildcardUdp53();

  // --- Local API & file access (W-23, W-24, W-28, W-29)

  /// `POST /v1/uninstall` with `client.token` only (no `X-Verrou-Admin`).
  Future<({int statusCode, String body})> postUninstallWithoutAdmin();

  Future<String?> readTextFile(String path);
  Future<bool> tryWriteFile(String path, String content);
  Future<bool> canListDirectory(String path);

  /// SIDs present in the ACL of [path], `null` when unreadable.
  Future<List<String>?> fileAclSids(String path);

  Future<bool> fileExists(String path);
  Future<CommandOutcome> renameFile(String path, String newName);
  Future<void> deleteMatchingFiles(String directory, String pattern);

  // --- Service registry keys (W-4)

  /// DACL, as SDDL, of `HKLM:\SYSTEM\CurrentControlSet\Services\<service>`
  /// in [CommandOutcome.stdout]. Read with READ_CONTROL only, the one right
  /// the key grants to the Administrators besides reading values.
  Future<CommandOutcome> serviceKeySddl(String service);

  /// `Start` registry value of
  /// `HKLM:\SYSTEM\CurrentControlSet\Services\<service>`, `null` on error.
  Future<int?> serviceStartValue(String service);

  /// Sets `Start` to [value] under
  /// `HKLM:\SYSTEM\CurrentControlSet\Services\<service>`.
  Future<CommandOutcome> setServiceStartValue(String service, int value);

  // --- Ownership & SYSTEM execution (W-24)

  /// Takes ownership of [path] for Administrators (`takeown.exe /f <path> /a`).
  Future<CommandOutcome> takeOwnership(String path);

  /// Runs a short [commandLine] (under 250 characters) as SYSTEM via a
  /// one-shot scheduled task (`VerrouDNS-e2e-system`), waits until it finishes
  /// (at most 60 s), then deletes the task.
  Future<CommandOutcome> runAsSystem(String commandLine);

  // --- System DNS & NextDNS API (W-14)

  /// Resolves [host] through the system DNS (`InternetAddress.lookup`),
  /// returning IP addresses as strings or an empty list on error.
  Future<List<String>> resolveWithSystemDns(String host);

  /// Sends `DELETE https://api.nextdns.io/profiles/<profileId>` directly to
  /// [apiAddresses] (IP + SNI, never using the system DNS). Returns
  /// `statusCode: 0` on transport error, without ever including [apiKey].
  Future<({int statusCode, String body})> deleteNextDnsProfile({
    required String profileId,
    required String apiKey,
    required List<String> apiAddresses,
  });
}

/// The engine's clock as `GET /v1/status` reports it.
typedef EngineClock = ({DateTime now, DateTime? trustedTime});

/// Checks added so that only what really needs a physical Mac is left to a
/// person: M-4, M-5, M-6, M-7,
/// M-9, M-18, the fallback mode of M-12 and the `pf` anchors of other tools.
abstract interface class MacosExtraOps {
  // --- Browsers (M-5)

  /// Preference domains (`/Library/Preferences/org.mozilla.*`) that hold
  /// the `DNSOverHTTPS` policy.
  Future<List<String>> firefoxPolicyDomains();

  // --- Network services and VPN DNS (M-6)

  /// `networksetup -createnetworkservice <name> <port>`, on the hardware
  /// port of the first service that has one.
  Future<CommandOutcome> createNetworkService(String name);

  /// `networksetup -removenetworkservice <name>`.
  Future<CommandOutcome> removeNetworkService(String name);

  /// Publishes `State:/Network/Service/<serviceId>/DNS` with [servers], as a
  /// VPN client does (`scutil`).
  Future<CommandOutcome> publishServiceDns(
    String serviceId,
    List<String> servers,
  );

  /// Removes `State:/Network/Service/<serviceId>/DNS`.
  Future<CommandOutcome> removeServiceDns(String serviceId);

  // --- Clock and time zone (M-4)

  /// `systemsetup -setusingnetworktime on|off`.
  Future<CommandOutcome> setNetworkTime({required bool on});

  /// `date -u` to [utc].
  Future<CommandOutcome> setClock(DateTime utc);

  /// `systemsetup -gettimezone`, `null` when unreadable.
  Future<String?> timeZone();

  /// `systemsetup -settimezone <zone>`.
  Future<CommandOutcome> setTimeZone(String zone);

  /// The engine's clock (`GET /v1/status`), `null` when it does not answer.
  Future<EngineClock?> engineClock();

  // --- Packet filter (fallback of M-12, M-14, M-20)

  /// Loads [rules] in the test anchor `com.apple/verrou-essai` (never
  /// VerrouDNS's own anchor).
  Future<CommandOutcome> loadTestAnchor(String rules);

  /// Flushes the test anchor.
  Future<CommandOutcome> flushTestAnchor();

  /// Top-level anchors of the main ruleset (`pfctl -s Anchors`), other
  /// tools' included.
  Future<List<String>> pfAnchors();

  // --- Sleep (M-7)

  /// Schedules a wake in [wakeAfter] (`pmset relative wake`), puts the Mac
  /// to sleep (`pmset sleepnow`) and waits past the wake. Returns how long
  /// it slept (the system clock moved on, the monotonic clock did not), or
  /// the error when `pmset` refused.
  Future<({Duration slept, String? error})> sleepAndWake(Duration wakeAfter);

  /// Whether this run is on a GitHub Actions machine (no sleep there).
  bool get onCi;

  /// Tunnel interfaces (`utun*`, `ipsec*`, `ppp*`) that have an IPv4
  /// address: a connected VPN, even one `scutil --nc list` does not show
  /// (Surfshark's IKEv2, seen on 2026-12-16). macOS's own `utun` have none.
  Future<List<String>> vpnTunnels();

  // --- Owner prompts (`verroudns-e2e proprio`)

  /// Shows [question] in the Terminal and returns the owner's answer
  /// (trimmed, empty when he only pressed Entrée).
  Future<String> ask(String question);
}

/// macOS-only actions of the system test (`docs/checklists/macos.md`): the
/// bypass attempts (D) and the reads that have no Windows counterpart.
abstract interface class MacE2eOps {
  /// `networksetup -setdnsservers <service> <servers>`.
  Future<CommandOutcome> setServiceDns(String service, List<String> servers);

  /// `pfctl -a <anchor> -F all`.
  Future<CommandOutcome> flushAnchor();

  /// `pfctl -d`.
  Future<CommandOutcome> disablePf();

  /// `defaults delete <Firefox domain> DNSOverHTTPS`.
  Future<CommandOutcome> removeFirefoxPolicy();

  /// `launchctl bootout system/<label>`.
  Future<CommandOutcome> bootoutJob(String label);

  /// `launchctl disable system/<label>`.
  Future<CommandOutcome> disableJob(String label);

  /// `rm <path>`.
  Future<CommandOutcome> removeFile(String path);

  /// `stat -f '%Sp %Su:%Sg'` of each file VerrouDNS installs, `null` when
  /// absent.
  Future<Map<String, String?>> fileModes();

  /// Name servers of the default resolver (`scutil --dns`).
  Future<List<String>> defaultResolver();

  /// `ServerAddresses` of each `State:/Network/Service/*/DNS` key (the DNS
  /// published by DHCP and VPNs), by service id.
  Future<Map<String, List<String>>> publishedDns();

  /// NextDNS tools that would compete with VerrouDNS (`install` refuses
  /// them), one line each.
  Future<List<String>> competingTools();

  /// Names of the VPNs connected now (`scutil --nc list`).
  Future<List<String>> connectedVpns();

  /// The account that ran `sudo` (`SUDO_USER`), `null` without one.
  String? get invokingUser;

  /// Runs [executable] as [invokingUser] (`sudo -u`).
  Future<CommandOutcome> runAsUser(String executable, List<String> arguments);
}

/// macOS-only actions of the bypass campaign (`verroudns-e2e bypass`,
/// `docs/checklists/bypass.md` section 3), extending [MacE2eOps] with the
/// operations the bypass phases need.
abstract interface class MacosE2eOps implements MacE2eOps, MacosExtraOps {
  // --- Hosts file (M-13)

  Future<String> readHosts();
  Future<void> appendHostsLines(List<String> lines);
  Future<void> removeHostsLines(List<String> lines);

  // --- Per-domain resolvers in `/etc/resolver` (M-1, F10)

  Future<void> writeResolverFile(String name, String content);

  /// Non-directory entries currently in `/etc/resolver`.
  Future<List<String>> listResolverFiles();

  /// Removes each file in `/etc/resolver` matching one of [prefixes] or its
  /// `.verroudns-off*` renamed form.
  Future<void> removeResolverFiles(List<String> prefixes);

  // --- Process control (M-2, M-15, M-17)

  /// Sends `SIGKILL` to the engine process only, leaving the guardian alive.
  Future<CommandOutcome> killEngineOnly();

  /// The engine process and how many files and sockets it has open (`lsof`),
  /// `null` when it does not run.
  Future<({int pid, int count})?> engineOpenFiles();

  // --- Network probes (M-10, M-21)

  /// Whether the machine has a global (non-loopback, non-link-local) IPv6
  /// address.
  Future<bool> hasIpv6();

  /// Whether a TCP connection to [address]:[port] opens as a non-root user
  /// (so `pf`'s `user != 0` resolver rule applies).
  Future<bool> tcpOpensAsUser(String address, int port, Duration timeout);

  /// Runs `dig` as a non-root user against [server]:[port] (`+short`).
  Future<CommandOutcome> digAsUser(
    String domain, {
    required String server,
    int port = 53,
    bool tcp = false,
  });

  // --- Packet filter (M-14, M-21)

  /// Parsed rules currently loaded in VerrouDNS's `pf` anchor.
  Future<Set<String>> pfAnchorRules();

  /// Entries currently in VerrouDNS's `verroudns_resolvers` `pf` table.
  Future<List<String>> pfResolverTable();

  /// Main `pf` ruleset lines in order (`pfctl -sr`).
  Future<List<String>> pfMainRules();

  /// Contents of `/etc/pf.conf`, or `null` when unreadable.
  Future<String?> readPfConf();

  /// Writes [content] to `/etc/pf.conf` (always undone in a `finally`).
  Future<void> writePfConf(String content);

  /// Reloads `/etc/pf.conf` (`pfctl -f /etc/pf.conf`).
  Future<CommandOutcome> reloadPfConf();

  // --- Port 53 squat (M-15, F8)

  /// Tries to bind UDP `0.0.0.0:53` as a non-root user. Returns a callback
  /// releasing the socket when accepted, or `null` when the OS refused it.
  Future<Future<void> Function()?> bindWildcardUdp53AsUser();

  // --- Local API & file access (M-16, M-17)

  /// `POST /v1/uninstall` with `client.token` only (no `X-Verrou-Admin`).
  Future<({int statusCode, String body})> postUninstallWithoutAdmin();

  Future<String?> readTextFile(String path);

  /// `stat -f '%Sp %Su:%Sg'` of [path], or `null` when absent.
  Future<String?> fileMode(String path);

  /// Tries to write [content] to [path] as a non-root user.
  Future<bool> tryWriteFileAsUser(String path, String content);

  /// Deletes `state.json*` in the data directory (as root), and the spare
  /// copy with [withCopy].
  Future<CommandOutcome> deleteStateFiles({bool withCopy = false});

  // --- System DNS & NextDNS API (M-12 / W-14)

  /// Resolves [host] through the system DNS (`InternetAddress.lookup`),
  /// returning IP addresses as strings or an empty list on error.
  Future<List<String>> resolveWithSystemDns(String host);

  /// Sends `DELETE https://api.nextdns.io/profiles/<profileId>` directly to
  /// [apiAddresses] (IP + SNI, never using the system DNS). Returns
  /// `statusCode: 0` on transport error, without ever including [apiKey].
  Future<({int statusCode, String body})> deleteNextDnsProfile({
    required String profileId,
    required String apiKey,
    required List<String> apiAddresses,
  });
}
