import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_preload_budget.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_music_client.dart';
import 'package:motif/online/qq/qq_request_protocol.dart';
import 'package:motif/online/qq/qq_response_parser.dart';
import 'package:motif/online/qq/qq_track.dart';

import '../support/lx_encoded_fixture.dart';
import 'online_fakes.dart';
import 'qq_auth_fakes.dart';

void main() {
  const high = OnlineQuality.high, file = 'M800media1.mp3';
  QqTrack song({int? ms = 12000, String? media = 'media1', int type = 7}) =>
      QqTrack(
        mid: 'song1',
        songId: 42,
        mediaMid: media,
        songType: type,
        title: 'Fixture',
        album: 'A',
        artists: const ['A'],
        durationMs: ms,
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
  var firstShort = false, redirect = false;
  var expectedType = 7;
  setUp(() async {
    final session = await signedSession(MemoryQqVault());
    final clock = TestClock();
    opens = [];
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
        expect(h.keys, isNot(contains('cookie')));
        opens.add(u);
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
    expect(signed.requests, hasLength(2));
    expect(opens, isEmpty);
    ready = true;
    await play(track);
    expect(signed.requests, hasLength(3));
  });
  test('a soft foreground ticket miss is paced but does not hide a later valid ticket', () async {
    var ready = false;
    signed.reply = (r) async =>
        accountModuleResponse(r, ready ? ticket() : ticket(''));
    await expectLater(play(track), throwsA(isA<QqTicketFailure>()));
    ready = true;
    await play(track);
    expect(signed.requests, hasLength(3));
    expect(opens, hasLength(1));
  });
  test('a recovered redirected representation can play immediately after a short preload', () async {
    redirect = true;
    firstShort = true;
    signed.reply = (r) async =>
        accountModuleResponse(r, ticket('https://route.fixture.invalid/$file'));
    await expectLater(play(track, warm: true), throwsA(isA<LxPreloadLimit>()));
    firstShort = false;
    await play(track);
    expect(opens.map((u) => u.host.split('.').first), [
      'route',
      'short',
      'route',
      'full',
    ]);
    expect(signed.requests, hasLength(1));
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
  for (final q in [OnlineQuality.high, OnlineQuality.hiRes]) {
    test('same codec does not certify a lower spec under ${q.name}', () async {
      full = q == high ? mp3Fixture(timing: true) : flacFixture();
      signed.reply = (r) async => accountModuleResponse(
        r,
        ticket(q == high ? file : 'RS01media1.flac'),
      );
      for (final warm in [true, false]) {
        await expectLater(
          play(track, quality: q, warm: warm),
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
  for (final status in [403, 429]) {
    test(
      'no more candidates or other channel after protected HTTP $status',
      () async {
        signed.reply = (r) async => accountResponse({}, status: status);
        await expectLater(play(track), throwsA(isA<OnlineException>()));
        expect(signed.requests, hasLength(1));
        expect(public.requests, isEmpty);
        expect(opens, isEmpty);
      },
    );
  }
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
