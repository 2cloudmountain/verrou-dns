// Manual check of the local DNS server (M3), WITHOUT admin rights and
// without changing anything on the system: it listens on 127.0.0.1 on a high
// port (5354 by default, never below 1024) and nothing points to it unless
// you query it explicitly (nslookup / dig).
//
//   dart run daemon/tool/dns_manual.dart [--port 5354] [--profile <id>]
//       [--block <domain>]...
//
// Without --profile, NextDNS is used without a profile (no filtering).
// --block adds domains to the local filter (default: example.org).
// Keys (then Enter): s = switch upstream, f = local filter on/off,
// c = clear the cache, q = quit.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

Future<void> main(List<String> args) async {
  final options = _parse(args);
  if (options == null) {
    stderr.writeln(
      'Utilisation : dart run daemon/tool/dns_manual.dart '
      '[--port 5354] [--profile <id>] [--block <domaine>]...',
    );
    exitCode = 64;
    return;
  }

  const systemClock = RealSystemClock();
  void onServerTime(DateTime serverTime) {
    final delta = systemClock.now().difference(serverTime);
    stdout.writeln(
      '  heure serveur (en-tête Date) : ${serverTime.toIso8601String()} UTC '
      '= ${serverTime.toLocal()} en heure locale '
      '(écart avec l’horloge système : ${delta.inSeconds} s)',
    );
  }

  final deviceName = nextDnsDeviceName(Platform.localHostname);
  final nextDns = options.profile == null
      ? DohEndpoint(
          label: 'NextDNS (sans profil)',
          url: Uri.parse('https://dns.nextdns.io/dns-query'),
          bootstrapIps: DohEndpoint.nextDnsAnycastIps,
        )
      : DohEndpoint.nextDns(
          profileId: options.profile!,
          deviceName: deviceName,
        );
  final endpoints = [nextDns, DohEndpoint.cloudflare(), DohEndpoint.google()];
  var current = 0;
  var showTime = true;
  DohUpstream upstreamFor(DohEndpoint e) => DohUpstream(
    e,
    onServerTime: (t) {
      if (showTime) {
        showTime = false;
        onServerTime(t);
      }
    },
  );

  final antiBypass = AntiBypassList.parse(
    File.fromUri(Platform.script.resolve('../../assets/anti_bypass.json'))
        .readAsStringSync(),
  );
  final localFilter = DomainSetFilter(options.blocked);
  final resolver = DnsResolver(
    upstream: upstreamFor(endpoints[current]),
    cache: DnsCache(clock: StopwatchMonotonicClock()),
    antiBypass: DomainSetFilter(antiBypass.domains),
    localFilter: localFilter,
    onQuery: (e) => stdout.writeln(
      '  ${e.question ?? '(requête invalide)'} → ${_outcome(e.outcome)} '
      '[${e.upstream}]${e.error == null ? '' : ' : ${e.error}'}',
    ),
  );

  final DnsServer server;
  try {
    server = await DnsServer.bind(
      resolver: resolver,
      addresses: [InternetAddress.loopbackIPv4],
      port: options.port,
    );
  } on SocketException catch (e) {
    stderr.writeln('Impossible d’écouter sur le port ${options.port} : $e');
    exitCode = 1;
    return;
  }

  stdout
    ..writeln('Serveur DNS de test sur 127.0.0.1:${server.port} (UDP et TCP).')
    ..writeln('Amont : ${endpoints[current]}')
    ..writeln('Nom d’appareil NextDNS : $deviceName')
    ..writeln('Filtre local : ${localFilter.domains.join(', ')}')
    ..writeln('Anti-contournement : ${antiBypass.domains.join(', ')}')
    ..writeln()
    ..writeln('Rafraîchissement des IP de bootstrap via le tunnel DoH…');

  final ips = await resolveHostViaUpstream(
    resolver.upstream,
    DohEndpoint.nextDnsHost,
  );
  stdout
    ..writeln(
      '  ${DohEndpoint.nextDnsHost} → '
      '${ips.isEmpty ? 'échec' : ips.map((a) => a.address).join(', ')}',
    )
    ..writeln()
    ..writeln(
      'Touches (puis Entrée) : s = changer d’amont, f = filtre local, '
      'c = vider le cache, q = quitter.',
    );

  await for (final line
      in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    switch (line.trim()) {
      case 's':
        final previous = resolver.upstream;
        current = (current + 1) % endpoints.length;
        showTime = true;
        resolver.switchUpstream(upstreamFor(endpoints[current]));
        previous.close();
        stdout.writeln('Amont : ${endpoints[current]} (cache vidé)');
      case 'f':
        resolver.localFilter = resolver.localFilter == null
            ? localFilter
            : null;
        stdout.writeln(
          'Filtre local '
          '${resolver.localFilter == null ? 'désactivé' : 'activé'}',
        );
      case 'c':
        resolver.cache.clear();
        stdout.writeln('Cache vidé.');
      case 'q':
        await server.close();
        resolver.upstream.close();
        stdout.writeln('Arrêté.');
        exit(0);
    }
  }
}

String _outcome(DnsOutcome outcome) => switch (outcome) {
  DnsOutcome.blockedAntiBypass => 'NXDOMAIN (anti-contournement)',
  DnsOutcome.blockedLocally => 'NXDOMAIN (filtre local)',
  DnsOutcome.blockedByBypassList => 'NXDOMAIN (liste téléchargée)',
  DnsOutcome.cached => 'cache',
  DnsOutcome.forwarded => 'transmis',
  DnsOutcome.upstreamFailed => 'SERVFAIL (amont en échec)',
  DnsOutcome.rejected => 'rejetée',
};

({int port, String? profile, List<String> blocked})? _parse(List<String> args) {
  var port = 5354;
  String? profile;
  final blocked = <String>[];
  for (var i = 0; i < args.length; i++) {
    final value = i + 1 < args.length ? args[i + 1] : null;
    switch (args[i]) {
      case '--port' when value != null:
        final parsed = int.tryParse(value);
        // Never a privileged port, never 53 (CLAUDE.md, safety rule 4).
        if (parsed == null || parsed < 1024 || parsed > 65535) return null;
        port = parsed;
        i++;
      case '--profile' when value != null:
        profile = value;
        i++;
      case '--block' when value != null:
        blocked.add(value);
        i++;
      default:
        return null;
    }
  }
  return (
    port: port,
    profile: profile,
    blocked: blocked.isEmpty ? ['example.org'] : blocked,
  );
}
