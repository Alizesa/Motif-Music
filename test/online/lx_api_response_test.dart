import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/lx/lx_http_connection.dart';
import 'package:motif/online/lx/lx_network.dart';
import 'package:motif/online/lx/lx_request_error.dart';

Future<Map<String, Object?>> _read(
  _Body body,
  Map<String, List<String>> headers, {
  Map<String, Object?> options = const {},
  int status = 200,
}) =>
    LxScriptHttpTransport(
      open: (_, _, _, _, _) async =>
          (status: status, reason: 'Fixture', headers: headers, body: body),
    ).api(
      LxApiRequest.parse({
        'url': 'http://api.fixture.invalid/start',
        'options': options,
      }),
      PcmCancellation(),
    );
Matcher _issue(LxApiReplyIssue issue, {int status = 200}) => throwsA(
  isA<LxApiReplyException>()
      .having((e) => e.issue, 'issue', issue)
      .having((e) => e.status, 'HTTP status', status),
);

void main() {
  test('mobile text respects charset and BOM without mutating binary or desktop bytes', () async {
    const json = '{"value":"音符🎵"}';
    final le = [
      for (final u in json.codeUnits) ...[u & 255, u >> 8],
    ];
    final be = [
      for (final u in json.codeUnits) ...[u >> 8, u & 255],
    ];
    for (final (type, plain, expected) in <(String, List<int>, Object)>[
      ('text/plain; charset=ISO-8859-1', latin1.encode('café'), 'café'),
      ('application/json; Charset = "UTF-16LE"', le, jsonDecode(json)),
      ("application/json;charset='utf-16be'", be, jsonDecode(json)),
      ('application/json; charset=latin1', [255, 254, ...le], jsonDecode(json)),
      (
        'application/json; charset=utf-16le',
        [254, 255, ...be],
        jsonDecode(json),
      ),
      ('text/plain; charset=latin1', [239, 187, 191, ...utf8.encode('歌')], '歌'),
      ('text/plain; charset=unknown', utf8.encode('歌'), '歌'),
      ('text/plain; charset=utf-16le', [65, 0, 9], 'A�'),
    ]) {
      final headers = {
        'content-type': [type],
        'content-encoding': ['gzip'],
      };
      final wire = gzip.encode(plain);
      final mobile = await _read(_Body(wire), headers);
      expect(mobile['body'], expected);
      for (final opts in [
        {'binary': true},
        {'_responseBytes': true},
      ]) {
        final reply = await _read(_Body(wire), headers, options: opts);
        expect(base64Decode(reply['_rawBase64'] as String), plain);
        if (opts['binary'] == true) expect(reply['body'], isNull);
      }
    }
  });

  test('only script traffic admits canonical globally routable IP literals on valid ports', () async {
    // No network I/O. The managed (non-script) path keeps its hostname policy.
    for (final authority in ['8.8.8.8', '[2606:4700:4700::1111]']) {
      final url = 'https://$authority/test';
      expect(checkedLxUrl(url), isNull);
      expect(
        LxApiRequest.parse({'url': url, 'options': {}}).uri.authority,
        authority,
      );
      final hops = <Uri>[];
      final service = LxScriptHttpTransport(
        open: (u, m, h, b, w) async {
          hops.add(u);
          return (
            status: hops.length == 1 ? 302 : 200,
            reason: 'fixture',
            headers: {
              if (hops.length == 1) 'location': [url],
            },
            body: _Body([]),
          );
        },
      );
      await service.api(
        LxApiRequest.parse({
          'url': 'http://api.fixture.invalid/route',
          'options': {},
        }),
        PcmCancellation(),
      );
      expect(hops.last.authority, authority);
    }
    expect(
      checkedLxUrl('http://8.8.8.8:8080/', allowPublicIp: true),
      Uri.parse('http://8.8.8.8:8080/'),
    );
    for (final url in [
      'http://127.0.0.1/',
      'http://10.0.0.8/',
      'http://169.254.1.1/',
      'https://192.0.2.8/',
      'https://[::1]/',
      'https://[::ffff:8.8.8.8]/',
      'http://[fe80::1%25zone]/',
      'https://[2001:db8::1]/',
      'http://010.000.000.001/',
      'http://0x7f000001/',
      'http://2130706433/',
      'http://8.8.8.8:0/',
      'http://8.8.8.8:65536/',
      'http://user@8.8.8.8/',
    ]) {
      expect(checkedLxUrl(url, allowPublicIp: true), isNull);
    }
  });
  test('a relative signed API redirect may exceed the script result limit; fragments never go on the wire', () async {
    final calls = <Uri>[], bodies = <_Body>[];
    final long = 'x' * 3000;
    final service = LxScriptHttpTransport(
      open: (u, _, _, _, _) async {
        calls.add(u);
        final first = calls.length == 1;
        final b = _Body(first ? [] : utf8.encode('ok'));
        bodies.add(b);
        return (
          status: first ? 302 : 200,
          reason: 'Fixture',
          headers: {
            if (first) 'location': ['../next a?q=$long#private-fragment'],
          },
          body: b,
        );
      },
    );
    final answer = await service.api(
      LxApiRequest.parse({
        'url': 'http://api.fixture.invalid/start',
        'options': {},
      }),
      PcmCancellation(),
    );
    expect(answer['body'], 'ok');
    expect(
      calls.last.toString(),
      'http://api.fixture.invalid/next%20a?q=$long',
    );
    expect(calls, hasLength(2));
    expect(
      checkedLxUrl(calls.last.toString()),
      isNull,
      reason: 'script-provided initial/final URLs keep the original cap',
    );
    expect(bodies.every((b) => b.closed), true);
  });
  test('an unfollowable 302 is not fabricated into a media URL or a successful 200', () async {
    for (final location in [null, 'http://[invalid', 'data:,not-web']) {
      final b = _Body(utf8.encode('redirect note'));
      final r = await _read(b, {
        if (location != null) 'location': [location],
      }, status: 302);
      expect(r['statusCode'], 302);
      expect(r['body'], 'redirect note');
      expect(r.containsKey('url'), false);
      expect(b.closed, true);
    }
    for (final (locations, issue) in [
      (['one', 'two'], LxApiReplyIssue.redirectAmbiguous),
      (["/${'x' * 8192}"], LxApiReplyIssue.redirectLength),
    ]) {
      final b = _Body([]);
      await expectLater(
        _read(b, {'location': locations}, status: 302),
        _issue(issue, status: 302),
      );
      expect(b.closed, true);
    }
  });
  test(
    'gzip yields the decoded mobile JSON and matching desktop raw/binary bytes',
    () async {
      final plain = utf8.encode('{"title":"测试"}'), wire = gzip.encode(plain);
      for (final opts in <Map<String, Object?>>[
        {},
        {'_responseBytes': true},
        {'binary': true},
      ]) {
        final b = _Body(wire);
        final r = await _read(b, {
          'content-encoding': ['GZip'],
          'content-length': ['${wire.length}'],
          'set-cookie': ['not shared'],
          'x-source': ['ok'],
        }, options: opts);
        expect(r['headers'], {'x-source': 'ok'});
        expect(r['body'], opts['binary'] == true ? null : {'title': '测试'});
        if (opts.isNotEmpty) {
          expect(base64Decode(r['_rawBase64'] as String), plain);
        }
        expect(b.closed, true);
      }
    },
  );
  test('invalid encodings and truncated gzip, including a missing trailer byte, never yield a partial reply', () async {
    final good = gzip.encode(utf8.encode('{"ok":true}'));
    for (final (codings, wire, issue) in [
      (['br'], good, LxApiReplyIssue.contentEncoding),
      (['gzip', 'identity'], good, LxApiReplyIssue.contentEncoding),
      (['gzip'], good.sublist(0, good.length - 1), LxApiReplyIssue.invalidGzip),
      (['gzip'], good.sublist(0, good.length - 8), LxApiReplyIssue.invalidGzip),
      (
        ['gzip'],
        [...good]..[good.length - 8] ^= 1,
        LxApiReplyIssue.invalidGzip,
      ),
      (['gzip'], [1, 2, 3], LxApiReplyIssue.invalidGzip),
    ]) {
      final b = _Body(wire);
      await expectLater(_read(b, {'content-encoding': codings}), _issue(issue));
      expect(b.closed, true);
    }
  });
  test('wire and decoded replies stay bounded while desktop raw replies fit the IPC frame', () async {
    final b = _Body([]);
    await expectLater(
      _read(b, {
        'content-type': ['audio/mpeg'],
        'content-length': ['5000000'],
      }),
      _issue(LxApiReplyIssue.bodyLimit),
    );
    expect(b.offset, 0);
    expect(b.reads, 0);
    expect(b.closed, true);
    for (final (opts, limit) in <(Map<String, Object?>, int)>[
      ({}, 512 * 1024),
      ({'binary': true}, 512 * 1024),
      ({'binary': true, '_responseBytes': true}, 512 * 1024),
      ({'_responseBytes': true}, 256 * 1024),
    ]) {
      for (final extra in [0, 1]) {
        final bytes = Uint8List(limit + extra)..fillRange(0, limit + extra, 97);
        final b = _Body(gzip.encode(bytes));
        final res = _read(b, {
          'content-encoding': ['gzip'],
        }, options: opts);
        if (extra == 1) {
          await expectLater(res, _issue(LxApiReplyIssue.bodyLimit));
        } else {
          expect((await res)['statusCode'], 200);
        }
        expect(b.closed, true);
      }
    }
    final stream = _Body(Uint8List(512 * 1024 + 1));
    await expectLater(_read(stream, {}), _issue(LxApiReplyIssue.bodyLimit));
    expect(stream.offset, 512 * 1024 + 1);
  });
  test(
    'bodyless responses do not decode the advertised representation',
    () async {
      for (final (method, status) in [
        ('HEAD', 200),
        ('GET', 204),
        ('GET', 304),
      ]) {
        final b = _Body([]);
        final r = await _read(
          b,
          {
            'content-encoding': ['gzip'],
            'content-length': ['45678'],
          },
          options: {'method': method},
          status: status,
        );
        expect(r['body'], '');
        expect(r['headers'], containsPair('content-encoding', 'gzip'));
        expect(b.reads, 0);
        expect(b.closed, true);
      }
    },
  );
  test('chunked framing is checked before content decoding and trailers are not script headers', () async {
    final zipped = gzip.encode(utf8.encode('ok'));
    final b = _Body([
      ...ascii.encode('${zipped.length.toRadixString(16)};fixture=1\r\n'),
      ...zipped,
      ...ascii.encode('\r\n0\r\nX-Trailer: note\r\n\r\n'),
    ]);
    final r = await _read(b, {
      'transfer-encoding': ['chunked'],
      'content-encoding': ['gzip'],
    });
    expect(r['body'], 'ok');
    expect(r['headers'], isNot(contains('x-trailer')));
    expect(b.offset, b.bytes.length);
    for (final (data, issue) in [
      ('3\r\nab', LxApiReplyIssue.truncatedBody),
      ('bad-chunk\r\n', LxApiReplyIssue.bodyFraming),
      ('0\r\n', LxApiReplyIssue.bodyFraming),
    ]) {
      final b = _Body(ascii.encode(data));
      await expectLater(
        _read(b, {
          'transfer-encoding': ['chunked'],
        }),
        _issue(issue),
      );
      expect(b.closed, true);
    }
    final both = _Body([]);
    await expectLater(
      _read(both, {
        'transfer-encoding': ['chunked'],
        'content-length': ['0'],
      }),
      _issue(LxApiReplyIssue.bodyFraming),
    );
    expect(both.reads, 0);
  });
}

final class _Body implements LxWireBody {
  _Body(List<int> data) : bytes = Uint8List.fromList(data);
  final Uint8List bytes;
  int offset = 0, reads = 0;
  bool closed = false;
  @override
  Future<Uint8List> read(int maximum) async {
    if (closed) throw StateError('closed fixture');
    reads++;
    final start = offset;
    offset = (offset + maximum).clamp(0, bytes.length);
    return Uint8List.sublistView(bytes, start, offset);
  }

  @override
  Future<String> readLine(int limit) async {
    final start = offset;
    while (offset - start < limit && offset + 1 < bytes.length) {
      if (bytes[offset] == 13 && bytes[offset + 1] == 10) {
        final line = ascii.decode(bytes.sublist(start, offset));
        offset += 2;
        return line;
      }
      offset++;
    }
    throw const FormatException('fixture line');
  }

  @override
  void close() {
    closed = true;
  }
}
