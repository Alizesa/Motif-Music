import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';
import 'package:motif/library/domain/local_playback_matcher.dart';
import 'package:motif/online/application/online_playback_controller.dart';
import 'package:motif/online/application/track_playback_resolver.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/playback_deadlines.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_network.dart' show LxMediaOpen;
import 'package:motif/online/lx/lx_preload_budget.dart';
import 'package:motif/online/lx/lx_selection_failure.dart';
import 'package:motif/online/qq/auth/qq_login_protocol.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_music_client.dart';
import 'package:motif/online/qq/qq_request_protocol.dart';
import 'package:motif/online/qq/qq_response_parser.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/settings/online_playback_preferences.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';

import '../support/library_fixtures.dart';
import '../support/lx_encoded_fixture.dart';
import 'online_fakes.dart';
import 'qq_auth_fakes.dart';
import 'playback_fakes.dart';

void main() {
  const high = OnlineQuality.high, file = 'M800media1.mp3';
  QqTrack song({
    int? ms = 12000,
    String? media = 'media1',
    int type = 7,
    OnlineQuality? onlyQuality,
  }) => QqTrack(
    mid: 'song1',
    songId: 42,
    mediaMid: media,
    songType: type,
    title: 'Fixture',
    album: 'A',
    artists: const ['A'],
    durationMs: ms,
    qualityCatalogKnown: onlyQuality != null,
    qualitySizes: {?onlyQuality: 4096},
  );
  Map<String, Object?> ticket([
    String path = file,
    String? wifi,
    List<String>? bases,
  ]) => {
    'midurlinfo': [
      {'songmid': 'song1', 'result': 0, 'purl': path, 'wifiurl': ?wifi},
    ],
    'sip': bases ?? ['https://first.fixture.invalid/'],
  };
  final track = song();
  late FakeQqAccountTransport signed;
  late FakeQqTransport public;
  late QqMusicClient client;
  late QqAccountApi account;
  late List<Uri> opens;
  late Uint8List full, short;
  LxMediaOpen? firstCdn;
  var firstShort = false, redirect = false;
  var expectedType = 7;
  setUp(() async {
    final session = await signedSession(MemoryQqVault());
    final clock = TestClock();
    opens = [];
    firstCdn = null;
    firstShort = false;
    redirect = false;
    expectedType = 7;
    full = mp3Fixture(kbps: 320, timing: true);
    short = mp3Fixture(kbps: 320, frames: 100, timing: true);
    signed = FakeQqAccountTransport()
      ..reply = (r) async => accountModuleResponse(r, ticket());
    public = FakeQqTransport()
      ..reply = (r) async => moduleResponse({
        'track_info': {
          'mid': 'song1',
          'id': 42,
          'type': expectedType,
          'name': 'Fixture',
          'interval': 12,
          'file': {'mediaMid': 'media1'},
        },
      });
    account = QqAccountApi(
      sessions: session,
      transport: signed,
      coordinator: clock.coordinator(),
      now: clock.now,
    );
    client = QqMusicClient(
      transport: public,
      accountApi: account,
      coordinator: clock.coordinator(),
      now: clock.now,
      mediaOpen: (u, h, s) async {
        expectSync(h.keys, isNot(contains('cookie')));
        opens.add(u);
        if (firstCdn != null && u.host.startsWith('first.')) {
          return firstCdn!(u, h, s);
        }
        if (redirect && u.host.startsWith('route.')) {
          return FixtureRangeResponse(
            status: 302,
            headers: {
              'location': [
                'https://${firstShort ? 'short' : 'full'}.fixture.invalid/$file',
              ],
            },
            body: EncodedFixtureRead(Uint8List(0), 0),
          );
        }
        final bytes =
            u.host.startsWith('short.') ||
                firstShort && u.host.startsWith('first.')
            ? short
            : full;
        return EncodedFixtureTransport(bytes).open(0, null, s);
      },
    );
    addTearDown(() async {
      client.close();
      account.close();
      await session.close();
    });
  });
  void withBackup(LxMediaOpen first, {String path = file}) {
    firstCdn = first;
    signed.reply = (r) async => accountModuleResponse(
      r,
      ticket(path, null, [
        'https://first.fixture.invalid/',
        'https://next.fixture.invalid/',
      ]),
    );
  }

  Future<void> play(
    QqTrack t, {
    bool warm = false,
    OnlineQuality quality = high,
  }) async {
    final result = warm
        ? await client.preload(
            t,
            quality,
            PcmCancellation(),
            budget: LxPreloadBudget(),
          )
        : await client.resolve(t, quality);
    if (result is ControlledOnlineStream) {
      result.input.close();
      result.owner.cancel();
    }
  }

  test(
    'file aliases and both variant names stay bound to the requested recording',
    () {
      for (final row in [
        {
          'file': {'mediaMid': 'media1'},
        },
        {'media_mid': 'media1'},
        {'mediaMid': 'media1'},
      ]) {
        expect(
          parseQqTrack({'mid': 'song1', 'name': 'n', ...row}).mediaMid,
          'media1',
        );
      }
      expect(qqPlaybackFilenames(track, high), [file, 'M800media1media1.mp3']);
      expect(qqPlaybackFilenames(song(media: null), high), [
        'M800song1song1.mp3',
        'M800song1.mp3',
      ]);
      final data = ticket();
      final row = (data['midurlinfo'] as List).single as Map;
      row.remove('result');
      row['purl'] = 'M800media1media1.mp3';
      expect(
        qqPlaybackCandidates(data, track, high).single.path,
        '/M800media1media1.mp3',
      );
      row.remove('songmid');
      expect(
        () => qqPlaybackCandidates(data, track, high),
        throwsA(isA<QqTicketFailure>()),
      );
    },
  );
  test('prefer ordinary URLs before the six-candidate limit, preserving signed queries', () {
    final data = ticket();
    data['midurlinfo'] = [
      for (var i = 0; i < 6; i++) {'result': 0, 'purl': '$file?token=$i&SrC=1'},
      {'result': 0, 'purl': '$file?token=ordinary'},
    ];
    expect(qqPlaybackCandidates(data, track, high).map((u) => u.query), [
      'token=ordinary',
      for (var i = 0; i < 5; i++) 'token=$i&SrC=1',
    ]);
  });
  for (final warm in [false, true]) {
    test(
      'an unmarked clip loses to verified full audio carrying src (warm=$warm)',
      () async {
        signed.reply = (r) async => accountModuleResponse(
          r,
          ticket('$file?src=1', 'https://short.fixture.invalid/$file'),
        );
        await play(track, warm: warm);
        expect(opens.map((u) => u.host.split('.').first), ['short', 'first']);
        expect(opens.last.query, 'src=1');
        expect(signed.requests, hasLength(1));
        expect(public.requests, isEmpty);
      },
    );
  }
  for (final warm in [true, false]) {
    for (final wifi in [true, false]) {
      test(
        'one signed ticket uses its full same-tier ${wifi ? 'wifi' : 'second CDN'} candidate (warm=$warm)',
        () async {
          firstShort = true;
          signed.reply = (r) async => accountModuleResponse(
            r,
            wifi
                ? ticket(file, 'https://next.fixture.invalid/$file')
                : ticket(file, null, [
                    'https://first.fixture.invalid/',
                    'https://next.fixture.invalid/',
                  ]),
          );
          await play(track, warm: warm);
          expect(signed.requests, hasLength(1));
          expect(opens.map((u) => u.host.split('.').first), ['first', 'next']);
          expect(public.requests, isEmpty);
        },
      );
    }
  }
  for (final warm in [false, true]) {
    test(
      'a 30-second clip retains the full 60-second Info header (warm=$warm)',
      () async {
        full = mp3Fixture(id3: false, frames: 2297, timing: true);
        final clip = EncodedFixtureTransport(
          Uint8List.sublistView(full, 0, 1148 * 417),
        );
        withBackup(
          (uri, headers, scope) => clip.open(0, null, scope),
          path: 'M500media1.mp3',
        );
        final result = play(
          song(ms: 60000),
          warm: warm,
          quality: OnlineQuality.standard,
        );
        if (warm) {
          await expectLater(
            result,
            throwsA(
              isA<OnlineException>().having(
                (e) => e.kind,
                'kind',
                OnlineErrorKind.operationRejected,
              ),
            ),
          );
        } else {
          await result;
        }
        expect(opens.map((u) => u.host), [
          'first.fixture.invalid',
          if (!warm) 'next.fixture.invalid',
        ]);
        expect(clip.readers.single.offset, (warm ? 1 : 3) * 417 + 4);
        expect(clip.readers.single.closed, isTrue);
        expect(signed.requests, hasLength(1));
        expect(public.requests, isEmpty);
      },
    );
  }
  for (final (codec, cancel) in [
    ('MP3', false),
    ('Xing', false),
    ('ADTS', false),
    ('MP3', true),
    ('Xing', true),
  ]) {
    testWidgets(
      'slow $codec frame count bounds only its CDN (cancel=$cancel)',
      (tester) async {
        final wire = EncodedFixtureTransport(switch (codec) {
          'MP3' => mp3Fixture(kbps: 320),
          'Xing' => xingVbrFixture(),
          _ => aacFixture(payloadBytes: 550),
        });
        withBackup((uri, headers, scope) async {
          final response = await wire.open(0, null, scope);
          return FixtureRangeResponse(
            status: response.status,
            headers: response.headers,
            body: _SlowRead(wire.readers.single),
          );
        });
        final caller = PcmCancellation();
        final pending = client.resolveCancellable(track, high, caller);
        await tester.pump();
        final reader = wire.readers.single;
        final offset = reader.offset;
        expect(offset, greaterThan(8192));
        await tester.pump(const Duration(seconds: 2));
        expect(reader.offset, greaterThan(offset));
        expect(opens, hasLength(1));
        if (cancel) {
          final stopped = expectLater(pending, throwsA(isA<PcmCancelled>()));
          caller.cancel();
          await stopped;
        }
        await tester.pump(const Duration(seconds: 1));
        expect(reader.closed, isTrue);
        if (!cancel) {
          expect(opens.last.host, 'next.fixture.invalid');
          final stream = await pending as ControlledOnlineStream;
          expect(stream.owner.cancelled, isFalse);
          stream.input.close();
        }
        // The late read on the closed body cannot disturb the selection.
        await tester.pump(const Duration(seconds: 1));
        expect(opens, hasLength(cancel ? 1 : 2));
        expect(signed.requests, hasLength(1));
        expect(public.requests, isEmpty);
      },
    );
  }
  EncodedFixtureTransport trailingMoov({int frames = 518, String? fault}) {
    final wire = EncodedFixtureTransport(
      m4aFixture(frames: frames, sampleSize: 550, moovAtEnd: true),
    );
    withBackup((uri, headers, scope) {
      final range = headers['range']!;
      final offset = int.parse(range.substring(6, range.length - 1));
      wire.ranges = offset > 0;
      if (offset > 0 && fault != null) wire.fault = fault;
      return wire.open(offset, headers['if-range'], scope);
    });
    return wire;
  }

  test(
    'a verified moov range enables controlled M4A readback after a 200 head',
    () async {
      final wire = trailingMoov();
      final stream =
          await client.resolve(track, high) as ControlledOnlineStream;
      final input = stream.input as ControlledEncodedInput;
      addTearDown(input.close);
      expect(input.format, ControlledAudioFormat.m4a);
      expect(input.seekable, isTrue);
      expect(wire.opens.first, (0, null));
      expect(wire.opens.last.$1, greaterThan(0));
      expect(wire.readers.first.offset, lessThan(1024));
      for (final offset in [0, input.size - 16, 32]) {
        final read = await input.openAt(offset, PcmCancellation());
        expect(await read.read(16), wire.bytes.sublist(offset, offset + 16));
        read.close();
      }
      expect(wire.opens.last, (32, wire.tag));
      expect(wire.opens.skip(1).every((r) => r.$2 == wire.tag), isTrue);
      wire.fault = 'etag';
      await expectLater(
        input.openAt(64, PcmCancellation()),
        throwsA(isA<FixtureMediaException>()),
      );
      expect(wire.readers.every((r) => r.closed), isTrue);
      expect(opens.every((u) => u.host == 'first.fixture.invalid'), isTrue);
    },
  );

  test(
    'a small trailing moov read in a 200 head alone cannot prove seeking',
    () async {
      final wire = trailingMoov(frames: 22);
      full = mp3Fixture(frames: 20, kbps: 320, timing: true);
      await play(song(ms: 511));
      expect(wire.opens, [(0, null)]);
      expect(wire.readers.single.closed, isTrue);
      expect(opens.last.host, 'next.fixture.invalid');
      expect(signed.requests, hasLength(1));
      expect(public.requests, isEmpty);
    },
  );
  for (final fault in ['200', 'offset', 'etag']) {
    test(
      'an invalid moov range ($fault) stops preload before the backup',
      () async {
        final wire = trailingMoov(fault: fault);
        await expectLater(
          play(track, warm: true),
          throwsA(
            isA<OnlineException>().having(
              (e) => e.kind,
              'kind',
              OnlineErrorKind.operationRejected,
            ),
          ),
        );
        expect(wire.opens, hasLength(2));
        expect(wire.readers.every((r) => r.closed), isTrue);
        expect(opens.every((u) => u.host == 'first.fixture.invalid'), isTrue);
        expect(signed.requests, hasLength(1));
      },
    );
  }
  test('detail correction cannot exhaust the media budget on six known clips before Web', () async {
    full = mp3Fixture(kbps: 320, frames: 1148, timing: true);
    // App has six 2.6 s clips. The exact detail says 12 s. Only the Web
    // ticket matches the original 30 s timing.
    signed.reply = (r) async {
      final params = (r.jsonBody!['req_1'] as Map)['param'] as Map;
      return accountModuleResponse(
        r,
        params['platform'] == '20'
            ? ticket()
            : ticket(file, null, [
                for (var i = 0; i < 6; i++) 'https://short.$i.fixture.invalid/',
              ]),
      );
    };
    await play(song(ms: 30000));
    expect(public.requests, hasLength(1));
    expect(signed.requests, hasLength(2));
    expect(opens, hasLength(7));
    expect(opens.toSet(), hasLength(7));
    expect(opens.last.host, 'first.fixture.invalid');
  });
  test(
    'six rejected App candidates leave all six Web candidates eligible',
    () async {
      signed.reply = (r) async {
        final params = (r.jsonBody!['req_1'] as Map)['param'] as Map;
        final web = params['platform'] == '20';
        return accountModuleResponse(
          r,
          ticket(file, null, [
            for (var i = 0; i < 6; i++)
              web && i == 5
                  ? 'https://first.fixture.invalid/'
                  : 'https://short.${web ? 'web' : 'app'}.$i.fixture.invalid/',
          ]),
        );
      };
      await play(track);
      expect(opens, hasLength(12));
      expect(opens.toSet(), hasLength(12));
      expect(opens.last.host, 'first.fixture.invalid');
      expect(signed.requests, hasLength(2));
    },
  );
  test(
    'a proven short App candidate leaves preload budget for full Web audio',
    () async {
      signed.reply = (r) async {
        final params = (r.jsonBody!['req_1'] as Map)['param'] as Map;
        return accountModuleResponse(
          r,
          ticket(file, null, [
            params['platform'] == '20'
                ? 'https://next.fixture.invalid/'
                : 'https://short.fixture.invalid/',
          ]),
        );
      };
      await play(track, warm: true);
      expect(opens.map((u) => u.host.split('.').first), ['short', 'next']);
      expect(signed.requests, hasLength(2));
      expect(public.requests, isEmpty);
    },
  );
  test('Web filters six App duplicates before its cap without filtering the cached ticket', () async {
    final repeated = [
      for (var i = 0; i < 6; i++) 'https://short.$i.fixture.invalid/',
    ];
    signed.reply = (r) async {
      final params = (r.jsonBody!['req_1'] as Map)['param'] as Map;
      return accountModuleResponse(
        r,
        ticket(file, null, [
          ...repeated,
          if (params['platform'] == '20') 'https://next.fixture.invalid/',
        ]),
      );
    };
    await play(track);
    expect(opens.map((u) => u.host), [
      for (final base in repeated) Uri.parse(base).host,
      'next.fixture.invalid',
    ]);
    final original = await account.playbackTicket(track, high, web: true);
    expect(original.candidates, hasLength(6));
    expect(original.uri.host, 'short.0.fixture.invalid');
    expect(signed.requests, hasLength(2));
  });
  testWidgets(
    'a stalled CDN cannot consume the whole QQ selection or leak a late response',
    (tester) async {
      final lateReply = Completer<FixtureRangeResponse>();
      late PcmCancellation request;
      withBackup((_, _, scope) {
        request = scope;
        return lateReply.future;
      });
      final pending = play(track);
      await tester.pump();
      expect(request.cancelled, isFalse);
      await tester.pump(const Duration(seconds: 5));
      expect(request.cancelled, isTrue);
      await pending;
      expect(opens.map((u) => u.host), [
        'first.fixture.invalid',
        'next.fixture.invalid',
      ]);
      final body = EncodedFixtureRead(Uint8List(0), 0);
      lateReply.complete(
        FixtureRangeResponse(status: 200, headers: {}, body: body),
      );
      await tester.pump();
      expect(body.closed, isTrue);
      expect(signed.requests, hasLength(1));
    },
  );
  test(
    'QQ exhaustion distinguishes measured short audio from an empty Web ticket',
    () async {
      signed.reply = (r) async {
        final params = (r.jsonBody!['req_1'] as Map)['param'] as Map;
        return accountModuleResponse(
          r,
          params['platform'] == '20'
              ? ticket('')
              : ticket(file, null, ['https://short.fixture.invalid/']),
        );
      };
      await expectLater(
        play(song(onlyQuality: high)),
        throwsA(
          isA<LxPlaybackSelectionFailure>()
              .having(
                (e) => e.audio?.issue,
                'measured failure',
                LxAudioCheckIssue.wrongDuration,
              )
              .having((e) => e.audio?.expectedMs, 'original duration', 12000)
              .having((e) => e.candidates, 'failed candidates', 2),
        ),
      );
      expect(signed.requests, hasLength(2));
      expect(opens, hasLength(1));
      expect(public.requests, hasLength(1));
    },
  );
  test(
    'an App format failure leaves the same-tier Web ticket eligible',
    () async {
      firstCdn = (_, _, s) =>
          EncodedFixtureTransport(Uint8List(128)).open(0, null, s);
      signed.reply = (r) async {
        final params = (r.jsonBody!['req_1'] as Map)['param'] as Map;
        return accountModuleResponse(
          r,
          ticket(file, null, [
            params['platform'] == '20'
                ? 'https://next.fixture.invalid/'
                : 'https://first.fixture.invalid/',
          ]),
        );
      };
      await play(track);
      expect(opens.map((u) => u.host.split('.').first), ['first', 'next']);
      expect(signed.requests, hasLength(2));
    },
  );
  for (final status in [500, 502]) {
    test(
      'signed App HTTP $status retains diagnostic evidence and tries Web',
      () async {
        final recorder = DiagnosticRecorder()..setEnabled(true);
        addTearDown(recorder.dispose);
        signed.reply = (r) async {
          final params = (r.jsonBody!['req_1'] as Map)['param'] as Map;
          expect((params['filename'] as List).first, file);
          return params['platform'] == '23'
              ? accountResponse('private response body', status: status)
              : accountModuleResponse(r, ticket());
        };
        final stream = await client.resolveCancellable(
          track,
          high,
          PcmCancellation(),
          trace: recorder.begin(DiagnosticOperation.playback),
        ) as ControlledOnlineStream;
        addTearDown(stream.input.close);
        expect(stream.effectiveQuality, high);
        expect(signed.requests, hasLength(2));
        expect(opens, hasLength(1));
        final log = utf8.decode(recorder.export({}).bytes);
        expect(log, isNot(contains('private response body')));
        expect(log, isNot(contains('fixture.invalid')));
        final event = (jsonDecode(log)['events'] as List).singleWhere(
          (e) => e['event'] == 'qqTicketFailure',
        );
        expect(
          [
            event['ticketChannel'],
            event['quality'],
            event['status'],
            event['reason'],
          ],
          ['app', 'high', status, 'transport'],
        );
      },
    );
  }
  test(
    'Web 104003 stops the account and retains earlier duration evidence',
    () async {
      firstShort = true;
      signed.reply = (r) async => signed.requests.length == 1
          ? accountModuleResponse(r, ticket())
          : accountModuleResponse(r, {}, code: 104003);
      await expectLater(
        play(track),
        throwsA(
          isA<LxPlaybackSelectionFailure>()
              .having(
                (e) => e.audio?.issue,
                'issue',
                LxAudioCheckIssue.wrongDuration,
              )
              .having((e) => e.source, 'source', DiagnosticSource.qq)
              .having((e) => e.candidates, 'failures', 2),
        ),
      );
      expect(signed.requests, hasLength(2));
      expect(opens, hasLength(1));
    },
  );
  test(
    'an invalid CDN redirect is never opened and a separate URL can play',
    () async {
      final body = EncodedFixtureRead(Uint8List(0), 0);
      withBackup(
        (_, _, _) async => FixtureRangeResponse(
          status: 302,
          headers: {
            'location': ['https://127.0.0.1/$file'],
          },
          body: body,
        ),
      );
      await play(track);
      expect(body.closed, isTrue);
      expect(opens.map((u) => u.host), [
        'first.fixture.invalid',
        'next.fixture.invalid',
      ]);
      expect(signed.requests, hasLength(1));
    },
  );
  test('an invalid ticket row is still a protocol failure', () async {
    signed.reply = (r) async => accountModuleResponse(r, {
      'midurlinfo': [
        {'result': 'bad', 'purl': file, 'songmid': track.mid},
      ],
    });
    await expectLater(
      play(track),
      throwsA(
        isA<QqTicketFailure>().having(
          (e) => e.issue,
          'issue',
          QqTicketIssue.invalidRow,
        ),
      ),
    );
    expect(signed.requests, hasLength(1));
    expect(opens, isEmpty);
  });
  for (final status in [401, 403]) {
    for (final warm in [false, true]) {
      test(
        'CDN $status leaves the next ticket URL eligible (warm=$warm)',
        () async {
          withBackup(
            (_, _, _) async => FixtureRangeResponse(
              status: status,
              headers: {},
              body: EncodedFixtureRead(Uint8List(0), 0),
            ),
          );
          await play(track, warm: warm);
          expect(opens.map((u) => u.host.split('.').first), ['first', 'next']);
          expect(signed.requests, hasLength(1));
        },
      );
    }
  }
  test('all denied QQ media leaves the selected backup eligible', () async {
    final backup = FakePlaybackSource('backup');
    final registry = MusicSourceRegistry(
      qq: client,
      thirdPartySources: [
        MusicSourceRegistration(name: 'backup', resolver: backup),
      ],
    );
    addTearDown(registry.close);
    firstCdn = (_, _, _) async => FixtureRangeResponse(
      status: 403,
      headers: {},
      body: EncodedFixtureRead(Uint8List(0), 0),
    );
    signed.reply = (r) async {
      final params = (r.jsonBody!['req_1'] as Map)['param'] as Map;
      return accountModuleResponse(
        r,
        ticket((params['filename'] as List).first as String),
      );
    };
    final result = await registry.resolve(
      track,
      high,
      fallbackOrder: ['backup'],
    );
    expect(result.sourceId, 'backup');
    expect(signed.requests, hasLength(4));
    expect(backup.calls, hasLength(1));
  });
  test(
    'both rejected high-tier channels can yield to verified standard audio',
    () async {
      final files = <String>[];
      signed.reply = (r) async {
        final params = (r.jsonBody!['req_1'] as Map)['param'] as Map;
        final name = (params['filename'] as List).first as String;
        files.add(name);
        return accountModuleResponse(
          r,
          ticket(name, null, [
            name.startsWith('M800')
                ? 'https://short.fixture.invalid/'
                : 'https://next.fixture.invalid/',
          ]),
        );
      };
      full = mp3Fixture(timing: true);
      final result = await client.resolve(track, high);
      expect(result.requestedQuality, high);
      expect(result.effectiveQuality, OnlineQuality.standard);
      expect(files, [file, file, 'M500media1.mp3']);
      if (result is ControlledOnlineStream) {
        result.input.close();
        result.owner.cancel();
      }
    },
  );
  test(
    'quality fallback cannot request files excluded by the exact catalog',
    () async {
      final files = <String>[];
      signed.reply = (r) async {
        final params = (r.jsonBody!['req_1'] as Map)['param'] as Map;
        final name = (params['filename'] as List).first as String;
        files.add(name);
        return accountModuleResponse(
          r,
          ticket(name, null, ['https://short.fixture.invalid/']),
        );
      };
      final exact = QqTrack(
        mid: track.mid,
        songId: track.songId,
        mediaMid: track.mediaMid,
        songType: track.songType,
        title: track.title,
        artists: track.artists,
        album: track.album,
        durationMs: track.durationMs,
        qualityCatalogKnown: true,
        qualitySizes: const {high: 4096},
      );
      await expectLater(play(exact), throwsA(isA<LxAudioCheckFailure>()));
      expect(files, [file, file]);
    },
  );
  testWidgets('one QQ deadline bounds empty tickets across all tiers', (
    tester,
  ) async {
    final entered = Completer<void>();
    signed.reply = (r) async {
      entered.complete();
      await Completer<void>().future;
      return accountModuleResponse(r, ticket());
    };
    final pending = client.resolve(track, high);
    final failed = expectLater(
      pending,
      throwsA(
        isA<OnlineException>().having(
          (e) => e.kind,
          'kind',
          OnlineErrorKind.transport,
        ),
      ),
    );
    await tester.pump();
    await entered.future;
    await tester.pump(const Duration(seconds: 15));
    await failed;
    expect(signed.requests, hasLength(1));
    expect(opens, isEmpty);
  });
  test(
    'manual signed retry obtains new tickets after rejected cached media',
    () async {
      var recovered = false;
      signed.reply = (r) async {
        final params = (r.jsonBody!['req_1'] as Map)['param'] as Map;
        return accountModuleResponse(
          r,
          ticket((params['filename'] as List).first as String, null, [
            recovered
                ? 'https://next.fixture.invalid/'
                : 'https://short.fixture.invalid/',
          ]),
        );
      };
      await expectLater(play(track), throwsA(isA<OnlineException>()));
      final oldTickets = signed.requests.length;
      recovered = true;
      // Ordinary repeats still share provisional tickets.
      await expectLater(play(track), throwsA(isA<OnlineException>()));
      expect(signed.requests, hasLength(oldTickets));
      final result = await client.resolveCancellable(
        track,
        high,
        PcmCancellation(),
        manualRetry: true,
      );
      expect(result.effectiveQuality, high);
      expect(signed.requests, hasLength(oldTickets + 1));
      expect(opens.last.host, 'next.fixture.invalid');
      if (result is ControlledOnlineStream) {
        result.input.close();
        result.owner.cancel();
      }
    },
  );
  test(
    'manual anonymous retry obtains a new ticket after a transient miss',
    () async {
      final clock = TestClock();
      var recovered = false;
      final transport = FakeQqTransport()
        ..reply = (r) async {
          if (!recovered) {
            throw const OnlineException(OnlineErrorKind.transport);
          }
          return moduleResponse(ticket());
        };
      final anonymous = QqMusicClient(
        transport: transport,
        coordinator: clock.coordinator(),
        mediaOpen: (_, _, s) => EncodedFixtureTransport(full).open(0, null, s),
      );
      addTearDown(anonymous.close);
      await expectLater(
        anonymous.resolve(track, high),
        throwsA(isA<OnlineException>()),
      );
      final attempts = transport.requests.length;
      recovered = true;
      await expectLater(
        anonymous.resolve(track, high),
        throwsA(isA<OnlineException>()),
      );
      expect(transport.requests, hasLength(attempts));
      final result = await anonymous.resolveCancellable(
        track,
        high,
        PcmCancellation(),
        manualRetry: true,
      );
      expect(transport.requests, hasLength(attempts + 1));
      expect(result.effectiveQuality, high);
      if (result is ControlledOnlineStream) {
        result.input.close();
        result.owner.cancel();
      }
    },
  );
  test(
    'manual anonymous retry refreshes a cached rejected media ticket',
    () async {
      final clock = TestClock();
      var recovered = false;
      final transport = FakeQqTransport()
        ..reply = (r) async {
          final params = (r.jsonBody!['req_1'] as Map)['param'] as Map;
          final names = params['filename'] as List?;
          if (names == null) {
            return moduleResponse({
              'track_info': {
                'mid': 'song1',
                'id': 42,
                'type': 7,
                'name': 'Fixture',
                'interval': 12,
                'file': {'mediaMid': 'media1'},
              },
            });
          }
          return moduleResponse(
            ticket(names.first as String, null, [
              recovered
                  ? 'https://next.fixture.invalid/'
                  : 'https://short.fixture.invalid/',
            ]),
          );
        };
      final anonymous = QqMusicClient(
        transport: transport,
        coordinator: clock.coordinator(),
        mediaOpen: (uri, _, s) => EncodedFixtureTransport(
          uri.host.startsWith('short.') ? short : full,
        ).open(0, null, s),
      );
      addTearDown(anonymous.close);
      await expectLater(
        anonymous.resolve(track, high),
        throwsA(isA<OnlineException>()),
      );
      final oldTickets = transport.requests.length;
      recovered = true;
      await expectLater(
        anonymous.resolve(track, high),
        throwsA(isA<OnlineException>()),
      );
      expect(transport.requests, hasLength(oldTickets));
      final result = await anonymous.resolveCancellable(
        track,
        high,
        PcmCancellation(),
        manualRetry: true,
      );
      expect(transport.requests, hasLength(oldTickets + 1));
      expect(result.effectiveQuality, high);
      if (result is ControlledOnlineStream) {
        result.input.close();
        result.owner.cancel();
      }
    },
  );
  test('manual signed retry revisits transient ticket failures', () async {
    var recovered = false;
    signed.reply = (r) async {
      if (!recovered) {
        throw const OnlineException(OnlineErrorKind.transport);
      }
      return accountModuleResponse(r, ticket());
    };
    await expectLater(play(track), throwsA(isA<OnlineException>()));
    final attempts = signed.requests.length;
    recovered = true;
    await expectLater(play(track), throwsA(isA<OnlineException>()));
    expect(signed.requests, hasLength(attempts));
    final result = await client.resolveCancellable(
      track,
      high,
      PcmCancellation(),
      manualRetry: true,
    );
    expect(signed.requests, hasLength(attempts + 1));
    if (result is ControlledOnlineStream) {
      result.input.close();
      result.owner.cancel();
    }
  });
  for (final signedIn in [false, true]) {
    test(
      'native rejection skips the original QQ address, redirect target and its aliases (signed=$signedIn)',
      () async {
        redirect = true;
        final data = ticket(file, null, [
          'https://route.one.fixture.invalid/',
          'https://full.fixture.invalid/',
          'https://route.two.fixture.invalid/',
          'https://next.fixture.invalid/',
        ]);
        signed.reply = (r) async => accountModuleResponse(r, data);
        public.reply = (r) async => moduleResponse(data);
        final source = signedIn
            ? client
            : QqMusicClient(
                transport: public,
                coordinator: TestClock().coordinator(),
                mediaOpen: client.mediaOpen,
              );
        if (!signedIn) addTearDown(source.close);
        final registry = MusicSourceRegistry(qq: source);
        addTearDown(registry.close);
        final selection = PlaybackRecovery();
        final first = await registry.resolve(
          track,
          high,
          recovery: selection,
        ) as ControlledOnlineStream;
        selection.reject(first);
        first.input.close();
        final result = await registry.resolve(
          track,
          high,
          recovery: selection,
        ) as ControlledOnlineStream;
        result.input.close();
        expect(opens.map((uri) => uri.host), [
          'route.one.fixture.invalid',
          'full.fixture.invalid',
          'route.two.fixture.invalid',
          'next.fixture.invalid',
        ]);
        expect(signed.requests.length + public.requests.length, 1);
        expect(result.effectiveQuality, high);
      },
    );
  }
  for (final code in [104003, 98765]) {
    test(
      'manual ticket retry scopes the cached business refusal $code',
      () async {
        var recovered = false;
        signed.reply = (r) async => accountModuleResponse(
          r,
          recovered ? ticket() : {},
          code: recovered ? 0 : code,
        );
        await expectLater(play(track), throwsA(isA<OnlineException>()));
        recovered = true;
        await expectLater(play(track), throwsA(isA<OnlineException>()));
        expect(signed.requests, hasLength(1));
        final pending = client.resolveCancellable(
          track,
          high,
          PcmCancellation(),
          manualRetry: true,
        );
        if (code == 104003) {
          final result = await pending;
          expect(result.effectiveQuality, high);
          expect(signed.requests, hasLength(2));
          if (result is ControlledOnlineStream) {
            result.input.close();
            result.owner.cancel();
          }
        } else {
          await expectLater(pending, throwsA(isA<OnlineException>()));
          expect(signed.requests, hasLength(1));
        }
      },
    );
  }
  test('web compatibility is a single same-account same-tier ticket, not a lower tier', () async {
    signed.reply = (r) async {
      final p = ((r.jsonBody!['req_1'] as Map)['param'] as Map);
      final web = p['platform'] == '20';
      expect(r.cookie, contains('fixture-key'));
      expect((p['filename'] as List).first, file);
      expect(p.containsKey('quality'), !web);
      return accountModuleResponse(r, web ? ticket() : ticket(''));
    };
    await play(track);
    expect(signed.requests, hasLength(2));
    expect(opens, hasLength(1));
    expect(public.requests, isEmpty);
  });
  test('an empty signed speculative ticket never becomes a successful ticket cache entry', () async {
    var ready = false;
    signed.reply = (r) async =>
        accountModuleResponse(r, ready ? ticket() : ticket(''));
    await expectLater(play(track, warm: true), throwsA(isA<QqTicketFailure>()));
    expect(signed.requests, hasLength(4));
    expect(
      signed.requests.map((r) {
        final params = (r.jsonBody!['req_1'] as Map)['param'] as Map;
        return (params['platform'], (params['filename'] as List).first);
      }),
      [
        ('23', file),
        ('20', file),
        ('23', 'M500media1.mp3'),
        ('20', 'M500media1.mp3'),
      ],
    );
    expect(opens, isEmpty);
    ready = true;
    await play(track);
    expect(signed.requests, hasLength(5));
  });
  test('a soft foreground ticket miss is paced but does not hide a later valid ticket', () async {
    var ready = false;
    signed.reply = (r) async =>
        accountModuleResponse(r, ready ? ticket() : ticket(''));
    await expectLater(play(track), throwsA(isA<QqTicketFailure>()));
    ready = true;
    await play(track);
    expect(signed.requests, hasLength(5));
    expect(opens, hasLength(1));
  });
  test('a recovered redirected representation can play immediately after a short preload', () async {
    redirect = true;
    firstShort = true;
    signed.reply = (r) async =>
        accountModuleResponse(r, ticket('https://route.fixture.invalid/$file'));
    final exact = song(onlyQuality: high);
    await expectLater(
      play(exact, warm: true),
      throwsA(
        isA<LxAudioCheckFailure>().having(
          (e) => e.issue,
          'issue',
          LxAudioCheckIssue.wrongDuration,
        ),
      ),
    );
    firstShort = false;
    await play(exact);
    expect(opens.map((u) => u.host.split('.').first), [
      'route',
      'short',
      'route',
      'full',
    ]);
    expect(signed.requests, hasLength(2));
  });
  test('lookup of missing original metadata precedes the ticket and accepts authoritative type for the same numeric ID', () async {
    expectedType = 7;
    signed.reply = (r) async {
      expect(public.requests, hasLength(1));
      final p = (r.jsonBody!['req_1'] as Map)['param'] as Map;
      expect(p['songtype'], [7, 7]);
      expect((p['filename'] as List).first, file);
      return accountModuleResponse(r, ticket());
    };
    await play(song(media: null, ms: null, type: 0));
    expect(opens, hasLength(1));
  });
  test(
    'the first ticket uses the ceiling from newly acquired QQ detail',
    () async {
      public.reply = (r) async => moduleResponse({
        'track_info': {
          'mid': 'song1',
          'id': 42,
          'type': 7,
          'name': 'Fixture',
          'interval': 12,
          'file': {'mediaMid': 'media1', 'size_320mp3': 480000},
        },
      });
      final stream = await client.resolve(
        song(media: null),
        OnlineQuality.hiRes,
      ) as ControlledOnlineStream;
      addTearDown(stream.input.close);
      expect(stream.requestedQuality, OnlineQuality.hiRes);
      expect(stream.effectiveQuality, high);
      expect(public.requests, hasLength(1));
      final request = signed.requests.single.jsonBody!['req_1'] as Map;
      expect((request['param'] as Map)['filename'].first, file);
    },
  );
  for (final detail in [
    'high',
    'standard',
    'absent',
    'different',
    'transport',
  ]) {
    test(
      'a sparse 128k list row checks exact detail before its first ticket: $detail',
      () async {
        final sparse = parseQqTrack({
          'mid': 'song1',
          'id': 42,
          'type': 7,
          'name': 'Fixture',
          'interval': 12,
          'file': {'media_mid': 'media1', 'size_128mp3': 100},
        });
        expect(sparse.qualityCatalogKnown, isFalse);
        public.reply = (r) async {
          if (detail == 'transport') {
            throw const OnlineException(OnlineErrorKind.transport);
          }
          return moduleResponse({
            'track_info': {
              'mid': 'song1',
              'id': 42,
              'type': 7,
              'name': 'Fixture',
              'interval': 12,
              'file': {
                'media_mid': detail == 'different' ? 'other' : 'media1',
                if (detail != 'absent') 'size_128mp3': 100,
                if (detail == 'high') 'size_320mp3': 300,
              },
            },
          });
        };
        final expected = detail == 'standard' ? OnlineQuality.standard : high;
        final expectedFile = detail == 'standard' ? 'M500media1.mp3' : file;
        full = mp3Fixture(kbps: detail == 'standard' ? 128 : 320, timing: true);
        signed.reply = (r) async {
          expect(public.requests, hasLength(1));
          final p = (r.jsonBody!['req_1'] as Map)['param'] as Map;
          expect((p['filename'] as List).first, expectedFile);
          return accountModuleResponse(r, ticket(expectedFile));
        };
        final stream =
            await client.resolve(sparse, high) as ControlledOnlineStream;
        addTearDown(() {
          stream.input.close();
          stream.owner.cancel();
        });
        expect(stream.requestedQuality, high);
        expect(stream.effectiveQuality, expected);
        expect(public.requests, hasLength(1));
        expect(signed.requests, hasLength(1));
      },
    );
  }
  test(
    'preloading a partial catalog keeps the requested tier within its budget',
    () async {
      final sparse = parseQqTrack({
        'mid': 'song1',
        'id': 42,
        'type': 7,
        'name': 'Fixture',
        'interval': 12,
        'file': {'media_mid': 'media1', 'size_128mp3': 100},
      });
      await play(sparse, warm: true);
      expect(public.requests, isEmpty);
      final p =
          (signed.requests.single.jsonBody!['req_1'] as Map)['param'] as Map;
      expect((p['filename'] as List).first, file);
    },
  );
  test('one identity-checked detail can correct stale duration; a different recording cannot', () async {
    await play(song(ms: 30000));
    expect(signed.requests, hasLength(1));
    expect(public.requests, hasLength(1));
    expect(opens, hasLength(2));
    expect(
      track.matchesDetail(
        QqTrack(
          mid: 'song1',
          songId: 444,
          mediaMid: 'media1',
          songType: 7,
          title: 'Fixture',
          album: 'A',
          artists: const [],
        ),
      ),
      false,
    );
    expect(track.matchesDetail(song(media: 'otherMedia')), false);
  });
  test(
    'early file lookup does not discard a valid original duration',
    () async {
      // The detail provides the file name, but its 12 s duration is stale.
      full = mp3Fixture(kbps: 320, frames: 1148, timing: true);
      await play(song(ms: 30000, media: null));
      expect(public.requests, hasLength(1));
      expect(signed.requests, hasLength(1));
      expect(opens, hasLength(1));
    },
  );
  test('a previously fetched exact detail can still correct a stale list duration once', () async {
    await play(song(ms: 30000, media: null));
    expect(public.requests, hasLength(1));
    expect(signed.requests, hasLength(1));
    expect(opens, hasLength(2));
  });
  test(
    'a detail missing both known recording IDs cannot legitimize a short clip',
    () async {
      public.reply = (r) async => moduleResponse({
        'track_info': {
          'mid': 'song1',
          'type': 7,
          'name': 'Fixture',
          'interval': 12,
        },
      });
      await expectLater(
        play(song(ms: 265000, onlyQuality: high)),
        throwsA(
          isA<LxAudioCheckFailure>().having(
            (e) => e.issue,
            'issue',
            LxAudioCheckIssue.wrongDuration,
          ),
        ),
      );
      expect(public.requests, hasLength(1));
      expect(opens, hasLength(1));
    },
  );
  for (final q in [OnlineQuality.high, OnlineQuality.hiRes]) {
    test('same codec does not certify a lower spec under ${q.name}', () async {
      full = q == high ? mp3Fixture(timing: true) : flacFixture();
      signed.reply = (r) async => accountModuleResponse(
        r,
        ticket(q == high ? file : 'RS01media1.flac'),
      );
      for (final warm in [true, false]) {
        await expectLater(
          play(
            song(onlyQuality: q),
            quality: q,
            warm: warm,
          ),
          throwsA(
            isA<LxAudioCheckFailure>().having(
              (e) => e.issue,
              'issue',
              LxAudioCheckIssue.wrongQuality,
            ),
          ),
        );
      }
    });
  }
  for (final status in [403, 429, 503]) {
    test(
      'no more candidates or other channel after protected HTTP $status',
      () async {
        signed.reply = (r) async => accountResponse({}, status: status);
        await expectLater(play(track), throwsA(isA<OnlineException>()));
        await expectLater(
          client.resolveCancellable(
            track,
            high,
            PcmCancellation(),
            manualRetry: true,
          ),
          throwsA(isA<OnlineException>()),
        );
        expect(signed.requests, hasLength(1));
        expect(public.requests, isEmpty);
        expect(opens, isEmpty);
      },
    );
  }
  Completer<QqVerificationResult?> promptForTicket() {
    final prompt = Completer<QqVerificationResult?>();
    account.verify = (_) => prompt.future;
    signed.reply = (r) async {
      if (signed.requests.length > 1) return accountModuleResponse(r, ticket());
      return accountResponse({
        'code': 0,
        'req_1': {
          'code': 20276,
          'data': {},
          'securityURL': 'https://ssl.captcha.qq.com/verify',
        },
      });
    };
    return prompt;
  }

  const verified = QqVerificationResult(cookie: 'proof=fixture-proof');
  testWidgets('a foreground challenge can take longer than the QQ deadline', (
    tester,
  ) async {
    final prompt = promptForTicket();
    final playing = expectLater(play(track), completes);
    await tester.pump();
    await tester.pump(const Duration(seconds: 18));
    expect(signed.requests, hasLength(1));
    expect(opens, isEmpty);
    prompt.complete(verified);
    await tester.pump();
    await playing;
    expect(signed.requests, hasLength(2));
    expect(opens, hasLength(1));
  });

  testWidgets('long verification leaves time for ordered decoder recovery', (
    tester,
  ) async {
    final prompt = promptForTicket();
    final backup = FakePlaybackSource('backup');
    final registry = MusicSourceRegistry(
      qq: client,
      thirdPartySources: [
        MusicSourceRegistration(name: 'Backup', resolver: backup),
      ],
    );
    addTearDown(registry.close);
    final settings = OnlinePlaybackSettingsController(
      MemoryPlaybackPreferencesStore()
        ..value = const OnlinePlaybackPreferences(
          quality: high,
          fallbackOrder: ['backup'],
        ),
    );
    addTearDown(settings.dispose);
    // This engine only accepts the backup's direct URL. QQ's checked encoded
    // input must reach the engine before the controller reselects.
    final engine = FakeAudioEngine();
    addTearDown(engine.dispose);
    final playback = OnlinePlaybackController(
      engine: engine,
      settings: settings,
      resolver: TrackPlaybackResolver(
        sources: registry,
        matchLocal: (_, _) async => LocalPlaybackResolution(
          status: LocalPlaybackStatus.noMatch,
          reason: LocalPlaybackReason.noCandidates,
          candidates: [],
        ),
        prepareLocal: (file) async => file,
      ),
      confirmLocal: (_, _) async => fail('No local candidates'),
    );
    addTearDown(playback.dispose);
    final playing = playback.playQueue([song(onlyQuality: high)]);
    await tester.pump();
    await tester.pump(const Duration(seconds: 75));
    expect(playback.isLoading, isTrue);
    expect(backup.calls, isEmpty);
    prompt.complete(verified);
    await tester.pump();
    expect(await playing, isTrue);
    expect(opens, hasLength(1));
    expect(backup.calls, hasLength(1));
    expect(engine.opened.single.uri, contains('audio.example'));
    expect(playback.error, isNull);
  });

  testWidgets(
    'verification preserves the time already spent requesting tickets',
    (tester) async {
      final prompt = promptForTicket();
      final reply = signed.reply;
      final stalled = Completer<void>();
      signed.reply = (request) async {
        if (signed.requests.length == 1) {
          await Future<void>.delayed(const Duration(seconds: 9));
        } else {
          await stalled.future;
        }
        return reply(request);
      };
      Object? failure;
      final pending = client
          .resolveCancellable(
            track,
            high,
            PcmCancellation(),
            deadlines: PlaybackDeadlines(
              clock: tester.binding.clock.stopwatch(),
            ),
          )
          .then<void>(
            (_) => fail('Unexpected ticket'),
            onError: (Object e) {
              failure = e;
            },
          );
      await tester.pump();
      await tester.pump(const Duration(seconds: 9));
      await tester.pump(const Duration(seconds: 18));
      expect(failure, isNull);
      prompt.complete(verified);
      await tester.pump();
      expect(signed.requests, hasLength(2));
      await tester.pump(const Duration(seconds: 5));
      expect(failure, isNull);
      await tester.pump(const Duration(seconds: 1));
      expect(
        failure,
        isA<OnlineException>().having(
          (e) => e.kind,
          'kind',
          OnlineErrorKind.transport,
        ),
      );
      stalled.complete();
      await tester.pump();
      await pending;
      expect(opens, isEmpty);
    },
  );

  testWidgets('cancelling during verification prevents a late ticket retry', (
    tester,
  ) async {
    final prompt = promptForTicket();
    final scope = PcmCancellation();
    final stopped = expectLater(
      client.resolveCancellable(track, high, scope),
      throwsA(isA<PcmCancelled>()),
    );
    await tester.pump();
    scope.cancel();
    await stopped;
    prompt.complete(verified);
    await tester.pump();
    expect(signed.requests, hasLength(1));
    expect(opens, isEmpty);
  });

  test('cancelled foreground caller cannot open verification on late ticket completion', () async {
    final sent = Completer<void>(), reply = Completer<void>();
    var prompts = 0;
    account.verify = (_) async {
      prompts++;
      return null;
    };
    signed.reply = (r) async {
      sent.complete();
      await reply.future;
      return accountResponse({
        'code': 0,
        'req_1': {
          'code': 20276,
          'data': {},
          'securityURL': 'https://ssl.captcha.qq.com/verify',
        },
      });
    };
    final scope = PcmCancellation();
    final old = expectLater(
      client.resolveCancellable(track, high, scope),
      throwsA(isA<PcmCancelled>()),
    );
    await sent.future;
    scope.cancel();
    await old;
    reply.complete();
    await Future<void>.delayed(Duration.zero);
    expect(prompts, 0);
    expect(opens, isEmpty);
  });
}

final class _SlowRead implements ControlledPcmRead {
  _SlowRead(this.inner);
  final EncodedFixtureRead inner;

  @override
  Future<Uint8List> read(int maximum) async {
    if (inner.offset >= 8192) {
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    return inner.read(maximum);
  }

  @override
  void close() => inner.close();
}
