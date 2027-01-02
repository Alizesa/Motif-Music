import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/audio_engine.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/library/domain/local_playback_matcher.dart';
import 'package:motif/online/application/online_playback_controller.dart';
import 'package:motif/online/application/track_playback_resolver.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/lx_network.dart';
import 'package:motif/online/lx/lx_download.dart';
import 'package:motif/online/lx/lx_request_error.dart';
import 'package:motif/online/lx/lx_audio_media.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_source_manager.dart';
import 'package:motif/online/lx/lx_source_store.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/settings/online_playback_preferences.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';

import '../support/library_fixtures.dart';
import '../support/lx_encoded_fixture.dart';
import 'playback_fakes.dart';

const _api = 'api.example.test';
const _media = 'audio.example.test';
const _script = '/*!\n * @name Test source\n * @version 1.0\n */\n';
const _capabilities = {
  'capabilities': {
    'sources': {
      'tx': {
        'type': 'music',
        'actions': ['musicUrl'],
        'qualitys': ['128k', '320k'],
      },
    },
  },
};

void main() {
  late Directory root;
  late LxSourceStore store;
  late MusicSourceRegistry registry;
  late LxSourceManager manager;
  late _QqSource qq;
  late List<Uri> fetched;
  late List<Uri> opened;
  late int initialized;
  late int handled;
  late bool blocked;
  late Completer<void>? paused;
  late Completer<void> started;
  late QqTrack track;
  late String mediaUrl;
  late int requestAttempts;
  var unsupportedFirst = false;
  LxRequestFailure? transportFailure;
  LxCertificateHint? certificateHint;
  var useLastCandidate = false;
  var transientFailures = 0;
  var noResult = false;
  var scriptError = false;
  var requireDownloadMetadata = false;
  late List<(String, int)> catalogRequests;
  late List<Map> eventTracks;
  late Future<QqTrack> Function() catalogReply;
  ControlledAudioInput? mediaInput;
  late List<Uri> downloaded;
  Completer<void>? downloadGate;
  late Completer<void> downloadStarted;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('motif-lx-managed-');
    store = LxSourceStore(() async => root);
    qq = _QqSource();
    registry = MusicSourceRegistry(qq: qq);
    fetched = [];
    opened = [];
    downloaded = [];
    downloadGate = null;
    downloadStarted = Completer<void>();
    initialized = 0;
    handled = 0;
    blocked = false;
    unsupportedFirst = false;
    transportFailure = null;
    certificateHint = null;
    useLastCandidate = false;
    transientFailures = 0;
    noResult = false;
    scriptError = false;
    requireDownloadMetadata = false;
    catalogRequests = [];
    eventTracks = [];
    catalogReply = () async => track;
    mediaInput = null;
    mediaUrl = 'https://$_media/track.wav';
    requestAttempts = 1;
    paused = null;
    started = Completer<void>();
    track = QqTrack(
      mid: 'song',
      title: 'Song',
      artists: ['Artist'],
      album: 'Album',
    );
    manager = LxSourceManager(
      store: store,
      registry: registry,
      publicDetail: (mid, {required songType}) {
        catalogRequests.add((mid, songType));
        return catalogReply();
      },
      run:
          (
            bytes, {
            required info,
            event,
            required onRequest,
            required cancellation,
          }) async {
            if (event == null) {
              initialized++;
              expect(
                await onRequest({
                  'url': 'https://$_api/update',
                  'options': <String, Object?>{},
                }, cancellation),
                {'error': 'denied'},
              );
              return utf8.decode(bytes).contains('invalid')
                  ? {'error': 'init'}
                  : _capabilities;
            }
            handled++;
            expect(event['source'], 'tx');
            expect(event['action'], 'musicUrl');
            final info = event['info']! as Map<String, Object?>;
            expect(info['type'], '128k');
            final music = info['musicInfo']! as Map;
            expect(music['songmid'], 'song');
            eventTracks.add(music);
            if (scriptError ||
                (requireDownloadMetadata &&
                    (music['strMediaMid'] != 'media' ||
                        music['interval'] != '03:00' ||
                        !(music['_types'] as Map).containsKey('128k')))) {
              return {'error': 'script'};
            }
            if (paused case final gate?) {
              started.complete();
              await cancellation.until(gate.future);
            }
            expect(
              await onRequest({
                'url': 'http://127.0.0.1',
                'options': <String, Object?>{},
              }, cancellation),
              {'error': 'denied'},
            );
            if (unsupportedFirst) {
              expect(
                await onRequest({
                  'url': 'https://$_api/first',
                  'options': {
                    'headers': {'Host': 'other.example.test'},
                  },
                }, cancellation),
                {'error': 'denied'},
              );
            }
            var response = await onRequest({
              'url': 'https://$_api/track',
              'options': <String, Object?>{},
            }, cancellation);
            for (var i = 1; i < requestAttempts; i++) {
              final next = await onRequest({
                'url': 'https://candidate$i.example.test/track',
                'options': <String, Object?>{},
              }, cancellation);
              expect(
                next.containsKey('response'),
                !blocked && transportFailure == null,
              );
              if (useLastCandidate) response = next;
            }
            return response.containsKey('response') && !noResult
                ? {'url': mediaUrl}
                : {'error': 'unavailable'};
          },
      fetch: (request, _) async {
        fetched.add(request.uri);
        if (blocked) throw const OnlineException(OnlineErrorKind.rateLimited);
        if (certificateHint case final hint?) {
          throw LxRequestException.certificate(hint);
        }
        if (transportFailure case final reason?) {
          throw LxRequestException(reason);
        }
        if (transientFailures > 0) {
          transientFailures--;
          throw const LxRequestException(LxRequestFailure.timeout);
        }
        return {
          'statusCode': 200,
          'body': {'ok': true},
        };
      },
      open: (uri, owner, _) async {
        expect(owner.cancelled, isFalse);
        opened.add(uri);
        return mediaInput ?? _Input();
      },
      download: (uri, work, write, onTotal) async {
        downloaded.add(uri);
        downloadStarted.complete();
        if (downloadGate != null) await work.until(downloadGate!.future);
        work.check();
        onTotal(4);
        await write(Uint8List.fromList([1, 2, 3, 4]));
        return 'mp3';
      },
    );
  });

  tearDown(() async {
    manager.dispose();
    registry.close();
    await store.urls.flush();
    await root.delete(recursive: true);
  });

  Future<String> enable() async {
    expect(await manager.import(utf8.encode(_script)), isTrue);
    final saved = manager.sources.single;
    expect(saved.enabled, isTrue);
    expect(registry.contains(saved.id), isTrue);
    expect(initialized, 1);
    expect(fetched, isEmpty);
    return saved.id;
  }

  test('managed download uses the same bounded QQ script resolution without opening playback', () async {
    final id = await enable();
    final bytes = BytesBuilder();
    expect(
      await registry.download(
        id,
        track,
        OnlineQuality.standard,
        cancellation: PcmCancellation(),
        write: (chunk) async => bytes.add(chunk),
        onTotal: (_) {},
      ),
      'mp3',
    );
    expect(bytes.takeBytes(), [1, 2, 3, 4]);
    expect(downloaded, [Uri.parse(mediaUrl)]);
    expect(catalogRequests, [('song', 0)]);
    expect(fetched.length, 1);
    expect(opened, isEmpty);
    expect(qq.calls, 0);
  });

  Future<String> transfer(
    String id, {
    QqTrack? selected,
    OnlineQuality quality = OnlineQuality.standard,
  }) => registry.download(
    id,
    selected ?? track,
    quality,
    cancellation: PcmCancellation(),
    write: (_) async {},
    onTotal: (_) {},
  );

  test(
    'download supplies missing public metadata without mutating the song',
    () async {
      final id = await enable();
      requireDownloadMetadata = true;
      final sparse = QqTrack(
        mid: track.mid,
        title: 'List title',
        artists: track.artists,
        album: track.album,
        songId: 42,
        songType: 7,
        qualitySizes: {OnlineQuality.high: 123},
      );
      catalogReply = () async => QqTrack(
        mid: track.mid,
        title: 'Canonical title',
        artists: ['Canonical artist'],
        album: 'Canonical album',
        songId: 42,
        mediaMid: 'media',
        durationMs: 180000,
        qualitySizes: {OnlineQuality.standard: 1024, OnlineQuality.high: 98765},
      );
      expect(await transfer(id, selected: sparse), 'mp3');
      expect(catalogRequests, [('song', 7)]);
      expect(eventTracks.single, containsPair('name', 'List title'));
      expect(eventTracks.single['_types'], {
        '128k': {'size': '1.00K'},
        '320k': {'size': '0.12K'},
      });
      expect(sparse.mediaMid, isNull);
      expect(sparse.qualitySizes, {OnlineQuality.high: 123});
      expect(handled, 1);
      expect(fetched, hasLength(1));
      expect(downloaded, hasLength(1));
      expect(opened, isEmpty);
      expect(qq.calls, 0);
    },
  );

  test('a complete download row needs no catalog lookup', () async {
    final id = await enable();
    requireDownloadMetadata = true;
    final complete = QqTrack(
      mid: track.mid,
      title: track.title,
      artists: track.artists,
      album: track.album,
      mediaMid: 'media',
      durationMs: 180000,
      qualitySizes: {OnlineQuality.standard: 1024},
    );
    await expectLater(
      transfer(id, selected: complete, quality: OnlineQuality.lossless),
      throwsA(
        isA<OnlineException>().having(
          (error) => error.kind,
          'kind',
          OnlineErrorKind.unsupportedQuality,
        ),
      ),
    );
    expect(await transfer(id, selected: complete), 'mp3');
    expect(catalogRequests, isEmpty);
    expect(handled, 1);
  });

  for (final mismatched in [false, true]) {
    test(
      'download keeps the sparse row when the catalog ${mismatched ? 'returns a different song' : 'fails'}',
      () async {
        final id = await enable();
        catalogReply = mismatched
            ? () async => QqTrack(
                mid: track.mid,
                title: 'Wrong song',
                artists: [],
                album: '',
                songId: 99,
                mediaMid: 'wrong',
              )
            : () async =>
                  throw const OnlineException(OnlineErrorKind.transport);
        final sparse = QqTrack(
          mid: track.mid,
          title: track.title,
          artists: track.artists,
          album: track.album,
          songId: 42,
        );
        expect(await transfer(id, selected: sparse), 'mp3');
        expect(catalogRequests, [('song', 0)]);
        expect(eventTracks.single['strMediaMid'], isNull);
        expect(eventTracks.single['songId'], 42);
        expect(handled, 1);
      },
    );
  }

  test(
    'a revoked download cannot start the script after a late catalog reply',
    () async {
      final id = await enable();
      final started = Completer<void>();
      final pending = Completer<QqTrack>();
      catalogReply = () {
        started.complete();
        return pending.future;
      };
      final result = expectLater(
        transfer(id),
        throwsA(
          isA<OnlineException>().having(
            (error) => error.kind,
            'kind',
            OnlineErrorKind.closed,
          ),
        ),
      );
      await started.future;
      expect(await manager.configure(id, enable: false), isTrue);
      await result;
      pending.complete(track);
      await Future<void>.delayed(Duration.zero);
      expect(handled, 0);
      expect(downloaded, isEmpty);
    },
  );

  test(
    'script failure identifies address resolution, not an HTTP or disk failure',
    () async {
      final id = await enable();
      scriptError = true;
      await expectLater(
        transfer(id),
        throwsA(
          isA<OnlineException>()
              .having(
                (error) => error.kind,
                'kind',
                OnlineErrorKind.scriptFailed,
              )
              .having(
                (error) => error.toString(),
                'stage',
                contains('获取下载地址失败'),
              ),
        ),
      );
      expect(handled, 1);
      expect(downloaded, isEmpty);
      expect(opened, isEmpty);
      expect(qq.calls, 0);
    },
  );

  test('disabling a source cancels an active download lease', () async {
    final id = await enable();
    downloadGate = Completer<void>();
    final pending = registry.download(
      id,
      track,
      OnlineQuality.standard,
      cancellation: PcmCancellation(),
      write: (_) async {},
      onTotal: (_) {},
    );
    final result = expectLater(
      pending,
      throwsA(
        isA<OnlineException>().having(
          (error) => error.kind,
          'kind',
          OnlineErrorKind.closed,
        ),
      ),
    );
    await downloadStarted.future;
    expect(await manager.configure(id, enable: false), isTrue);
    await result;
    expect(opened, isEmpty);
  });

  test(
    'QQ success leaves the backup idle and a recoverable miss opens only PCM',
    () async {
      final id = await enable();
      final first = await registry.resolve(
        track,
        OnlineQuality.standard,
        fallbackSourceId: id,
      );
      expect(first.sourceId, 'qq');
      expect(handled, 0);

      qq.fail = true;
      final stream = await registry.resolve(
        track,
        OnlineQuality.standard,
        fallbackSourceId: id,
      ) as ControlledOnlineStream;
      expect(handled, 1);
      expect(fetched, [Uri.parse('https://$_api/track')]);
      expect(opened, [Uri.parse('https://$_media/track.wav')]);
      expect(stream.uri.scheme, 'motif-controlled');
      expect(stream.uri.host, isEmpty);
      expect(stream.owner.cancelled, isFalse);

      expect(await manager.configure(id, enable: false), isTrue);
      expect(stream.owner.cancelled, isTrue);
      stream.input.close();
      expect((await store.load()).single.enabled, isFalse);
      qq.fail = false;
      expect(
        (await registry.resolve(
          track,
          OnlineQuality.standard,
          preferredSourceId: id,
        )).sourceId,
        'qq',
      );
    },
  );

  test(
    'an unsafe media URL never opens or enrolls an unselected source',
    () async {
      final id = await enable();
      mediaUrl = 'https://127.0.0.1/track.wav';
      Future<OnlineStream> resolve({String? backup}) => registry.resolve(
        track,
        OnlineQuality.standard,
        preferredSourceId: id,
        fallbackSourceId: backup,
      );
      await expectLater(
        resolve(),
        throwsA(
          isA<OnlineException>().having(
            (error) => error.kind,
            'kind',
            OnlineErrorKind.rejected,
          ),
        ),
      );
      expect(opened, isEmpty);
      expect(qq.calls, 0);
      expect((await resolve(backup: 'qq')).sourceId, 'qq');
      expect(qq.calls, 1);
      expect(fetched, hasLength(1));
      expect(opened, isEmpty);
    },
  );

  test('script API limits stop even with an explicit QQ backup', () async {
    final id = await enable();
    blocked = true;
    await expectLater(
      registry.resolve(
        track,
        OnlineQuality.standard,
        preferredSourceId: id,
        fallbackSourceId: 'qq',
      ),
      throwsA(
        isA<OnlineException>().having(
          (error) => error.kind,
          'kind',
          OnlineErrorKind.rateLimited,
        ),
      ),
    );
    expect(fetched, hasLength(1));
    expect(opened, isEmpty);
    expect(qq.calls, 0);
  });

  test('a failed replacement keeps playback and a valid replacement is ready immediately', () async {
    final id = await enable();
    final stream = await registry.resolve(
      track,
      OnlineQuality.standard,
      preferredSourceId: id,
    ) as ControlledOnlineStream;
    final original = manager.sources.single;
    expect(
      await manager.import(utf8.encode('$_script invalid;'), replaceId: id),
      isFalse,
    );
    expect(registry.contains(id), isTrue);
    expect(stream.owner.cancelled, isFalse);
    expect(
      await manager.import(utf8.encode('$_script // new'), replaceId: id),
      isTrue,
    );
    expect(registry.contains(id), isTrue);
    expect(stream.owner.cancelled, isTrue);
    stream.input.close();
    final saved = (await store.load()).single;
    expect(saved.id, id);
    expect(saved.digest, isNot(original.digest));
    expect(saved.qualities, isNotEmpty);
    expect(saved.enabled, isTrue);
    expect(await manager.remove(id), isTrue);
    expect(await store.load(), isEmpty);
    expect(
      await root.list().where((file) => file.path.endsWith('.js')).isEmpty,
      isTrue,
    );
  });

  test(
    'superseded playback and disabling a source release in-flight requests',
    () async {
      final id = await enable();
      final cancel = PcmCancellation();
      paused = Completer<void>();
      final resolving = registry.resolve(
        track,
        OnlineQuality.standard,
        preferredSourceId: id,
        cancellation: cancel,
      );
      final assertion = expectLater(resolving, throwsA(isA<PcmCancelled>()));
      await started.future;
      cancel.cancel();
      await assertion;
      paused!.complete();
      started = Completer<void>();
      paused = Completer<void>();
      final previousGrant = registry.resolve(
        track,
        OnlineQuality.standard,
        preferredSourceId: id,
      );
      final revoked = expectLater(
        previousGrant,
        throwsA(
          isA<OnlineException>().having(
            (error) => error.kind,
            'kind',
            OnlineErrorKind.closed,
          ),
        ),
      );
      await started.future;
      expect(await manager.configure(id, enable: false), isTrue);
      await revoked;
      paused!.complete();
      expect(initialized, 1);
      expect(fetched, isEmpty);
    },
  );

  for (final format in [null, ...ControlledAudioFormat.values]) {
    test(
      'catalog playback prefers local files then uses the controlled ${format?.name ?? 'PCM'} entry',
      () async {
        if (format != null) {
          mediaInput = await openLxAudio(
            EncodedFixtureTransport(switch (format) {
              ControlledAudioFormat.mp3 => mp3Fixture(),
              ControlledAudioFormat.flac => flacFixture(),
              ControlledAudioFormat.m4a => m4aFixture(),
              ControlledAudioFormat.aac => aacFixture(),
            }),
            PcmCancellation(),
          );
        }
        final id = await enable();
        final settings = OnlinePlaybackSettingsController(
          MemoryPlaybackPreferencesStore(),
        );
        await settings.initialize();
        await settings.save(OnlinePlaybackPreferences(preferredSourceId: id));
        final engine = _ControlledPlayer();
        final local = playbackFile(1);
        var matched = true;
        final controller = OnlinePlaybackController(
          engine: engine,
          settings: settings,
          resolver: TrackPlaybackResolver(
            sources: registry,
            matchLocal: (_, _) async => matched
                ? LocalPlaybackResolution(
                    status: LocalPlaybackStatus.selected,
                    reason: LocalPlaybackReason.uniqueVersion,
                    candidates: [local],
                    selected: local,
                  )
                : LocalPlaybackResolution(
                    status: LocalPlaybackStatus.noMatch,
                    reason: LocalPlaybackReason.noCandidates,
                    candidates: [],
                  ),
            prepareLocal: (file) async => file,
          ),
          confirmLocal: (_, _) async => null,
        );
        addTearDown(() async {
          controller.dispose();
          settings.dispose();
          await engine.dispose();
        });
        expect(await controller.playQueue([track]), isTrue);
        expect(engine.opened.single.uri, local.location.locator);
        expect(fetched, isEmpty);

        matched = false;
        expect(await controller.playQueue([track]), isTrue);
        expect(engine.bound, isNotNull);
        expect(engine.opened.single.uri, startsWith('motif-controlled:'));
        expect(qq.calls, 0);
        expect(controller.currentTrack?.identity, track.identity);

        expect(await manager.remove(id), isTrue);
        expect(engine.revoked, isTrue);
        expect(await controller.playQueue([track]), isTrue);
        expect(
          engine.opened.single.uri,
          startsWith('https://qq.example.test/'),
        );
        expect(fetched, hasLength(1));
      },
    );
  }

  test(
    'sparse QQ playback falls back to standard but downloads stay exact',
    () async {
      final id = await enable();
      await expectLater(
        transfer(id, quality: OnlineQuality.lossless),
        throwsA(
          isA<OnlineException>().having(
            (error) => error.kind,
            'kind',
            OnlineErrorKind.unsupportedQuality,
          ),
        ),
      );
      expect(fetched, isEmpty);
      expect(opened, isEmpty);
      expect(handled, 0);
      final stream = await registry.resolve(
        track,
        OnlineQuality.lossless,
        preferredSourceId: id,
      ) as ControlledOnlineStream;
      expect(stream.requestedQuality, OnlineQuality.lossless);
      expect(stream.effectiveQuality, OnlineQuality.standard);
      expect(handled, 1);
      stream.input.close();
      stream.owner.cancel();
    },
  );

  test('unsafe URLs and routing headers are still rejected', () {
    expect(
      checkedLxUrl('https://$_api:444/t'),
      Uri.parse('https://$_api:444/t'),
    );
    for (final raw in [
      'https://user@$_api/t',
      'http://$_api:0/t',
      'https://$_api:65536/t',
      'https://127.0.0.1/t',
      'https://$_api/t#secret',
      'https://$_api\\other/t',
    ]) {
      expect(checkedLxUrl(raw), isNull);
    }
    for (final address in [
      '127.0.0.1',
      '172.16.0.1',
      '::ffff:8.8.8.8',
      'fc00::1',
      '192.0.2.1',
    ]) {
      expect(isPublicLxAddress(InternetAddress(address)), isFalse);
    }
    expect(
      () => LxApiRequest.parse({
        'url': 'https://$_api/t',
        'options': {
          'headers': {'Host': 'other.example.test'},
        },
      }),
      throwsA(isA<OnlineException>()),
    );
    final form = LxApiRequest.parse({
      'url': 'https://$_api/t',
      'options': {
        'method': 'post',
        'form': {'title': 'a+b', 'empty': ''},
      },
    });
    expect(utf8.decode(form.body!), 'title=a%2Bb&empty=');
  });

  test('the sixth candidate works without a saved domain list or a four-request cutoff', () async {
    final id = await enable();
    requestAttempts = 6;
    useLastCandidate = true;
    mediaUrl = 'https://new-cdn.example.test/song.wav';
    final stream = await registry.resolve(
      track,
      OnlineQuality.standard,
      preferredSourceId: id,
    ) as ControlledOnlineStream;
    expect(fetched.map((uri) => uri.host), [
      _api,
      'candidate1.example.test',
      'candidate2.example.test',
      'candidate3.example.test',
      'candidate4.example.test',
      'candidate5.example.test',
    ]);
    expect(opened.single.host, 'new-cdn.example.test');
    expect(catalogRequests, [
      ('song', 0),
    ], reason: 'sparse playback uses public detail once');
    stream.input.close();
  });

  test('a callback for an unsupported first candidate does not block a compatible next request', () async {
    final id = await enable();
    unsupportedFirst = true;
    final stream = await registry.resolve(
      track,
      OnlineQuality.standard,
      preferredSourceId: id,
    ) as ControlledOnlineStream;
    expect(fetched, [Uri.parse('https://$_api/track')]);
    expect(opened, hasLength(1));
    stream.input.close();
  });

  // Independent script outcomes must not reuse a previous URL or cooldown.
  QqTrack distinctSong(int id) => QqTrack(
    mid: track.mid,
    songId: id,
    title: track.title,
    artists: track.artists,
    album: track.album,
  );

  test('an early failed candidate does not turn a later server reply into a network failure', () async {
    final id = await enable();
    // A later response can either resolve playback or be rejected by the
    // script. Neither outcome should inherit the first candidate's timeout.
    requestAttempts = 2;
    useLastCandidate = true;
    transientFailures = 1;
    final stream = await registry.resolve(
      track,
      OnlineQuality.standard,
      preferredSourceId: id,
    ) as ControlledOnlineStream;
    expect(fetched, hasLength(2));
    stream.input.close();
    transientFailures = 1;
    noResult = true;
    await expectLater(
      registry.resolve(
        distinctSong(2),
        OnlineQuality.standard,
        preferredSourceId: id,
      ),
      throwsA(
        isA<OnlineException>().having(
          (error) => error.kind,
          'kind',
          OnlineErrorKind.unavailable,
        ),
      ),
    );
  });

  test('each explicit HTTPS candidate is independently verified', () async {
    final id = await enable();
    final recorder = DiagnosticRecorder()..setEnabled(true);
    addTearDown(recorder.dispose);
    transportFailure = LxRequestFailure.certificate;
    certificateHint = LxCertificateHint.expired;
    requestAttempts = 3;
    await expectLater(
      registry.resolve(
        track,
        OnlineQuality.standard,
        preferredSourceId: id,
        trace: recorder.begin(DiagnosticOperation.playback),
      ),
      throwsA(
        isA<LxRequestException>().having(
          (e) => e.reason,
          'reason',
          LxRequestFailure.certificate,
        ),
      ),
    );
    expect(fetched, hasLength(3));
    final events =
        jsonDecode(utf8.decode(recorder.export({}).bytes))['events'] as List;
    expect(events.where((e) => e['event'] == 'lxApiStart'), hasLength(3));
    final failures = events
        .where(
          (e) => e['event'] == 'lxApiFailure' && e['reason'] == 'certificate',
        )
        .toList();
    expect(failures, hasLength(3));
    expect(failures.map((e) => e['state']), [null, null, null]);
    expect(
      failures.every(
        (e) =>
            e['certificateHint'] == 'expired' && e['reason'] == 'certificate',
      ),
      isTrue,
    );
    expect(opened, isEmpty);
  });

  test(
    'the last DNS or TLS failure remains visible through managed playback',
    () async {
      final id = await enable();
      for (final reason in [
        LxRequestFailure.dns,
        LxRequestFailure.tls,
        LxRequestFailure.certificate,
        LxRequestFailure.timeout,
      ]) {
        transportFailure = reason;
        await expectLater(
          registry.resolve(
            distinctSong(reason.index + 1),
            OnlineQuality.standard,
            preferredSourceId: id,
          ),
          throwsA(
            isA<LxRequestException>().having(
              (error) => error.reason,
              'reason',
              reason,
            ),
          ),
        );
      }
      expect(opened, isEmpty);
    },
  );

  test('an invalid first import does not leave a disabled or half-installed source', () async {
    expect(await manager.import(utf8.encode('$_script invalid;')), isFalse);
    expect(manager.error, '脚本初始化失败。');
    expect(manager.sources, isEmpty);
    expect(await store.load(), isEmpty);
    expect(fetched, isEmpty);
  });

  test(
    'old catalogs load without domain approval and save the new source schema',
    () async {
      final id = await enable();
      final old = manager.sources.single.toJson()
        ..remove('platforms')
        ..['qualities'] = ['128k', '320k']
        ..['api'] = ['no longer a domain list']
        ..['media'] = [];
      await File('${root.path}/sources.json').writeAsString(
        jsonEncode({
          'schema': 1,
          'sources': [old],
        }),
      );
      final loaded = await store.load();
      expect(loaded.single.id, id);
      expect(loaded.single.enabled, isTrue);
      expect(loaded.single.qualities, isNotEmpty);
      await store.save(loaded);
      final saved = jsonDecode(
        await File('${root.path}/sources.json').readAsString(),
      ) as Map;
      expect(saved['schema'], 3);
      expect((saved['sources'] as List).single, isNot(contains('api')));
      expect((saved['sources'] as List).single, isNot(contains('media')));
    },
  );

  test(
    'media redirects can move to a new public HTTPS host without user setup',
    () async {
      final calls = <Uri>[];
      final readers = <_Read>[];
      final owner = PcmCancellation();
      final transport = LxMediaTransport(
        Uri.https('audio.example.test', '/song'),
        owner,
        open: (uri, headers, scope) async {
          scope.check();
          expect(headers['range'], 'bytes=0-');
          expect(
            headers.keys,
            unorderedEquals(['accept', 'range', 'user-agent']),
          );
          expect(headers['user-agent'], contains('Mobile Safari'));
          calls.add(uri);
          final reader = _Read();
          readers.add(reader);
          return FixtureRangeResponse(
            status: calls.length == 1 ? 302 : 206,
            headers: calls.length == 1
                ? {
                    'location': ['https://other-cdn.example.test/song'],
                  }
                : {},
            body: reader,
          );
        },
      );
      final response = await transport.open(0, null, PcmCancellation());
      expect(calls.map((uri) => uri.host), [
        'audio.example.test',
        'other-cdn.example.test',
      ]);
      expect(readers.first.closed, isTrue);
      expect(response.status, 206);
      response.body.close();
      expect(readers.last.closed, isTrue);
      owner.cancel();
    },
  );

  for (final type in {
    'audio/x-mpeg3': 'audio/mpeg',
    'application/x-flac': 'audio/flac',
    'Application/MP4; codecs=mp4a': 'audio/mp4',
  }.entries) {
    test(
      'LX playback normalizes ${type.key} for the first range and seek only',
      () async {
        final owner = PcmCancellation();
        final requests = <Map<String, String>>[];
        final uri = Uri.https(_media, '/song');
        Future<FixtureRangeResponse> open(
          Uri _,
          Map<String, String> headers,
          PcmCancellation scope,
        ) async {
          requests.add(headers);
          return FixtureRangeResponse(
            status: 206,
            headers: {
              'content-type': [type.key],
            },
            body: _Read(),
          );
        }

        final transport = LxMediaTransport(uri, owner, open: open);
        final initial = await transport.open(0, null, owner);
        final seek = await transport.open(2048, '"song"', owner);
        final download = await LxMediaTransport.download(
          uri,
          owner,
          open: open,
        ).open(0, null, owner);
        expect(requests.map((h) => h['user-agent']).toSet(), {
          requests.first['user-agent'],
        });
        expect(requests.first['user-agent'], contains('Mobile Safari'));
        expect(requests.map((h) => h['range']), [
          'bytes=0-',
          'bytes=2048-',
          null,
        ]);
        expect(requests[1]['if-range'], '"song"');
        expect(initial.headers['content-type'], [type.value]);
        expect(seek.headers['content-type'], [type.value]);
        expect(download.headers['content-type'], [type.key]);
        for (final response in [initial, seek, download]) {
          response.body.close();
        }
      },
    );
  }

  test(
    'LX rejects repeated MIME types and rejects aliases for non-audio bytes',
    () async {
      for (final types in [
        ['application/mp4', 'audio/mp4'],
        ['application/mp4'],
      ]) {
        final owner = PcmCancellation();
        final reader = EncodedFixtureRead(Uint8List(128), 0);
        final transport = LxMediaTransport(
          Uri.https(_media, '/song'),
          owner,
          open: (_, _, _) async => FixtureRangeResponse(
            status: 200,
            headers: {
              'content-length': ['128'],
              'content-type': types,
            },
            body: reader,
          ),
        );
        await expectLater(
          openLxAudio(transport, owner),
          throwsA(isA<FixtureMediaException>()),
        );
        expect(reader.closed, isTrue);
      }
    },
  );

  test('transfer trace captures LX timing and API candidate results without header or URL data', () async {
    final recorder = DiagnosticRecorder()..setEnabled(true);
    addTearDown(recorder.dispose);
    final id = await enable();
    final trace = recorder.begin(DiagnosticOperation.download)!;
    requestAttempts = 2;
    useLastCandidate = true;
    transientFailures = 1;
    expect(
      await registry.download(
        id,
        track,
        OnlineQuality.standard,
        cancellation: PcmCancellation(),
        trace: trace,
        write: (_) async {},
        onTotal: (_) {},
      ),
      'mp3',
    );
    final text = utf8.decode(recorder.export({}).bytes);
    final log = (jsonDecode(text) as Map)['events'] as List;
    expect(log.every((row) => row['operationId'] == trace.id), isTrue);
    final errors = log.where((row) => row['event'] == 'lxApiFailure').toList();
    expect(errors.map((row) => row['reason']), ['apiAddress', 'timeout']);
    expect(errors.last['candidate'], 2);
    final reply = log.singleWhere((row) => row['event'] == 'lxApiResponse');
    expect(reply['status'], 200);
    expect(reply['candidate'], 3);
    expect(reply['elapsedMs'], isA<int>());
    expect(log.last['medium'], 'mp3');
    for (final secret in [_api, _media, mediaUrl, id, '127.0.0.1']) {
      expect(text, isNot(contains(secret)));
    }
  });

  test('a download uses a full GET with a fixed media User-Agent on each checked hop', () async {
    final calls = <Uri>[];
    final bytes = mp3Fixture();
    final reader = EncodedFixtureRead(bytes, 0);
    final redirect = _Read();
    final work = PcmCancellation();
    final recorder = DiagnosticRecorder()..setEnabled(true);
    addTearDown(recorder.dispose);
    final transport = LxMediaTransport.download(
      Uri.https(_media, '/song', {'key': 'private-query-value'}),
      work,
      trace: recorder.begin(DiagnosticOperation.download),
      open: (uri, headers, _) async {
        calls.add(uri);
        if (headers.containsKey('range') ||
            !headers.containsKey('user-agent')) {
          return FixtureRangeResponse(status: 403, headers: {}, body: _Read());
        }
        expect(headers.keys, unorderedEquals(['accept', 'user-agent']));
        expect(headers['user-agent'], contains('Mobile Safari'));
        if (calls.length == 1) {
          return FixtureRangeResponse(
            status: 302,
            headers: {
              'location': ['https://other-cdn.example.test/song'],
            },
            body: redirect,
          );
        }
        return FixtureRangeResponse(
          status: 200,
          headers: {
            'content-length': ['${bytes.length}'],
            'content-type': ['audio/mpeg'],
          },
          body: reader,
        );
      },
    );
    final saved = BytesBuilder();
    expect(
      await downloadLxAudio(
        transport,
        work,
        (chunk) async => saved.add(chunk),
        (_) {},
      ),
      'mp3',
    );
    expect(calls.map((uri) => uri.host), [_media, 'other-cdn.example.test']);
    expect(saved.takeBytes(), bytes);
    expect(redirect.closed, isTrue);
    expect(reader.closed, isTrue);
    final text = utf8.decode(recorder.export({}).bytes);
    final responses = (jsonDecode(text) as Map)['events'] as List;
    expect(responses.map((entry) => entry['status']), [302, 200]);
    expect(responses.map((entry) => entry['ranged']), [false, false]);
    expect(responses.map((entry) => entry['redirects']), [0, 1]);
    expect(text, isNot(contains('private-query-value')));
    expect(text, isNot(contains(_media)));
  });

  test(
    'a download redirect cannot dial a private or non-HTTPS target',
    () async {
      final first = _Read();
      var calls = 0;
      final work = PcmCancellation();
      final transport = LxMediaTransport.download(
        Uri.https(_media, '/song'),
        work,
        open: (_, _, _) async {
          calls++;
          return FixtureRangeResponse(
            status: 302,
            headers: {
              'location': ['https://127.0.0.1/song'],
            },
            body: first,
          );
        },
      );
      await expectLater(
        downloadLxAudio(transport, work, (_) async {}, (_) {}),
        throwsA(
          isA<LxRequestException>().having(
            (error) => error.reason,
            'reason',
            LxRequestFailure.mediaAddress,
          ),
        ),
      );
      expect(calls, 1);
      expect(first.closed, isTrue);
    },
  );

  test('automatic media destinations still reject unsafe redirects before opening them', () async {
    for (final target in [
      'https://127.0.0.1/song',
      'http://public.example.test:65536/song',
      'https://user@other.example.test/song',
      'file:///etc/passwd',
    ]) {
      final calls = <Uri>[];
      final first = _Read();
      final owner = PcmCancellation();
      final transport = LxMediaTransport(
        Uri.https('audio.example.test', '/song'),
        owner,
        open: (uri, _, _) async {
          calls.add(uri);
          return FixtureRangeResponse(
            status: 302,
            headers: {
              'location': [target],
            },
            body: first,
          );
        },
      );
      await expectLater(
        transport.open(0, null, PcmCancellation()),
        throwsA(isA<OnlineException>()),
      );
      expect(calls, hasLength(1));
      expect(first.closed, isTrue);
      owner.cancel();
    }
  });
}

final class _Read implements ControlledPcmRead {
  bool closed = false;
  @override
  Future<Uint8List> read(int maximum) async => Uint8List(0);
  @override
  void close() => closed = true;
}

final class _QqSource implements PlaybackUrlResolver {
  int calls = 0;
  bool fail = false;
  @override
  String get sourceId => 'qq';
  @override
  Future<OnlineStream> resolve(QqTrack track, OnlineQuality quality) async {
    calls++;
    if (fail) throw const OnlineException(OnlineErrorKind.unavailable);
    return OnlineStream(
      uri: Uri.parse('https://qq.example.test/audio'),
      sourceId: sourceId,
      requestedQuality: quality,
    );
  }

  @override
  void close() {}
}

final class _Input implements ControlledPcmInput {
  @override
  int get channels => 2;
  @override
  int get frames => 32000;
  @override
  int get sampleRate => 16000;
  @override
  bool get seekable => true;
  @override
  void close() {}
  @override
  Future<ControlledPcmRead> openAt(int frame, PcmCancellation cancellation) =>
      throw UnimplementedError();
}

final class _ControlledPlayer extends FakeAudioEngine
    implements ControlledPcmAudioEngine, ControlledEncodedAudioEngine {
  ControlledAudioInput? bound;
  bool revoked = false;

  @override
  Future<void> openControlledPcm(
    ControlledPcmInput input, {
    required String title,
    Duration? start,
    String? artist,
    String? album,
    Uri? artwork,
    String? identity,
    PcmCancellation? cancellation,
    PcmCancellation? opening,
  }) => _open(
    input,
    title: title,
    artist: artist,
    album: album,
    identity: identity!,
    cancellation: cancellation,
    opening: opening,
  );

  @override
  Future<void> openControlledEncoded(
    ControlledEncodedInput input, {
    required String title,
    Duration? start,
    String? artist,
    String? album,
    Uri? artwork,
    required String identity,
    PcmCancellation? cancellation,
    PcmCancellation? opening,
  }) => _open(
    input,
    title: title,
    artist: artist,
    album: album,
    identity: identity,
    cancellation: cancellation,
    opening: opening,
  );

  Future<void> _open(
    ControlledAudioInput input, {
    required String title,
    String? artist,
    String? album,
    required String identity,
    PcmCancellation? cancellation,
    PcmCancellation? opening,
  }) async {
    opening?.check();
    bound = input;
    cancellation?.listen(() {
      revoked = true;
      input.close();
    });
    await super.openQueue([
      AudioTrack(uri: identity, title: title, artist: artist, album: album),
    ]);
  }
}
