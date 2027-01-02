import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';
import 'package:motif/online/application/next_track_preloader.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/lx_preload_budget.dart';
import 'package:motif/online/lx/lx_request_error.dart';
import 'package:motif/online/lx/lx_selection_failure.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/network/qq_http_transport.dart';
import 'package:motif/online/qq/auth/qq_auth_client.dart';
import 'package:motif/online/qq/auth/qq_credential.dart';
import 'package:motif/online/qq/auth/qq_session_manager.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_music_client.dart';
import 'package:motif/settings/online_playback_preferences.dart';

import '../support/lx_catalog_fixture.dart';
import '../support/lx_encoded_fixture.dart';
import 'online_fakes.dart';
import 'playback_fakes.dart';

import 'package:motif/online/lx/lx_audio_check.dart';

import 'qq_auth_fakes.dart';
import 'request_coordinator_test.dart' show kind;

void main() {
  final track = catalogTrack(duration: 12000);
  Map<String, Object?> ticket([String prefix = 'M500', String ext = 'mp3']) => {
    'midurlinfo': [
      {
        'result': 0,
        'songmid': track.mid,
        'purl': '$prefix${track.mediaMid}.$ext',
      },
    ],
    'sip': ['https://audio.fixture.invalid/'],
  };
  late TestClock clock;
  late FakeQqTransport public;
  late FakeQqAccountTransport signed;
  late EncodedFixtureTransport media;
  late List<Map<String, String>> mediaHeaders;
  QqSessionManager? sessions;
  QqAccountApi? account;
  QqMusicClient? client;

  setUp(() {
    clock = TestClock();
    public = FakeQqTransport()..reply = (_) async => moduleResponse(ticket());
    signed = FakeQqAccountTransport()
      ..reply = (req) async => accountModuleResponse(req, ticket());
    media = EncodedFixtureTransport(mp3Fixture(timing: true));
    mediaHeaders = [];
  });
  tearDown(() async {
    client?.close();
    account?.close();
    await sessions?.close();
    client = null;
    account = null;
    sessions = null;
  });

  Future<QqMusicClient> open({
    bool loggedIn = false,
    QqAuthClient? renewClient,
    Map<String, List<String>> mediaOverrides = const {},
  }) async {
    if (loggedIn) {
      sessions = await signedSession(MemoryQqVault());
      account = QqAccountApi(
        sessions: sessions!,
        transport: signed,
        renewClient: renewClient,
        now: clock.now,
        coordinator: clock.coordinator(),
      );
    }
    return client = QqMusicClient(
      transport: public,
      now: clock.now,
      coordinator: clock.coordinator(),
      accountApi: account,
      mediaOpen: (uri, headers, scope) async {
        expect(uri.host, 'audio.fixture.invalid');
        mediaHeaders.add(headers);
        final response = await media.open(0, null, scope);
        if (mediaOverrides.isEmpty) return response;
        return FixtureRangeResponse(
          status: response.status,
          headers: {...response.headers, ...mediaOverrides},
          body: response.body,
        );
      },
    );
  }

  Future<ControlledOnlineStream> warm(
    QqMusicClient source, {
    PcmCancellation? cancellation,
  }) => source.preload(
    track,
    OnlineQuality.standard,
    cancellation ?? PcmCancellation(),
    budget: LxPreloadBudget(),
  );

  void expectBothChannels() {
    expect(
      signed.requests.map(
        (r) => (r.jsonBody!['req_1'] as Map)['param']['platform'],
      ),
      ['23', '20'],
    );
  }

  Map mediaEvent(
    DiagnosticRecorder recorder, {
    String event = 'qqMediaFailure',
  }) {
    final text = utf8.decode(recorder.export({}).bytes);
    for (final secret in [
      'secret-path',
      'secret-validator',
      'audio.fixture.invalid',
      'fixture-key',
      track.mid,
      track.mediaMid!,
    ]) {
      expect(text, isNot(contains(secret)));
    }
    return (jsonDecode(text)['events'] as List).lastWhere(
      (e) => e['event'] == event,
    ) as Map;
  }

  for (final (step, reason, overrides) in [
    (
      'contentType',
      'format',
      {
        'content-type': ['audio/private-secret-path'],
      },
    ),
    (
      'encoding',
      'format',
      {
        'content-encoding': ['gzip'],
      },
    ),
    (
      'contentLength',
      'range',
      {
        'content-length': ['-1'],
      },
    ),
    (
      'contentRange',
      'range',
      {
        'content-length': ['4'],
        'content-range': ['bytes 0-3/24'],
      },
    ),
  ]) {
    test(
      'signed QQ 206 records $step/$reason without reopening a repeated URL or logging headers',
      () async {
        final recorder = DiagnosticRecorder()..setEnabled(true);
        addTearDown(recorder.dispose);
        final source = await open(loggedIn: true, mediaOverrides: overrides);
        await expectLater(
          source.resolveCancellable(
            track,
            OnlineQuality.standard,
            PcmCancellation(),
            trace: recorder.begin(DiagnosticOperation.playback),
          ),
          throwsA(
            kind(
              reason == 'range'
                  ? OnlineErrorKind.malformedResponse
                  : OnlineErrorKind.unsupportedFormat,
            ),
          ),
        );
        final event = mediaEvent(recorder);
        expect(event['stage'], step);
        expect(event['reason'], reason);
        expect(event['expectedMedium'], 'mp3');
        expect(event['durationMs'], 12000);
        expect(event['signedTicket'], isTrue);
        expect(event['measuredMs'], isNull);
        expect(event['cached'], false);
        if (step == 'contentType') expect(event['contentType'], 'otherAudio');
        if (step == 'contentRange') {
          expect(
            [
              event['rangeStart'],
              event['rangeEnd'],
              event['rangeTotal'],
              event['contentLength'],
            ],
            [0, 3, 24, 4],
          );
        }
        expect(event['probeBytes'], 0);
        expectBothChannels();
        expect(public.requests, isEmpty);
        expect(media.opens, hasLength(1));
      },
    );
  }
  for (final (step, bytes, signature) in [
    ('id3Metadata', Uint8List.fromList([73, 68, 51, 9]), null),
    (
      'signature',
      Uint8List.fromList(ascii.encode('OggSprivate-secret-path')),
      'ogg',
    ),
    ('mp3NextFrame', mp3Fixture(id3: false).sublist(0, 10), 'mpegSync'),
  ]) {
    test(
      'media probe explains $step without exporting a payload or retrying the same source',
      () async {
        final recorder = DiagnosticRecorder()..setEnabled(true);
        addTearDown(recorder.dispose);
        media = EncodedFixtureTransport(bytes);
        final source = await open();
        await expectLater(
          source.resolveCancellable(
            track,
            OnlineQuality.standard,
            PcmCancellation(),
            trace: recorder.begin(DiagnosticOperation.playback),
          ),
          throwsA(kind(OnlineErrorKind.unsupportedFormat)),
        );
        final e = mediaEvent(recorder);
        expect(e['stage'], step);
        expect(e['signature'], signature);
        if (step == 'mp3NextFrame') {
          expect(e['readError'], 'earlyEnd');
          expect(e['probeBytes'], 10);
        }
        expect(media.opens, hasLength(1));
      },
    );
  }
  for (final strong in [true, false]) {
    test(
      'signed MP3 reports accepted timing before handoff (strong ETag=$strong)',
      () async {
        final recorder = DiagnosticRecorder()..setEnabled(true);
        addTearDown(recorder.dispose);
        signed.reply = (req) async =>
            accountModuleResponse(req, ticket('M800'));
        final bytes = mp3Fixture(id3: false, kbps: 320, timing: true);
        ByteData.sublistView(bytes).setUint32(48, bytes.length + 3000);
        media = EncodedFixtureTransport(bytes)
          ..tag = strong ? '"secret-validator"' : null;
        final source = await open(loggedIn: true);
        final stream = await source.resolveCancellable(
          track,
          OnlineQuality.high,
          PcmCancellation(),
          trace: recorder.begin(DiagnosticOperation.playback),
        );
        if (stream is ControlledOnlineStream) addTearDown(stream.input.close);
        expect(stream is ControlledOnlineStream, strong);
        final e = mediaEvent(recorder, event: 'qqMediaChecked');
        expect(e['signedTicket'], isTrue);
        expect(e['timingHeader'], 'info');
        expect(e['timingMethod'], 'header');
        expect(e['timingStep'], 'verify');
        expect(e['timingIssue'], isNull);
        expect(e['reason'], isNull);
        expect(e['declaredBytes'], bytes.length + 3000);
        expect(e['contentLength'], bytes.length);
        expect(e['prefixFrames'], 4);
        expect(e['probeBytes'], 3 * 1044 + 4);
        expect(e['sampleRate'], 44100);
        expect(e['measuredMs'], 12016);
        expect(e['audioBitrate'], 320000);
        expect(e['strongEtag'], strong);
        expect(e['seekable'], strong);
        expect(signed.requests, hasLength(1));
        expect(media.opens, [(0, null)]);
      },
    );
  }
  test(
    'QQ identifies a bad fourth frame even with an oversized Info byte count',
    () async {
      final recorder = DiagnosticRecorder()..setEnabled(true);
      addTearDown(recorder.dispose);
      final bytes = mp3Fixture(id3: false, timing: true)..[3 * 417] = 0;
      ByteData.sublistView(bytes).setUint32(48, bytes.length + 3000);
      media = EncodedFixtureTransport(bytes);
      final source = await open(loggedIn: true);
      await expectLater(
        source.resolveCancellable(
          track,
          OnlineQuality.standard,
          PcmCancellation(),
          trace: recorder.begin(DiagnosticOperation.playback),
        ),
        throwsA(kind(OnlineErrorKind.unsupportedFormat)),
      );
      final e = mediaEvent(recorder);
      expect(e['stage'], 'mp3Timing');
      expect(e['timingStep'], 'prefix');
      expect(e['timingIssue'], 'frameHeader');
      expect(e['prefixFrames'], 3);
      expect(e['measuredMs'], isNull);
      expect(media.opens, [(0, null)]);
    },
  );
  test(
    'a ticket cache hit still measures the actual representation again',
    () async {
      final recorder = DiagnosticRecorder()..setEnabled(true);
      addTearDown(recorder.dispose);
      final source = await open();
      media = EncodedFixtureTransport(
        mp3Fixture(id3: false).sublist(0, 417 * 150),
      );
      for (var attempt = 0; attempt < 2; attempt++) {
        await expectLater(
          source.resolveCancellable(
            track,
            OnlineQuality.standard,
            PcmCancellation(),
            trace: recorder.begin(DiagnosticOperation.playback),
          ),
          throwsA(isA<LxAudioCheckFailure>()),
        );
        final event = mediaEvent(recorder);
        expect(event['cached'], false);
        expect(event['stage'], 'mp3Timing');
        expect(event['timingMethod'], 'countedFrames');
        expect(event['timingStep'], 'verify');
        expect(event['reason'], 'wrongDuration');
        expect(event['signedTicket'], isFalse);
        {
          expect(event['medium'], 'mp3');
          expect(event['measuredMs'], isA<int>());
        }
      }
      expect(media.opens, hasLength(2));
    },
  );
  test(
    'paused export preserves media, lower ticket and backup failures',
    () async {
      final recorder = DiagnosticRecorder()..setEnabled(true);
      addTearDown(recorder.dispose);
      // Valid synthetic MP3 bytes, but the simulated CDN labels them as text.
      final source = await open(
        loggedIn: true,
        mediaOverrides: {
          'content-type': ['text/plain'],
        },
      );
      signed.reply = (r) async => accountModuleResponse(r, {
        'midurlinfo': [
          {
            'result': 0,
            'songmid': track.mid,
            'purl': 'M800${track.mediaMid}.mp3',
          },
        ],
        'sip': ['https://audio.fixture.invalid/'],
      });
      final backup = FakePlaybackSource('backup')
        ..reply = (_, _) async => throw const LxRequestException.certificate(
          LxCertificateHint.untrustedIssuer,
        );
      final registry = MusicSourceRegistry(
        qq: source,
        thirdPartySources: [
          MusicSourceRegistration(name: 'backup', resolver: backup),
        ],
      );
      addTearDown(registry.close);
      final trace = recorder.begin(DiagnosticOperation.playback)!;
      await expectLater(
        registry.resolve(
          track,
          OnlineQuality.high,
          fallbackOrder: ['backup'],
          trace: trace,
        ),
        throwsA(isA<LxRequestException>()),
      );
      recorder.setEnabled(false);
      final events =
          jsonDecode(utf8.decode(recorder.export({}).bytes))['events'] as List;
      expect(events.every((e) => e['operationId'] == trace.id), isTrue);
      expect(
        events.map((e) => e['event']),
        containsAllInOrder([
          'sourceRequest',
          'lxMediaResponse',
          'qqMediaFailure',
          'sourceFailure',
          'sourceFallback',
          'sourceRequest',
          'sourceFailure',
        ]),
      );
      final response = events.firstWhere(
        (e) => e['event'] == 'lxMediaResponse',
      );
      expect(response['status'], 206);
      expect(response['source'], 'qq');
      final qq = mediaEvent(recorder);
      expect(
        [qq['stage'], qq['reason'], qq['signedTicket'], qq['quality']],
        ['contentType', 'format', true, 'high'],
      );
      expect(
        events
            .where((e) => e['event'] == 'sourceFailure')
            .map((e) => e['reason']),
        ['unavailable', 'certificate'],
      );
      expect(
        events
            .where((e) => e['event'] == 'qqTicketFailure')
            .map((e) => [e['quality'], e['ticketChannel'], e['reason']]),
        [
          ['standard', 'app', 'differentFile'],
          ['standard', 'web', 'differentFile'],
        ],
      );
      expect(events.last['certificateHint'], 'untrustedIssuer');
      expect(media.opens, hasLength(1));
      expect(backup.calls, hasLength(1));
    },
  );
  test('pausing then restarting capture never publishes a late QQ media failure from the old trace', () async {
    final recorder = DiagnosticRecorder()..setEnabled(true);
    addTearDown(recorder.dispose);
    final entered = Completer<void>(), release = Completer<void>();
    final source = client = QqMusicClient(
      transport: public,
      coordinator: clock.coordinator(),
      mediaOpen: (uri, headers, cancel) async {
        entered.complete();
        await release.future;
        return EncodedFixtureTransport(Uint8List(4)).open(0, null, cancel);
      },
    );
    final failure = expectLater(
      source.resolveCancellable(
        track,
        OnlineQuality.standard,
        PcmCancellation(),
        trace: recorder.begin(DiagnosticOperation.playback),
      ),
      throwsA(kind(OnlineErrorKind.unsupportedFormat)),
    );
    await entered.future;
    recorder.setEnabled(false);
    recorder.clear();
    recorder.setEnabled(true);
    release.complete();
    await failure;
    expect(
      jsonDecode(utf8.decode(recorder.export({}).bytes))['events'],
      isEmpty,
    );
  });
  test('an anonymous song search does not anonymize the subsequent signed playback ticket', () async {
    final client = await open(loggedIn: true);
    public.reply = (r) async {
      expect(r.jsonBody, contains(qqPublicSearchModule));
      expect((r.jsonBody!['comm'] as Map)['uin'], '0');
      return searchResponse(
        tracks: [
          {
            ...songJson(mid: track.mid),
            'interval': 12,
            'file': {'media_mid': track.mediaMid},
          },
        ],
      );
    };
    final song = (await client.search('public name')).tracks.single;
    expect(signed.requests, isEmpty);
    final audio = await client.resolve(
      song,
      OnlineQuality.standard,
    ) as ControlledOnlineStream;
    try {
      expect(public.requests, hasLength(1));
      expect(signed.requests.single.cookie, contains('musickey=fixture-key'));
      expect(mediaHeaders.single.keys, isNot(contains('cookie')));
    } finally {
      audio.input.close();
    }
  });
  test('QQ is a real checked candidate through the registry, with no cookies on the media request', () async {
    final source = await open();
    final registry = MusicSourceRegistry(qq: source);
    addTearDown(registry.close);
    final result = (await registry.preload(
      track,
      OnlineQuality.standard,
      preferredSourceId: 'qq',
      fallbackOrder: const [],
      scriptOrder: const [],
      cancellation: PcmCancellation(),
      mayUseOnline: () async => true,
    ))!;
    expect(result.uri.scheme, 'motif-controlled');
    expect(result.requireSeekable, isTrue);
    expect(result.input, isA<ControlledEncodedInput>());
    expect(public.requests.single.cancellation, isNotNull);
    final rpc = public.requests.single.jsonBody!['req_1'] as Map;
    expect((rpc['param'] as Map)['uin'], '0');
    expect(mediaHeaders.single.keys, isNot(contains('cookie')));
    expect(mediaHeaders.single.keys, isNot(contains('authorization')));
    final reader = await (result.input as ControlledEncodedInput).openAt(
      0,
      PcmCancellation(),
    );
    expect(
      await reader.read(4096),
      mp3Fixture(id3: false, timing: true).sublist(0, 4096),
    );
    expect(media.opens, hasLength(1));
    reader.close();
    result.input.close();
  });

  test(
    'favorite renewals keep playing audio alive until a new login',
    () async {
      int expiry() =>
          clock.now().add(const Duration(minutes: 6)).millisecondsSinceEpoch ~/
          1000;
      final authHttp = FakeQqAccountTransport();
      authHttp.reply = (r) async => accountModuleResponse(r, {
        'musickey': 'renewed${authHttp.requests.length}',
        'expired_at': expiry(),
      });
      final auth = QqAuthClient(transport: authHttp, now: clock.now);
      addTearDown(auth.close);
      final source = await open(loggedIn: true, renewClient: auth);
      final login = sessions!;
      await login.completeLogin(
        await login.beginLogin(),
        QqCredential.fromLoginData({...loginData(), 'expired_at': expiry()}),
      );
      final stream = await source.resolve(
        track,
        OnlineQuality.standard,
      ) as ControlledOnlineStream;
      addTearDown(stream.input.close);
      final reader = await (stream.input as ControlledEncodedInput).openAt(
        0,
        PcmCancellation(),
      );
      addTearDown(reader.close);
      expect(await reader.read(512), isNotEmpty);

      final likes = account!.likes;
      clock.advance(const Duration(minutes: 2));
      signed.reply = (r) async =>
          accountModuleResponse(r, {'total_song_num': 0});
      await likes.refresh();
      expect(signed.requests.last.cookie, contains('musickey=renewed1'));
      expect(stream.owner.cancelled, isFalse);
      expect(await reader.read(512), isNotEmpty);

      clock.advance(const Duration(minutes: 2));
      signed.reply = (r) async => accountModuleResponse(r, {'retCode': 0});
      await likes.setLiked(track, liked: true, session: login.snapshot);
      expect(signed.requests.last.cookie, contains('musickey=renewed2'));
      expect(likes.isLiked(track), isTrue);
      expect(stream.owner.cancelled, isFalse);
      expect(await reader.read(512), isNotEmpty);

      await login.completeLogin(await login.beginLogin(), testCredential());
      await Future<void>.delayed(Duration.zero);
      expect(stream.owner.cancelled, isTrue);
    },
  );

  test('a signed prefetch does not send credentials to the CDN and revokes on logout', () async {
    final source = await open(loggedIn: true);
    final result = await warm(source);
    expect(signed.requests.single.cookie, contains('musickey='));
    expect(signed.requests.single.cancellation, isNotNull);
    expect(public.requests, isEmpty);
    expect(mediaHeaders.single.keys, isNot(contains('cookie')));
    await sessions!.logout();
    await Future<void>.delayed(Duration.zero);
    expect(result.owner.cancelled, isTrue);
    result.input.close();
  });

  test('a signed challenge is left for foreground verification, never opened by preload', () async {
    final source = await open(loggedIn: true);
    var prompts = 0;
    account!.verify = (_) async {
      prompts++;
      return null;
    };
    signed.reply = (req) async => accountResponse({
      'code': 0,
      'req_1': {
        'code': 20276,
        'data': {},
        'securityURL': 'https://ssl.captcha.qq.com/verify',
      },
    });
    await expectLater(
      warm(source),
      throwsA(kind(OnlineErrorKind.operationRejected)),
    );
    expect(prompts, 0);
    expect(media.opens, isEmpty);
    await expectLater(
      source.resolve(track, OnlineQuality.standard),
      throwsA(kind(OnlineErrorKind.sessionChanged)),
    );
    expect(prompts, 1);
    expect(signed.requests, hasLength(1));
  });

  test('a speculative 401 does not mutate the signed session or fall back anonymously', () async {
    final source = await open(loggedIn: true);
    signed.reply = (_) async => accountResponse({}, status: 401);
    await expectLater(
      warm(source),
      throwsA(kind(OnlineErrorKind.sessionExpired)),
    );
    expect(sessions!.account, isNotNull);
    expect(public.requests, isEmpty);
    expect(media.opens, isEmpty);
  });

  for (final signedIn in [false, true]) {
    test(
      'QQ checked selection rejects a preview cold and warm (signed: $signedIn)',
      () async {
        final source = await open(loggedIn: signedIn);
        final backup = FakePlaybackSource('backup');
        final registry = MusicSourceRegistry(
          qq: source,
          thirdPartySources: [
            MusicSourceRegistration(name: 'Backup', resolver: backup),
          ],
        );
        addTearDown(registry.close);
        media = EncodedFixtureTransport(
          mp3Fixture(id3: false).sublist(0, 417 * 150),
        );
        await expectLater(
          warm(source),
          throwsA(
            isA<LxAudioCheckFailure>()
                .having(
                  (e) => e.issue,
                  'issue',
                  LxAudioCheckIssue.wrongDuration,
                )
                .having((e) => e.expectedMs, 'original', 12000)
                .having((e) => e.measuredMs?.round(), 'preview', 3918),
          ),
        );
        final result = await registry.resolve(
          track,
          OnlineQuality.standard,
          fallbackOrder: ['backup'],
        );
        expect(result.sourceId, 'backup');
        expect(backup.calls, hasLength(1));
        expect(
          media.opens,
          hasLength(2),
          reason:
              'foreground revalidates instead of inheriting an idle rejection',
        );
        expect(media.readers.every((r) => r.closed), isTrue);
      },
    );
  }
  test(
    'a malformed QQ media range leaves the selected backup eligible',
    () async {
      final source = await open(
        loggedIn: true,
        mediaOverrides: {
          'content-range': ['bytes 0-3/24'],
        },
      );
      final backup = FakePlaybackSource('backup');
      final registry = MusicSourceRegistry(
        qq: source,
        thirdPartySources: [
          MusicSourceRegistration(name: 'Backup', resolver: backup),
        ],
      );
      addTearDown(registry.close);
      final result = await registry.resolve(
        track,
        OnlineQuality.standard,
        fallbackOrder: ['backup'],
      );
      expect(result.sourceId, 'backup');
      expect(backup.calls, hasLength(1));
      expectBothChannels();
      expect(media.readers.single.closed, isTrue);
    },
  );
  test(
    'a QQ MIME alias cannot admit an error page or a protected MP4 track',
    () async {
      final source = await open(
        loggedIn: true,
        mediaOverrides: {
          'content-type': ['application/mp4'],
        },
      );
      final protected = m4aFixture();
      final entry = latin1.decode(protected).indexOf('mp4a');
      expect(entry, greaterThan(0));
      protected.setAll(entry, 'enca'.codeUnits);
      for (final bytes in [utf8.encode('<html>error</html>'), protected]) {
        media = EncodedFixtureTransport(bytes);
        await expectLater(
          source.resolve(track, OnlineQuality.standard),
          throwsA(kind(OnlineErrorKind.unsupportedFormat)),
        );
        expect(media.readers.single.closed, isTrue);
      }
      expectBothChannels();
    },
  );
  test(
    'signed standard playback uses the measured M4A on the original ticket',
    () async {
      media = EncodedFixtureTransport(m4aFixture(sampleSize: 280));
      final source = await open(loggedIn: true);
      final stream = await warm(source);
      addTearDown(stream.input.close);
      expect(stream.effectiveQuality, OnlineQuality.standard);
      expect(
        (stream.input as ControlledEncodedInput).format,
        ControlledAudioFormat.m4a,
      );
      expect(media.opens, [(0, null)]);
      expect(signed.requests, hasLength(1));
      expect(public.requests, isEmpty);
    },
  );
  test(
    'a sequential M4A stays controlled and multiple audio tracks fail closed',
    () async {
      media = EncodedFixtureTransport(m4aFixture(sampleSize: 280))
        ..ranges = false
        ..tag = null;
      final source = await open(loggedIn: true);
      final stream = await source.resolve(
        track,
        OnlineQuality.standard,
      ) as ControlledOnlineStream;
      expect((stream.input as ControlledEncodedInput).seekable, isFalse);
      stream.input.close();
      expect(media.readers.single.closed, isTrue);
      media = EncodedFixtureTransport(m4aFixture(secondAudio: true));
      await expectLater(
        source.resolve(track, OnlineQuality.standard),
        throwsA(kind(OnlineErrorKind.unsupportedFormat)),
      );
      expect(media.readers.single.closed, isTrue);
      expectBothChannels();
    },
  );
  test(
    'signed high playback keeps counted ADTS on the checked input',
    () async {
      signed.reply = (req) async => accountModuleResponse(req, ticket('M800'));
      media = EncodedFixtureTransport(aacFixture(payloadBytes: 550))
        ..ranges = false
        ..tag = null;
      final source = await open(loggedIn: true);
      final stream = await source.resolve(
        track,
        OnlineQuality.high,
      ) as ControlledOnlineStream;
      addTearDown(stream.input.close);
      final input = stream.input as ControlledEncodedInput;
      expect(input.format, ControlledAudioFormat.aac);
      expect(input.seekable, isTrue);
      expect(stream.effectiveQuality, OnlineQuality.high);
      expect(VerifiedAudioDuration.of(input)?.inSeconds, 12);
      final read = await input.openAt(0, PcmCancellation());
      expect(await read.read(7), media.bytes.sublist(0, 7));
      read.close();
      final seek = await input.openAt(1234, PcmCancellation());
      expect(await seek.read(32), media.bytes.sublist(1234, 1266));
      seek.close();
      expect(media.opens, [(0, null)]);
      expect(signed.requests, hasLength(1));
    },
  );
  for (final (prefix, ext, quality, bytes, issue) in [
    (
      'M500',
      'mp3',
      OnlineQuality.standard,
      m4aFixture(frames: 100, sampleSize: 280),
      LxAudioCheckIssue.wrongDuration,
    ),
    (
      'M800',
      'mp3',
      OnlineQuality.high,
      m4aFixture(sampleSize: 280),
      LxAudioCheckIssue.wrongQuality,
    ),
    (
      'F000',
      'flac',
      OnlineQuality.lossless,
      aacFixture(),
      LxAudioCheckIssue.wrongCodec,
    ),
  ]) {
    test('signed $prefix still rejects AAC for $issue', () async {
      signed.reply = (req) async =>
          accountModuleResponse(req, ticket(prefix, ext));
      media = EncodedFixtureTransport(bytes);
      final source = await open(loggedIn: true);
      await expectLater(
        source.resolve(track, quality),
        throwsA(
          quality == OnlineQuality.standard
              ? isA<LxAudioCheckFailure>().having(
                  (e) => e.issue,
                  'issue',
                  issue,
                )
              : isA<LxPlaybackSelectionFailure>().having(
                  (e) => e.audio?.issue,
                  'rejected audio',
                  issue,
                ),
        ),
      );
      expect(media.readers.single.closed, isTrue);
    });
  }
  test(
    'AAC cannot replace an anonymous MP3 or an explicit download codec',
    () async {
      media = EncodedFixtureTransport(m4aFixture(sampleSize: 280));
      final source = await open();
      await expectLater(
        source.resolve(track, OnlineQuality.standard),
        throwsA(kind(OnlineErrorKind.unsupportedFormat)),
      );
      const check = LxAudioCheck(
        12000,
        expectedCodec: 'mp3',
        allowAacPlayback: true,
        downloadQuality: OnlineQuality.standard,
      );
      expect(
        () => check.verify('aac', 12000, bitRate: 96000),
        throwsA(kind(OnlineErrorKind.unsupportedFormat)),
      );
    },
  );
  test(
    'QQ checked selection never delivers MP3 under a lossless ticket',
    () async {
      public.reply = (_) async => moduleResponse({
        'midurlinfo': [
          {
            'result': 0,
            'songmid': track.mid,
            'purl': 'F000${track.mediaMid}.flac',
          },
        ],
        'sip': ['https://audio.fixture.invalid/'],
      });
      final source = await open();
      final rejected = throwsA(
        isA<LxPlaybackSelectionFailure>()
            .having(
              (e) => e.audio?.issue,
              'codec',
              LxAudioCheckIssue.wrongCodec,
            )
            .having((e) => e.candidates, 'media and two mismatched tickets', 3),
      );
      await expectLater(
        source.resolve(track, OnlineQuality.lossless),
        rejected,
      );
      await expectLater(
        source.preload(
          track,
          OnlineQuality.lossless,
          PcmCancellation(),
          budget: LxPreloadBudget(),
        ),
        rejected,
      );
      expect(media.readers, hasLength(2));
      expect(media.readers.every((r) => r.closed), isTrue);
    },
  );
  test(
    'inconclusive QQ preload does not poison a fresh foreground media check',
    () async {
      media.fault = '500';
      final source = await open();
      await expectLater(
        warm(source),
        throwsA(kind(OnlineErrorKind.operationRejected)),
      );
      media.fault = null;
      final result = await source.resolve(
        track,
        OnlineQuality.standard,
      ) as ControlledOnlineStream;
      expect(result.input, isA<ControlledEncodedInput>());
      result.input.close();
      expect(public.requests, hasLength(1));
      expect(media.opens, hasLength(2));
    },
  );

  test('a definitive media failure expires without poisoning other sessions or tickets', () async {
    final source = await open();
    media = EncodedFixtureTransport(
      mp3Fixture(id3: false).sublist(0, 417 * 150),
    );
    await expectLater(
      source.resolve(track, OnlineQuality.standard),
      throwsA(isA<LxAudioCheckFailure>()),
    );
    media = EncodedFixtureTransport(mp3Fixture(timing: true));
    clock.advance(const Duration(seconds: 31));
    final result = await source.resolve(
      track,
      OnlineQuality.standard,
    ) as ControlledOnlineStream;
    expect(
      public.requests.where(
        (r) => (r.jsonBody!['req_1'] as Map)['method'] == 'UrlGetVkey',
      ),
      hasLength(2),
    );
    expect(media.opens, hasLength(1));
    result.input.close();
  });
  test('QQ handoff does not downgrade foreground seeking when it lacks a strong validator', () async {
    final source = await open();
    media.tag = null;
    media.ranges = false;
    final slot = NextTrackPreloader(
      prepare: (_, _, work, _) => warm(source, cancellation: work),
    );
    const prefs = OnlinePlaybackPreferences();
    slot.onEligibleProgress(track, prefs);
    expect(await slot.take(track, prefs, PcmCancellation()), isNull);
    expect(media.readers.single.closed, isTrue);
    final oldPath = await source.resolve(track, OnlineQuality.standard);
    expect(oldPath, isNot(isA<ControlledOnlineStream>()));
    expect(public.requests, hasLength(1));
    slot.reset();
  });

  test(
    'advertised ranges without a 206 do not qualify for a seekable QQ handoff',
    () async {
      media.ranges = false;
      final source = client = QqMusicClient(
        transport: public,
        coordinator: clock.coordinator(),
        mediaOpen: (uri, headers, scope) async {
          final response = await media.open(0, null, scope);
          return FixtureRangeResponse(
            status: 200,
            headers: {
              ...response.headers,
              'accept-ranges': ['bytes'],
            },
            body: response.body,
          );
        },
      );
      final slot = NextTrackPreloader(
        prepare: (_, _, work, _) => warm(source, cancellation: work),
      );
      const prefs = OnlinePlaybackPreferences();
      slot.onEligibleProgress(track, prefs);
      try {
        final hit = await slot.take(track, prefs, PcmCancellation());
        hit?.input.close();
        expect(hit, isNull);
        expect(media.readers.single.closed, isTrue);
        final normal = await source.resolve(track, OnlineQuality.standard);
        expect(normal.uri.host, 'audio.fixture.invalid');
        expect(media.opens, hasLength(2));
      } finally {
        slot.reset();
      }
    },
  );
  test('foreground QQ preempts an in-flight speculative ticket with the real cancellation scope', () async {
    final source = await open();
    final entered = Completer<void>();
    final delayed = Completer<QqHttpResponse>();
    public.reply = (req) {
      if (req.cancellation != null) {
        entered.complete();
        return delayed.future;
      }
      return Future.value(moduleResponse(ticket()));
    };
    final pending = expectLater(warm(source), throwsA(isA<PcmCancelled>()));
    await entered.future;
    final normal = await source.resolve(track, OnlineQuality.standard);
    expect(normal, isA<ControlledOnlineStream>());
    (normal as ControlledOnlineStream).input.close();
    expect(public.requests, hasLength(2));
    expect(public.requests.first.cancellation!.cancelled, isTrue);
    delayed.complete(moduleResponse(ticket()));
    await pending;
    expect(media.opens, hasLength(1));
  });
}
