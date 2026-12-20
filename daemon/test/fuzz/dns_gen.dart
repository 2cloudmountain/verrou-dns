/// Random DNS messages for the robustness tests: valid queries and responses,
/// mutated ones and pathological ones (compression loops, huge counts...).
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'fuzz_harness.dart';

const _labelChars =
    'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_';

/// Names often used by the generators, so filters and caches get hits.
const fuzzKnownNames = [
  'example.com',
  'www.example.com',
  'blocked.test',
  'a.b.blocked.test',
  'BLOCKED.test',
  'dns.google',
  'mozilla.cloudflare-dns.com',
  'youtube.com',
];

/// A random name: a known one, or random labels.
String randomName(Random r) {
  if (r.chance(0.5)) return r.pick(fuzzKnownNames);
  final labels = r.range(0, 5);
  return [
    for (var i = 0; i < labels; i++)
      r.text(r.range(1, r.chance(0.05) ? 63 : 12), alphabet: _labelChars),
  ].join('.');
}

/// Wire form of [name] (no compression).
List<int> encodeName(String name) => [
  if (name.isNotEmpty)
    for (final label in name.split('.')) ...[label.length, ...label.codeUnits],
  0,
];

List<int> u16(int v) => [(v >> 8) & 0xFF, v & 0xFF];

List<int> u32(int v) => [
  (v >> 24) & 0xFF,
  (v >> 16) & 0xFF,
  (v >> 8) & 0xFF,
  v & 0xFF,
];

int randomType(Random r) => r.chance(0.7)
    ? r.pick(const [1, 28, 5, 15, 16, 65, 255])
    : r.nextInt(65536);

/// A valid query, sometimes with an EDNS OPT record.
Uint8List validQuery(Random r, {String? name}) {
  final query = buildQuery(
    name ?? randomName(r),
    randomType(r),
    id: r.nextInt(65536),
  );
  if (r.chance(0.3)) {
    final udpSize = r.pick([0, 511, 512, 1232, 4096, 65535, r.nextInt(65536)]);
    final out = Uint8List.fromList([
      ...query,
      0,
      ...u16(DnsType.opt),
      ...u16(udpSize),
      0,
      0,
      if (r.chance(0.5)) 0x80 else 0,
      0,
      ...u16(0),
    ]);
    out[11] = 1; // ARCOUNT.
    return out;
  }
  return query;
}

/// A random record (name compressed to the question or not).
List<int> _record(Random r, {required int type, int? ttl}) {
  final name = r.chance(0.6) ? [0xC0, 0x0C] : encodeName(randomName(r));
  final rdata = switch (type) {
    1 => r.bytes(4),
    28 => r.bytes(16),
    5 => encodeName(randomName(r)),
    6 => [0, 0, for (var i = 0; i < 5; i++) ...u32(r.nextInt(1 << 32))],
    _ => r.bytes(r.range(0, 40)),
  };
  return [
    ...name,
    ...u16(type),
    ...u16(1),
    ...u32(ttl ?? r.pick([0, 1, 60, 300, 86400, 0x7FFFFFFF, 0xFFFFFFFF])),
    ...u16(rdata.length),
    ...rdata,
  ];
}

/// A valid response to [query] (same ID and question) with random records.
Uint8List validResponse(Random r, Uint8List query, {int? rcode}) {
  final parsed = DnsQuery.parse(query);
  final answers = r.range(0, 6);
  final authority = r.range(0, 2);
  final additional = r.range(0, 2);
  final big = r.chance(0.1);
  final body = <int>[
    for (var i = 0; i < answers + (big ? 120 : 0); i++)
      ..._record(r, type: r.pick(const [1, 28, 5, 16])),
    for (var i = 0; i < authority; i++) ..._record(r, type: 6),
    for (var i = 0; i < additional; i++) ..._record(r, type: 1),
  ];
  return Uint8List.fromList([
    ...query.sublist(0, 2),
    0x81,
    0x80 | (rcode ?? r.pick([0, 0, 0, 2, 3, 5])),
    ...u16(1),
    ...u16(answers + (big ? 120 : 0)),
    ...u16(authority),
    ...u16(additional),
    ...query.sublist(dnsHeaderLength, parsed.questionEnd),
    ...body,
  ]);
}

/// Pathological messages: compression loops, pointers out of range, huge
/// counts, labels of reserved types, over-long names.
Uint8List pathological(Random r) {
  final header = [
    ...u16(r.nextInt(65536)),
    if (r.chance(0.5)) 0x01 else 0x81,
    0,
    ...u16(r.chance(0.8) ? 1 : r.nextInt(65536)),
    ...u16(r.chance(0.5) ? 0 : r.nextInt(65536)),
    ...u16(r.chance(0.5) ? 0 : r.nextInt(65536)),
    ...u16(r.chance(0.5) ? 0 : r.nextInt(65536)),
  ];
  final name = switch (r.nextInt(9)) {
    // Pointer to itself.
    0 => [0xC0, 0x0C],
    // Two pointers to each other.
    1 => [0xC0, 0x0E, 0xC0, 0x0C],
    // A label then a pointer back to the start of the name.
    2 => [3, 0x61, 0x62, 0x63, 0xC0, 0x0C],
    // Pointer past the end.
    3 => [0xFF, 0xFF],
    // Pointer into the header.
    4 => [0xC0, r.nextInt(12)],
    // Reserved label types 0x40 and 0x80.
    5 => [0x40 | r.nextInt(64), 0x61, 0],
    6 => [0x80 | r.nextInt(64), 0x61, 0],
    // Name longer than 255 bytes.
    7 => [
      for (var i = 0; i < 6; i++) ...[63, ...List.filled(63, 0x61)],
      0,
    ],
    // Label longer than the message.
    _ => [63, 0x61, 0x62],
  };
  return Uint8List.fromList([
    ...header,
    ...name,
    if (r.chance(0.7)) ...[...u16(randomType(r)), ...u16(1)],
    if (r.chance(0.3)) ...r.bytes(r.range(0, 30)),
  ]);
}

/// [bytes] with random damage: bit flips, byte changes, truncation, random
/// tail, duplicated chunks, header counts changed.
Uint8List mutate(Random r, Uint8List bytes) {
  final out = bytes.toList();
  final edits = r.range(1, 4);
  for (var e = 0; e < edits; e++) {
    switch (r.nextInt(7)) {
      case 0 when out.isNotEmpty:
        out[r.nextInt(out.length)] ^= 1 << r.nextInt(8);
      case 1 when out.isNotEmpty:
        out[r.nextInt(out.length)] = r.nextInt(256);
      case 2 when out.isNotEmpty:
        out.length = r.nextInt(out.length);
      case 3:
        out.addAll(r.bytes(r.range(1, 32)));
      case 4 when out.length > 2:
        final start = r.nextInt(out.length - 1);
        final end = r.range(start + 1, out.length);
        out.insertAll(r.nextInt(out.length), out.sublist(start, end));
      case 5 when out.length >= 12:
        final at = 4 + 2 * r.nextInt(4);
        out[at] = r.nextInt(256);
        out[at + 1] = r.nextInt(256);
      case 6 when out.length > 12:
        // A compression pointer somewhere after the header.
        final at = r.range(12, out.length - 1);
        out[at] = 0xC0 | r.nextInt(64);
      default:
        out.add(r.nextInt(256));
    }
  }
  return Uint8List.fromList(out);
}

/// Any message: valid, mutated, pathological or pure noise.
Uint8List anyQueryMessage(Random r) => switch (r.nextInt(5)) {
  0 => validQuery(r),
  1 || 2 => mutate(r, validQuery(r)),
  3 => pathological(r),
  _ => Uint8List.fromList(r.bytes(r.range(0, r.chance(0.1) ? 600 : 40))),
};

/// Any response-like message for [query].
Uint8List anyResponseMessage(Random r, Uint8List query) =>
    switch (r.nextInt(5)) {
      0 || 1 => validResponse(r, query),
      2 || 3 => mutate(r, validResponse(r, query)),
      _ => pathological(r),
    };
