import 'dart:convert';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';

// Local overrides that would answer for a locked domain without asking the
// local DNS: the hosts file, `/etc/resolver` (macOS), the NRPT (Windows)
// (decision 015, F10, F12). Only the domains of the locked active blocks are
// concerned: a legitimate resolver for any other domain (Tailscale, Docker,
// a corporate VPN) is never touched.

/// [name] in canonical form: trimmed, lowercase, without leading or
/// trailing dots (`.example.com.` → `example.com`).
String canonicalName(String name) {
  var value = name.trim().toLowerCase();
  while (value.startsWith('.')) {
    value = value.substring(1);
  }
  while (value.endsWith('.')) {
    value = value.substring(0, value.length - 1);
  }
  return value;
}

/// Whether the host [name] is one of [domains] or one of their subdomains
/// (a hosts-file entry maps one exact name).
bool isProtectedName(String name, Set<String> domains) {
  final host = canonicalName(name);
  if (host.isEmpty) return false;
  return domains.any((domain) => Domains.covers(domain, host));
}

/// Whether a resolver limited to [namespace] answers for one of [domains]:
/// the namespace is one of them, one of their subdomains, or a parent that
/// covers one (`com` covers `example.com`). The root (`.`, every name) is
/// not a namespace aimed at a domain: it is left alone.
bool targetsProtected(String namespace, Set<String> domains) {
  final zone = canonicalName(namespace);
  if (zone.isEmpty) return false;
  return domains.any(
    (domain) => Domains.covers(domain, zone) || Domains.covers(zone, domain),
  );
}

/// The system hosts file, cleaned of the entries that map a protected
/// domain (decision 015, F10, F12). Everything else stays byte for byte.
final class HostsFile {
  HostsFile({required this.file, required this.backup, this.makeWritable});

  /// `%SystemRoot%\System32\drivers\etc\hosts` (Windows), `/etc/hosts`
  /// (macOS and others).
  factory HostsFile.system({
    required File backup,
    Future<bool> Function(File file)? makeWritable,
  }) =>
      HostsFile(file: systemPath(), backup: backup, makeWritable: makeWritable);

  /// The hosts file the system resolver reads.
  final File file;

  /// Copy of [file] taken before its first modification (data folder),
  /// never overwritten afterwards.
  final File backup;

  /// Called once after a write failure to clear attributes that block
  /// in-place writes (defaults to clearing `+R`, `+H`, `+S` on Windows).
  final Future<bool> Function(File file)? makeWritable;

  static File systemPath() {
    if (!Platform.isWindows) return File('/etc/hosts');
    final root = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    return File('$root\\System32\\drivers\\etc\\hosts');
  }

  /// Removes from [file] the host names of [domains] (and subdomains); a
  /// line left without any name goes away. Returns what was removed
  /// (French), empty when nothing had to change. A missing file is fine.
  Future<List<String>> enforce(Set<String> domains) async {
    if (domains.isEmpty || !file.existsSync()) return const [];
    final bytes = await file.readAsBytes();
    // Latin-1 maps every byte to one character and back: the lines that
    // stay are written exactly as they were, whatever their encoding.
    final text = latin1.decode(bytes);
    final cleaned = cleanHosts(text, domains);
    if (cleaned.removed.isEmpty) return const [];
    if (!backup.existsSync()) {
      await backup.parent.create(recursive: true);
      await backup.writeAsBytes(bytes, flush: true);
    }
    // Written in place: the file keeps its owner and ACLs.
    await _writeInPlace(latin1.encode(cleaned.text));
    // A count only: the logs are readable by every user.
    final message =
        'hosts : ${cleaned.removed.length} entrée(s) visant un domaine '
        'verrouillé retirée(s) (copie d’origine dans ${backup.path})';
    return [message];
  }

  /// Writes [bytes] in place. When Windows attributes (`+R`, `+H`, `+S`)
  /// block the write, clears them via [makeWritable] and retries once.
  Future<void> _writeInPlace(List<int> bytes) async {
    try {
      await file.writeAsBytes(bytes, flush: true);
    } on FileSystemException {
      final unlock = makeWritable ?? _defaultMakeWritable;
      if (unlock == null || !await unlock(file)) rethrow;
      await file.writeAsBytes(bytes, flush: true);
    }
  }

  static Future<bool> Function(File file)? get _defaultMakeWritable =>
      Platform.isWindows ? _clearWindowsReadOnly : null;

  static Future<bool> _clearWindowsReadOnly(File file) async {
    try {
      final result = await Process.run('attrib.exe', [
        '-R',
        '-H',
        '-S',
        file.path,
      ]);
      return result.exitCode == 0;
    } on Object {
      return false;
    }
  }
}

/// [text] without the host names of [domains] (and their subdomains), and
/// the names removed. A line that keeps another name (`127.0.0.1 localhost
/// example.com`) keeps it; a line left with no name is dropped with its
/// line ending. Comments and every other line are kept as they are.
({String text, List<String> removed}) cleanHosts(
  String text,
  Set<String> domains,
) {
  final out = StringBuffer();
  final removed = <String>[];
  var start = 0;
  while (start < text.length) {
    final newline = text.indexOf('\n', start);
    final end = newline < 0 ? text.length : newline + 1;
    final line = text.substring(start, end);
    start = end;

    var body = line;
    var ending = '';
    if (body.endsWith('\n')) {
      ending = body.endsWith('\r\n') ? '\r\n' : '\n';
      body = body.substring(0, body.length - ending.length);
    }
    final hash = body.indexOf('#');
    final content = hash < 0 ? body : body.substring(0, hash);
    final comment = hash < 0 ? '' : body.substring(hash);

    final tokens = RegExp(r'\S+').allMatches(content).toList();
    // The address, then the names it maps.
    final names = tokens.skip(1).toList();
    final hit = [
      for (final name in names)
        if (isProtectedName(name[0]!, domains)) name,
    ];
    if (hit.isEmpty) {
      out.write(line);
      continue;
    }
    removed.addAll(hit.map((m) => m[0]!));
    if (hit.length == names.length) continue; // nothing left to map
    // Drop each hit with the blanks before it; the rest stays as written.
    final kept = StringBuffer();
    var from = 0;
    for (final match in hit) {
      var cut = match.start;
      while (cut > from &&
          (content[cut - 1] == ' ' || content[cut - 1] == '\t')) {
        cut--;
      }
      kept.write(content.substring(from, cut));
      from = match.end;
    }
    kept.write(content.substring(from));
    out
      ..write(kept)
      ..write(comment)
      ..write(ending);
  }
  return (text: out.toString(), removed: removed);
}
