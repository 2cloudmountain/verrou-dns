/// Minimal DNS wire format support (RFC 1035, RFC 6891 for EDNS).
///
/// The local server does not build answers itself: it forwards queries and
/// only needs to read the question, read and rewrite TTLs, and build error,
/// blocked and truncated responses. Pure Dart, no `dart:io`.
library;

import 'dart:typed_data';

import 'package:meta/meta.dart';

/// Response codes used by the local server.
abstract final class DnsRcode {
  static const int noError = 0;
  static const int formErr = 1;
  static const int servFail = 2;
  static const int nxDomain = 3;
  static const int notImp = 4;
  static const int refused = 5;
}

/// Record types the server needs to recognize.
abstract final class DnsType {
  static const int a = 1;
  static const int soa = 6;
  static const int aaaa = 28;
  static const int opt = 41;
}

/// Size of the fixed DNS header.
const int dnsHeaderLength = 12;

/// Classic UDP payload limit without EDNS.
const int dnsClassicUdpSize = 512;

/// A malformed DNS message.
final class DnsFormatException implements Exception {
  DnsFormatException(this.message);

  final String message;

  @override
  String toString() => 'DnsFormatException: $message';
}

/// The single question of a message.
@immutable
final class DnsQuestion {
  const DnsQuestion({required this.name, required this.type, this.klass = 1});

  /// Lowercase ASCII, no trailing dot; empty string for the root.
  final String name;
  final int type;
  final int klass;

  @override
  bool operator ==(Object other) =>
      other is DnsQuestion &&
      other.name == name &&
      other.type == type &&
      other.klass == klass;

  @override
  int get hashCode => Object.hash(name, type, klass);

  @override
  String toString() => '$name type=$type class=$klass';
}

/// A parsed query: header fields, the question and the EDNS options the
/// server cares about.
final class DnsQuery {
  DnsQuery._({
    required this.bytes,
    required this.id,
    required this.question,
    required this.questionEnd,
    required this.recursionDesired,
    required this.checkingDisabled,
    required this.hasEdns,
    required this.dnssecOk,
    required this.udpPayloadSize,
  });

  /// Parses a query. Throws [DnsFormatException] when it is not a standard
  /// query with exactly one question.
  factory DnsQuery.parse(Uint8List bytes) {
    final reader = _Reader(bytes);
    if (bytes.length < dnsHeaderLength) {
      throw DnsFormatException('message too short');
    }
    final id = reader.u16(0);
    final flags = reader.u16(2);
    if (flags & 0x8000 != 0) throw DnsFormatException('not a query (QR=1)');
    if ((flags >> 11) & 0xF != 0) throw DnsFormatException('opcode not QUERY');
    final qdCount = reader.u16(4);
    final anCount = reader.u16(6);
    final nsCount = reader.u16(8);
    final arCount = reader.u16(10);
    if (qdCount != 1) throw DnsFormatException('expected one question');

    // No compression in the question of a query: a pointer could only point
    // into the header (or forward, which RFC 1035 does not allow), and the
    // header and question copied in our answers would then be malformed.
    final (name, afterName) = reader.name(
      dnsHeaderLength,
      allowPointers: false,
    );
    final type = reader.u16(afterName);
    final klass = reader.u16(afterName + 2);
    final questionEnd = afterName + 4;

    var hasEdns = false;
    var dnssecOk = false;
    var udpPayloadSize = dnsClassicUdpSize;
    var offset = questionEnd;
    final records = anCount + nsCount + arCount;
    for (var i = 0; i < records; i++) {
      final record = reader.record(offset);
      if (record.type == DnsType.opt && i >= anCount + nsCount) {
        // OPT: CLASS holds the UDP payload size, TTL the extended flags.
        hasEdns = true;
        udpPayloadSize = record.klass < dnsClassicUdpSize
            ? dnsClassicUdpSize
            : record.klass;
        dnssecOk = reader.u16(record.ttlOffset + 2) & 0x8000 != 0;
      }
      offset = record.end;
    }

    return DnsQuery._(
      // Without what follows the last record: a server may refuse the query
      // for it, and would then pass for unreachable.
      bytes: offset == bytes.length
          ? bytes
          : Uint8List.sublistView(bytes, 0, offset),
      id: id,
      question: DnsQuestion(name: name, type: type, klass: klass),
      questionEnd: questionEnd,
      recursionDesired: flags & 0x0100 != 0,
      checkingDisabled: flags & 0x0010 != 0,
      hasEdns: hasEdns,
      dnssecOk: dnssecOk,
      udpPayloadSize: udpPayloadSize,
    );
  }

  /// The message, up to its last record.
  final Uint8List bytes;
  final int id;
  final DnsQuestion question;

  /// Offset just after the question section.
  final int questionEnd;
  final bool recursionDesired;
  final bool checkingDisabled;

  /// Whether the query has an OPT record: only then may the answer have one.
  final bool hasEdns;
  final bool dnssecOk;

  /// UDP payload size announced by the client (EDNS), at least 512.
  final int udpPayloadSize;

  /// A response with only the header and the question, and [rcode]. Used for
  /// blocked names (NXDOMAIN), upstream failures (SERVFAIL), etc.
  Uint8List emptyResponse(int rcode) {
    final out = Uint8List(questionEnd)
      ..setRange(0, questionEnd, bytes)
      ..[2] =
          0x80 | // QR
          (recursionDesired ? 0x01 : 0)
      ..[3] =
          0x80 | // RA
          (checkingDisabled ? 0x10 : 0) |
          (rcode & 0xF);
    _setCounts(out, qd: 1, an: 0, ns: 0, ar: 0);
    return out;
  }
}

/// What the cache and the server need to know about a response.
final class DnsResponseInfo {
  DnsResponseInfo._({
    required this.rcode,
    required this.truncated,
    required this.question,
    required this.questionEnd,
    required this.answerCount,
    required this.ttlOffsets,
    required this.minTtl,
    required this.negativeTtl,
  });

  /// Parses a response. Throws [DnsFormatException] when malformed.
  factory DnsResponseInfo.parse(Uint8List bytes) {
    final reader = _Reader(bytes);
    if (bytes.length < dnsHeaderLength) {
      throw DnsFormatException('message too short');
    }
    final flags = reader.u16(2);
    if (flags & 0x8000 == 0) throw DnsFormatException('not a response');
    final qdCount = reader.u16(4);
    final anCount = reader.u16(6);
    final nsCount = reader.u16(8);
    final arCount = reader.u16(10);
    if (qdCount != 1) throw DnsFormatException('expected one question');

    // Same rule as for queries: our truncated answers copy the header and
    // the question, so the question must not point into the header.
    final (name, afterName) = reader.name(
      dnsHeaderLength,
      allowPointers: false,
    );
    final question = DnsQuestion(
      name: name,
      type: reader.u16(afterName),
      klass: reader.u16(afterName + 2),
    );
    final questionEnd = afterName + 4;

    final ttlOffsets = <int>[];
    int? minTtl;
    int? negativeTtl;
    var offset = questionEnd;
    for (var i = 0; i < anCount + nsCount + arCount; i++) {
      final record = reader.record(offset);
      offset = record.end;
      if (record.type == DnsType.opt) continue; // TTL field = EDNS flags.
      ttlOffsets.add(record.ttlOffset);
      final ttl = reader.u32(record.ttlOffset);
      if (i < anCount + nsCount) {
        minTtl = minTtl == null || ttl < minTtl ? ttl : minTtl;
      }
      final isAuthority = i >= anCount && i < anCount + nsCount;
      if (isAuthority && record.type == DnsType.soa && record.rdLength >= 4) {
        // RFC 2308: negative TTL = min(SOA TTL, SOA MINIMUM).
        final minimum = reader.u32(record.end - 4);
        negativeTtl = minimum < ttl ? minimum : ttl;
      }
    }
    if (offset != bytes.length) {
      throw DnsFormatException('trailing bytes after the last record');
    }

    return DnsResponseInfo._(
      rcode: flags & 0xF,
      truncated: flags & 0x0200 != 0,
      question: question,
      questionEnd: questionEnd,
      answerCount: anCount,
      ttlOffsets: List.unmodifiable(ttlOffsets),
      minTtl: minTtl,
      negativeTtl: negativeTtl,
    );
  }

  final int rcode;
  final bool truncated;
  final DnsQuestion question;
  final int questionEnd;
  final int answerCount;

  /// Offsets of the TTL fields of every record except OPT.
  final List<int> ttlOffsets;

  /// Smallest TTL of the answer and authority sections, if any record.
  final int? minTtl;

  /// Negative caching TTL from the SOA of the authority section, if any.
  final int? negativeTtl;
}

/// Returns a copy of [message], an answer to the same question as [query],
/// with the ID and the question exactly as [query] wrote them: some clients
/// check that the letter case comes back.
Uint8List answerFor(DnsQuery query, Uint8List message) => withId(
  message,
  query.id,
)..setRange(dnsHeaderLength, query.questionEnd, query.bytes, dnsHeaderLength);

/// Returns a copy of [message] with its ID set to [id].
Uint8List withId(Uint8List message, int id) {
  final out = Uint8List.fromList(message);
  out[0] = (id >> 8) & 0xFF;
  out[1] = id & 0xFF;
  return out;
}

/// Returns a copy of [response] where every TTL is replaced by
/// `transform(ttl)` (clamped to 0..2^31-1). OPT records are untouched.
Uint8List withTtls(
  Uint8List response,
  DnsResponseInfo info,
  int Function(int ttl) transform,
) {
  final out = Uint8List.fromList(response);
  final data = ByteData.sublistView(out);
  for (final offset in info.ttlOffsets) {
    final ttl = transform(data.getUint32(offset)).clamp(0, 0x7FFFFFFF);
    data.setUint32(offset, ttl);
  }
  return out;
}

/// Header and question only, with the TC flag: tells a UDP client to retry
/// over TCP because the full response does not fit.
Uint8List truncatedResponse(Uint8List response, DnsResponseInfo info) {
  final out = Uint8List(info.questionEnd)
    ..setRange(0, info.questionEnd, response);
  out[2] |= 0x02; // TC
  _setCounts(out, qd: 1, an: 0, ns: 0, ar: 0);
  return out;
}

/// Builds a standard recursive query (used to refresh bootstrap IPs through
/// the upstream itself, and by tests).
Uint8List buildQuery(String name, int type, {int id = 0}) {
  final builder = BytesBuilder()
    ..add([(id >> 8) & 0xFF, id & 0xFF, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]);
  if (name.isNotEmpty) {
    for (final label in name.split('.')) {
      if (label.isEmpty || label.length > 63) {
        throw ArgumentError.value(name, 'name', 'invalid label');
      }
      builder
        ..addByte(label.length)
        ..add(label.codeUnits);
    }
  }
  builder.add([0, (type >> 8) & 0xFF, type & 0xFF, 0, 1]);
  return builder.toBytes();
}

/// Reads the A and AAAA addresses of the answer section of [response], as
/// raw bytes (4 or 16 bytes each).
List<Uint8List> readAddresses(Uint8List response) {
  final reader = _Reader(response);
  final info = DnsResponseInfo.parse(response);
  final addresses = <Uint8List>[];
  var offset = info.questionEnd;
  for (var i = 0; i < info.answerCount; i++) {
    final record = reader.record(offset);
    offset = record.end;
    final rdata = record.end - record.rdLength;
    if ((record.type == DnsType.a && record.rdLength == 4) ||
        (record.type == DnsType.aaaa && record.rdLength == 16)) {
      addresses.add(Uint8List.fromList(response.sublist(rdata, record.end)));
    }
  }
  return addresses;
}

void _setCounts(
  Uint8List message, {
  required int qd,
  required int an,
  required int ns,
  required int ar,
}) {
  ByteData.sublistView(message)
    ..setUint16(4, qd)
    ..setUint16(6, an)
    ..setUint16(8, ns)
    ..setUint16(10, ar);
}

final class _Record {
  const _Record({
    required this.type,
    required this.klass,
    required this.ttlOffset,
    required this.rdLength,
    required this.end,
  });

  final int type;
  final int klass;
  final int ttlOffset;
  final int rdLength;
  final int end;
}

/// Bounds-checked reader: every out-of-range access is a format error.
final class _Reader {
  _Reader(this.bytes);

  final Uint8List bytes;

  static const _maxNameLength = 255;
  static const _dot = 0x2E;
  static const _backslash = 0x5C;
  static const _maxPointerJumps = 32;

  /// Offsets of the fixed fields (TYPE, CLASS, TTL, RDLENGTH: 10 bytes) of
  /// the records already read, in increasing order. Never a name, so never
  /// a valid pointer target; the cache also rewrites the TTLs (decision
  /// 015, §5.8).
  final _fixedFields = <int>[];

  bool _inFixedFields(int offset) {
    // Binary search for the last record starting at or before [offset].
    var low = 0;
    var high = _fixedFields.length;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (_fixedFields[mid] <= offset) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low > 0 && offset < _fixedFields[low - 1] + 10;
  }

  void _need(int offset, int length) {
    if (offset < 0 || offset + length > bytes.length) {
      throw DnsFormatException('truncated message');
    }
  }

  int u16(int offset) {
    _need(offset, 2);
    return (bytes[offset] << 8) | bytes[offset + 1];
  }

  int u32(int offset) {
    _need(offset, 4);
    return (bytes[offset] << 24) |
        (bytes[offset + 1] << 16) |
        (bytes[offset + 2] << 8) |
        bytes[offset + 3];
  }

  /// Reads a possibly compressed name at [start] (uncompressed only when
  /// [allowPointers] is false). Returns the name in lowercase ASCII and the
  /// offset just after it (in the original stream). A dot inside a label is
  /// escaped (RFC 1035 §5.1), otherwise two names would share one cache entry.
  ///
  /// A compression pointer must aim strictly before the start of the part
  /// of the name being read, at bytes already read (RFC 1035 §4.1.4,
  /// decision 015, §5.8): forward pointers and loops are format errors.
  (String, int) name(int start, {bool allowPointers = true}) {
    final labels = <String>[];
    var offset = start;
    int? end;
    var jumps = 0;
    // Start of the part being read: every jump goes strictly before it, so
    // the offsets only decrease and the reading always ends.
    var partStart = start;
    var length = 1;
    while (true) {
      _need(offset, 1);
      final len = bytes[offset];
      if (len == 0) {
        end ??= offset + 1;
        break;
      }
      switch (len & 0xC0) {
        case 0xC0:
          if (!allowPointers) {
            throw DnsFormatException('compression pointer in the question');
          }
          if (++jumps > _maxPointerJumps) {
            throw DnsFormatException('compression loop');
          }
          final pointer = u16(offset) & 0x3FFF;
          // The header holds no name. Such a pointer would also read bytes
          // that our answers rewrite (ID, flags, counts).
          if (pointer < dnsHeaderLength) {
            throw DnsFormatException('compression pointer into the header');
          }
          if (pointer >= partStart) {
            throw DnsFormatException('compression pointer not backward');
          }
          if (_inFixedFields(pointer)) {
            throw DnsFormatException('compression pointer into a record');
          }
          end ??= offset + 2;
          offset = pointer;
          partStart = pointer;
        case 0x00:
          _need(offset + 1, len);
          length += len + 1;
          if (length > _maxNameLength) {
            throw DnsFormatException('name too long');
          }
          labels.add(
            String.fromCharCodes([
              for (final c in bytes.sublist(offset + 1, offset + 1 + len)) ...[
                if (c == _dot || c == _backslash) _backslash,
                _toLowerAscii(c),
              ],
            ]),
          );
          offset += len + 1;
        default:
          throw DnsFormatException('unsupported label type');
      }
    }
    return (labels.join('.'), end);
  }

  _Record record(int offset) {
    final (_, afterName) = name(offset);
    final type = u16(afterName);
    final klass = u16(afterName + 2);
    final ttlOffset = afterName + 4;
    final rdLength = u16(afterName + 8);
    final end = afterName + 10 + rdLength;
    _need(afterName + 10, rdLength);
    _fixedFields.add(afterName);
    return _Record(
      type: type,
      klass: klass,
      ttlOffset: ttlOffset,
      rdLength: rdLength,
      end: end,
    );
  }
}

int _toLowerAscii(int c) => c >= 0x41 && c <= 0x5A ? c + 0x20 : c;
