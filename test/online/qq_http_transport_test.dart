import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/network/qq_http_transport.dart';
import 'package:motif/online/qq/qq_music_client.dart';
import 'package:motif/online/qq/qq_track_comments.dart';

import 'request_coordinator_test.dart' show kind;

class FakeHeaders extends Fake implements HttpHeaders {
  final values = <String, Object>{};
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) =>
      values[name] = value;
  @override
  set contentType(ContentType? type) {
    if (type != null) values['content-type'] = type;
  }

  @override
  String? value(String name) => values[name]?.toString();
}

class FakeResponse extends Stream<List<int>> implements HttpClientResponse {
  FakeResponse(this.chunks, {this.statusCode = 200, this.contentLength = -1});
  final List<List<int>> chunks;
  @override
  final int statusCode;
  @override
  final int contentLength;
  @override
  final headers = FakeHeaders();
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream.fromIterable(chunks).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeRequest extends Fake implements HttpClientRequest {
  FakeRequest(this.response);
  final HttpClientResponse response;
  bool aborted = false;
  int sends = 0;
  Object? body;
  @override
  bool followRedirects = true;
  @override
  final headers = FakeHeaders();
  @override
  void write(Object? object) => body = object;
  @override
  Future<HttpClientResponse> close() async {
    sends++;
    return response;
  }

  @override
  void abort([Object? exception, StackTrace? stackTrace]) => aborted = true;
}

class FakeClient extends Fake implements HttpClient {
  FakeClient(this.openRequest);
  final Future<HttpClientRequest> Function() openRequest;
  bool closed = false;
  int opens = 0;
  String? method;
  @override
  Duration? connectionTimeout;
  @override
  int? maxConnectionsPerHost = 0;
  @override
  String? userAgent;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    opens++;
    this.method = method;
    return openRequest();
  }

  @override
  void close({bool force = false}) => closed = true;
}

void main() {
  final endpoint = Uri.parse('https://u.y.qq.com/cgi-bin/musicu.fcg');
  test('QQ UTF-8 song detail preserves the bilingual display title', () async {
    const mid = '0031Qj052MQBy1';
    const title = '風が冴えるより疾く (寒风凛冽)';
    final bytes = utf8.encode(
      jsonEncode({
        'code': 0,
        'req_1': {
          'code': 0,
          'data': {
            'track_info': {
              'mid': mid,
              'name': '風が冴えるより疾く',
              'title': title,
              'subtitle': '',
              'singer': [
                {'name': '少女フラクタル'},
                {'name': '柚木梨沙'},
              ],
              'album': {'name': '無邪気と言う名の正義'},
            },
          },
        },
      }),
    );
    final split = bytes.indexOf(utf8.encode('風').first) + 1;
    final response = FakeResponse([
      bytes.sublist(0, split),
      bytes.sublist(split),
    ]);
    final client = FakeClient(() async => FakeRequest(response));
    final api = QqMusicClient(transport: IoQqHttpTransport(client: client));
    addTearDown(api.close);
    final track = await api.publicDetail(mid);
    expect(track.title, title);
    expect(track.metadata.title, '風が冴えるより疾く');
    expect(track.metadata.artist, '少女フラクタル、柚木梨沙');
    expect(track.album, '無邪気と言う名の正義');
  });

  test('hot comments send anonymous JSON with LX origin and referer', () async {
    final request = FakeRequest(FakeResponse([utf8.encode('{"code":0}')]));
    final client = FakeClient(() async => request);
    final http = IoQqHttpTransport(client: client);
    addTearDown(http.close);
    final comment = qqTrackCommentsRequest(
      42,
      sort: QqTrackCommentSort.hot,
      cancellation: PcmCancellation(),
    );
    await http.send(comment);
    expect(client.method, 'POST');
    expect(jsonDecode(request.body! as String), comment.jsonBody);
    final headers = (request.headers as FakeHeaders).values;
    expect(
      (headers['content-type'] as ContentType).mimeType,
      'application/json',
    );
    expect(headers['origin'], 'https://y.qq.com');
    expect(headers['referer'], 'https://y.qq.com/');
    expect(
      headers.keys,
      isNot(
        anyOf(
          contains('cookie'),
          contains('authorization'),
          contains('proxy-authorization'),
        ),
      ),
    );
    expect(request.followRedirects, isFalse);
  });
  test(
    'comment form is POST encoded with an anonymous form content type',
    () async {
      final request = FakeRequest(FakeResponse([utf8.encode('{"code":0}')]));
      final client = FakeClient(() async => request);
      final http = IoQqHttpTransport(client: client);
      addTearDown(http.close);
      await http.send(
        qqTrackCommentsRequest(42, cancellation: PcmCancellation()),
      );
      expect(client.method, 'POST');
      expect(Uri.splitQueryString(request.body! as String), {
        'uin': '0',
        'format': 'json',
        'cid': '205360772',
        'reqtype': '2',
        'biztype': '1',
        'topid': '42',
        'cmd': '8',
        'needmusiccrit': '1',
        'pagenum': '0',
        'pagesize': '20',
      });
      final headers = (request.headers as FakeHeaders).values;
      expect(
        (headers['content-type'] as ContentType).mimeType,
        'application/x-www-form-urlencoded',
      );
      expect(headers.keys, isNot(contains('cookie')));
      expect(headers.keys, isNot(contains('authorization')));
      expect(headers.keys, isNot(contains('proxy-authorization')));
      expect(request.followRedirects, isFalse);

      // Preserve coverage for form escaping beyond the numeric comment fields.
      await http.send(
        QqHttpRequest(
          uri: endpoint,
          formBody: {'topid': '42', 'text': 'a & b=中文'},
        ),
      );
      expect(Uri.splitQueryString(request.body! as String), {
        'topid': '42',
        'text': 'a & b=中文',
      });
    },
  );

  test(
    'POST is bounded, JSON encoded, anonymous and does not follow redirects',
    () async {
      final request = FakeRequest(FakeResponse([utf8.encode('{"code":0}')]));
      final client = FakeClient(() async => request);
      final http = IoQqHttpTransport(client: client);
      addTearDown(http.close);
      final response = await http.send(
        QqHttpRequest(uri: endpoint, jsonBody: {'test': 1}),
      );
      expect(client.method, 'POST');
      expect(client.maxConnectionsPerHost, 1);
      expect(request.followRedirects, isFalse);
      expect(jsonDecode(request.body! as String), {'test': 1});
      expect(
        (request.headers as FakeHeaders).values.keys,
        isNot(contains('cookie')),
      );
      expect(response.body, '{"code":0}');
    },
  );

  test(
    'unapproved hosts, schemes, ports and credentials are rejected before open',
    () async {
      final client = FakeClient(() async => throw StateError('Must not open'));
      final http = IoQqHttpTransport(client: client);
      addTearDown(http.close);
      for (final raw in [
        'http://u.y.qq.com/',
        'https://example.org/',
        'https://u.y.qq.com:8443/',
        'https://user:password@u.y.qq.com/',
      ]) {
        await expectLater(
          http.send(QqHttpRequest(uri: Uri.parse(raw))),
          throwsA(kind(OnlineErrorKind.unsupported)),
        );
      }
      expect(client.opens, 0);
    },
  );

  test(
    'declared and streamed oversized responses abort without retaining them',
    () async {
      for (final response in [
        FakeResponse([], contentLength: 100),
        FakeResponse([
          [1, 2, 3],
          [4, 5, 6],
        ]),
      ]) {
        final request = FakeRequest(response);
        final http = IoQqHttpTransport(
          client: FakeClient(() async => request),
          maxResponseBytes: 5,
        );
        await expectLater(
          http.send(QqHttpRequest(uri: endpoint)),
          throwsA(kind(OnlineErrorKind.malformedResponse)),
        );
        expect(request.aborted, isTrue);
        http.close();
      }
    },
  );

  test(
    '429 preserves retry-after and does not download a challenge body',
    () async {
      final response = FakeResponse([
        [255],
      ], statusCode: 429);
      (response.headers as FakeHeaders).values['retry-after'] = '300';
      final request = FakeRequest(response);
      final http = IoQqHttpTransport(client: FakeClient(() async => request));
      addTearDown(http.close);
      final result = await http.send(QqHttpRequest(uri: endpoint));
      expect(result.statusCode, 429);
      expect(result.retryAfter, '300');
      expect(result.body, isEmpty);
      expect(request.aborted, isTrue);
    },
  );

  test('timed-out late open is aborted before any HTTP send', () async {
    final pending = Completer<HttpClientRequest>();
    final request = FakeRequest(FakeResponse([]));
    final http = IoQqHttpTransport(
      client: FakeClient(() => pending.future),
      timeout: const Duration(milliseconds: 5),
    );
    addTearDown(http.close);
    await expectLater(
      http.send(QqHttpRequest(uri: endpoint)),
      throwsA(kind(OnlineErrorKind.transport)),
    );
    pending.complete(request);
    await Future<void>.delayed(Duration.zero);
    expect(request.aborted, isTrue);
    expect(request.sends, 0);
  });

  test(
    'anonymous client reuses its pool only while the installed anchors match',
    () async {
      final contexts = <SecurityContext?>[];
      final clients = <FakeClient>[];
      SecurityContext? selected;
      await HttpOverrides.runZoned(
        () async {
          final http = IoQqHttpTransport(loadTrust: () async => selected);
          addTearDown(http.close);
          Future<void> send() async {
            await http.send(QqHttpRequest(uri: endpoint));
          }

          await send();
          selected = SecurityContext();
          await send();
          await send();
          expect(contexts, [null, selected]);
          expect(clients.first.closed, isTrue);
          expect(clients.last.opens, 2);
          selected = null;
          await send();
          expect(contexts.last, isNull);
          expect(clients[1].closed, isTrue);
          expect(clients.last.maxConnectionsPerHost, 1);
        },
        createHttpClient: (context) {
          contexts.add(context);
          final client = FakeClient(() async => FakeRequest(FakeResponse([])));
          clients.add(client);
          return client;
        },
      );
    },
  );

  test('timed-out CA lookup cannot open a late anonymous request', () async {
    final pending = Completer<SecurityContext?>();
    final client = FakeClient(() async => throw StateError('must not open'));
    final http = IoQqHttpTransport(
      client: client,
      loadTrust: () => pending.future,
      timeout: const Duration(milliseconds: 5),
    );
    addTearDown(http.close);
    await expectLater(
      http.send(QqHttpRequest(uri: endpoint)),
      throwsA(kind(OnlineErrorKind.transport)),
    );
    pending.complete(SecurityContext());
    await Future<void>.delayed(Duration.zero);
    expect(client.opens, 0);
  });

  test('closed client admits no more requests', () async {
    final client = FakeClient(() async => throw StateError('Must not open'));
    final http = IoQqHttpTransport(client: client);
    http.close();
    await expectLater(
      http.send(QqHttpRequest(uri: endpoint)),
      throwsA(kind(OnlineErrorKind.closed)),
    );
    expect(client.closed, isTrue);
    expect(client.opens, 0);
  });
}
