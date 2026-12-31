import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/dns_fixtures.dart';

void main() {
  group('DnsQuery.parse', () {
    test('reads ID, question in lowercase, flags and default UDP size', () {
      final query = DnsQuery.parse(
        buildQuery('WWW.YouTube.COM', DnsType.aaaa, id: 0xBEEF),
      );
      expect(query.id, 0xBEEF);
      expect(
        query.question,
        const DnsQuestion(name: 'www.youtube.com', type: DnsType.aaaa),
      );
      expect(query.recursionDesired, isTrue);
      expect(query.dnssecOk, isFalse);
      expect(query.udpPayloadSize, dnsClassicUdpSize);
    });

    test('reads the EDNS UDP size and DO bit from an OPT record', () {
      final query = DnsQuery.parse(
        withOpt(buildQuery('example.com', DnsType.a), dnssecOk: true),
      );
      expect(query.udpPayloadSize, 4096);
      expect(query.dnssecOk, isTrue);
    });

    test('never takes an EDNS UDP size below 512', () {
      final query = DnsQuery.parse(
        withOpt(buildQuery('example.com', DnsType.a), udpSize: 100),
      );
      expect(query.udpPayloadSize, dnsClassicUdpSize);
    });

    test('accepts the root name', () {
      expect(DnsQuery.parse(buildQuery('', DnsType.a)).question.name, '');
    });

    final malformed = <String, Uint8List>{
      'too short': Uint8List(5),
      'a response': answerA(buildQuery('example.com', DnsType.a), []),
      'no question': Uint8List(12),
      'two questions': buildQuery('example.com', DnsType.a)..[5] = 2,
      'a truncated name': Uint8List.fromList([
        ...Uint8List(12)..[5] = 1,
        7, ...'exam'.codeUnits, //
      ]),
      'a compression loop': Uint8List.fromList([
        ...Uint8List(12)..[5] = 1,
        0xC0, 12, 0, 1, 0, 1, //
      ]),
      // Regression (robustness tests): a pointer into the header made our
      // NXDOMAIN and SERVFAIL answers malformed, once the header changed.
      'a compression pointer in the question': Uint8List.fromList([
        ...Uint8List(12)..[5] = 1,
        3, ...'abc'.codeUnits, 0xC0, 2, 0, 1, 0, 1, //
      ]),
      // Opcode 5 (UPDATE).
      'a non-QUERY opcode': buildQuery('example.com', DnsType.a)..[2] |= 0x28,
    };
    for (final MapEntry(key: label, value: bytes) in malformed.entries) {
      test('rejects $label', () {
        expect(() => DnsQuery.parse(bytes), throwsA(isA<DnsFormatException>()));
      });
    }

    test('rejects a name longer than 255 bytes', () {
      final labels = List.filled(5, 'a' * 63).join('.');
      expect(
        () => DnsQuery.parse(buildQuery(labels, DnsType.a)),
        throwsA(isA<DnsFormatException>()),
      );
    });
  });

  group('DnsQuery.emptyResponse', () {
    test('keeps ID and question, sets QR, RA and the rcode', () {
      final bytes = withOpt(buildQuery('blocked.test', DnsType.a, id: 42));
      final response = DnsQuery.parse(bytes).emptyResponse(DnsRcode.nxDomain);
      final info = DnsResponseInfo.parse(response);
      expect(response[0] << 8 | response[1], 42);
      expect(response[2] & 0x80, 0x80, reason: 'QR');
      expect(response[2] & 0x01, 0x01, reason: 'RD copied');
      expect(response[3] & 0x80, 0x80, reason: 'RA');
      expect(info.rcode, DnsRcode.nxDomain);
      expect(info.question.name, 'blocked.test');
      expect(info.answerCount, 0);
      expect(info.ttlOffsets, isEmpty, reason: 'OPT record dropped');
    });
  });

  group('DnsResponseInfo', () {
    test('finds every TTL and the smallest one', () {
      final query = buildQuery('example.com', DnsType.a);
      final info = DnsResponseInfo.parse(
        answerA(query, ['192.0.2.1', '192.0.2.2'], ttl: 120),
      );
      expect(info.rcode, DnsRcode.noError);
      expect(info.answerCount, 2);
      expect(info.ttlOffsets, hasLength(2));
      expect(info.minTtl, 120);
      expect(info.negativeTtl, isNull);
    });

    test('takes the negative TTL as min(SOA TTL, SOA minimum)', () {
      final query = buildQuery('nope.example', DnsType.a);
      expect(
        DnsResponseInfo.parse(nxDomainWithSoa(query, soaTtl: 900, minimum: 60))
            .negativeTtl,
        60,
      );
      expect(
        DnsResponseInfo.parse(nxDomainWithSoa(query, soaTtl: 30, minimum: 600))
            .negativeTtl,
        30,
      );
    });

    test('ignores the TTL field of an OPT record', () {
      final query = buildQuery('example.com', DnsType.a);
      final response = withOpt(answerA(query, ['192.0.2.1'], ttl: 50));
      final info = DnsResponseInfo.parse(response);
      expect(info.ttlOffsets, hasLength(1));
      expect(info.minTtl, 50);
    });

    test('rejects trailing bytes and truncated records', () {
      final response = answerA(buildQuery('example.com', DnsType.a), [
        '192.0.2.1',
      ]);
      expect(
        () => DnsResponseInfo.parse(Uint8List.fromList([...response, 0])),
        throwsA(isA<DnsFormatException>()),
      );
      expect(
        () => DnsResponseInfo.parse(
          Uint8List.sublistView(response, 0, response.length - 2),
        ),
        throwsA(isA<DnsFormatException>()),
      );
    });
  });

  test('a response with a compressed question is malformed', () {
    // Regression (robustness tests): truncating such a response changed
    // its question, since the pointer led into the rewritten header.
    final response = Uint8List.fromList([
      0x12, 0x34, 0x81, 0x80, 0, 1, 0, 0, 0, 0, 0, 0, //
      0xC0, 1, 0, 16, 0, 1,
    ]);
    expect(
      () => DnsResponseInfo.parse(response),
      throwsA(isA<DnsFormatException>()),
    );
  });

  test('a name pointing into the header is malformed', () {
    // Regression (robustness tests): an upstream answer whose record name
    // pointed at the ID became another, malformed answer once its ID was
    // rewritten for the client.
    final query = buildQuery('example.com', DnsType.a);
    final response = Uint8List.fromList([
      ...query.sublist(0, 2),
      0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0, //
      ...query.sublist(dnsHeaderLength),
      0xC0, 0, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 192, 0, 2, 1,
    ]);
    expect(
      () => DnsResponseInfo.parse(response),
      throwsA(isA<DnsFormatException>()),
    );
  });

  group('compression pointers (decision 015, §5.8)', () {
    // Question `www.example.com` at offset 12: `example.com` starts at 16,
    // the question ends at 33 where the first record starts. A record is
    // its name, then TYPE A, CLASS IN, TTL 60, RDLENGTH 4 and 192.0.2.1.
    Uint8List response(List<List<int>> recordNames) => Uint8List.fromList([
      0x12, 0x34, 0x81, 0x80, 0, 1, 0, recordNames.length, 0, 0, 0, 0, //
      ...buildQuery('www.example.com', DnsType.a).sublist(dnsHeaderLength),
      for (final name in recordNames) ...[
        ...name,
        0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 192, 0, 2, 1, //
      ],
    ]);

    test('accepts a pointer back to a suffix of the question', () {
      final bytes = response([
        [0xC0, 16],
      ]);
      expect(DnsResponseInfo.parse(bytes).answerCount, 1);
    });

    test('accepts a chain of backward pointers', () {
      // The second name points at the first one, itself a pointer.
      final bytes = response([
        [0xC0, 16],
        [0xC0, 33],
      ]);
      expect(DnsResponseInfo.parse(bytes).answerCount, 2);
    });

    final refused = <String, List<List<int>>>{
      // The first record (2-byte name) ends at 49, where the second starts.
      'a forward pointer': [
        [0xC0, 49],
        [0xC0, 12],
      ],
      'a pointer to itself': [
        [0xC0, 33],
      ],
      'a pointer inside the name being read': [
        [3, ...'abc'.codeUnits, 0xC0, 33],
      ],
      // The first record's TTL is at 37..40; byte 39 is 0, a valid root
      // name, which the cache would change when it ages the TTL.
      'a pointer into the fixed fields of a record': [
        [0xC0, 12],
        [0xC0, 39],
      ],
    };
    for (final MapEntry(key: label, value: names) in refused.entries) {
      test('rejects $label', () {
        expect(
          () => DnsResponseInfo.parse(response(names)),
          throwsA(isA<DnsFormatException>()),
        );
      });
    }

    test('rejects a loop between two records', () {
      // 33 points to 49 (forward), 49 back to 33: refused at the first jump.
      final bytes = response([
        [0xC0, 49],
        [0xC0, 33],
      ]);
      expect(
        () => DnsResponseInfo.parse(bytes),
        throwsA(isA<DnsFormatException>()),
      );
    });
  });

  group('rewriting', () {
    final response = answerA(buildQuery('example.com', DnsType.a, id: 7), [
      '192.0.2.1',
    ], ttl: 3600);

    test('withId changes only the ID, on a copy', () {
      final copy = withId(response, 0x1234);
      expect(copy[0] << 8 | copy[1], 0x1234);
      expect(copy.sublist(2), response.sublist(2));
      expect(response[1], 7);
    });

    test('withTtls transforms every TTL and clamps at zero', () {
      final info = DnsResponseInfo.parse(response);
      expect(firstAnswerTtl(withTtls(response, info, (t) => t ~/ 2)), 1800);
      expect(firstAnswerTtl(withTtls(response, info, (t) => t - 5000)), 0);
    });

    test('truncatedResponse keeps header and question, sets TC', () {
      final info = DnsResponseInfo.parse(response);
      final truncated = truncatedResponse(response, info);
      final parsed = DnsResponseInfo.parse(truncated);
      expect(parsed.truncated, isTrue);
      expect(parsed.answerCount, 0);
      expect(parsed.question, info.question);
    });
  });

  test('readAddresses returns the A and AAAA answers', () {
    final response = answerA(buildQuery('example.com', DnsType.a), [
      '192.0.2.1',
      '198.51.100.2',
    ]);
    expect(readAddresses(response), [
      [192, 0, 2, 1],
      [198, 51, 100, 2],
    ]);
  });

  test('what follows the last record of a query is left out', () {
    final query = buildQuery('example.com', DnsType.a, id: 7);
    final parsed = DnsQuery.parse(Uint8List.fromList([...query, 1, 2, 3]));
    expect(parsed.bytes, query);
    expect(parsed.id, 7);
  });
}
