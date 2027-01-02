import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/audio_engine.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';
import 'package:motif/library/domain/local_playback_matcher.dart';
import 'package:motif/online/application/online_playback_controller.dart';
import 'package:motif/online/application/track_playback_resolver.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_audio_media.dart';
import 'package:motif/online/lx/lx_media_inspection.dart';
import 'package:motif/online/lx/lx_music_platform.dart';
import 'package:motif/online/lx/lx_network.dart';
import 'package:motif/online/lx/lx_platform_catalog.dart';
import 'package:motif/online/lx/lx_source_manager.dart';
import 'package:motif/online/lx/lx_source_store.dart';
import 'package:motif/settings/online_playback_preferences.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';

import '../support/library_fixtures.dart';
import '../support/lx_catalog_fixture.dart';
import '../support/lx_encoded_fixture.dart';
import 'playback_fakes.dart';

// One possible encoding of the January 2 observation, not the original bytes.
// The ID3 tag and carrier plus six complete frames and a header take 1417 B.
Uint8List _shortAudio() {
  const tag = 56, carrier = 417, frames = 942;
  int offset(int index) => tag + carrier + index * 144000 * 48 ~/ 44100;
  final bytes = Uint8List(offset(frames))
    ..setAll(0, [73, 68, 51, 4, 0, 0, 0, 0, 0, tag - 10])
    ..setAll(tag, [255, 251, 144, 0])
    ..setAll(tag + 36, 'Info'.codeUnits);
  ByteData.sublistView(bytes, tag)
    ..setUint32(40, 3)
    ..setUint32(44, frames)
    ..setUint32(48, bytes.length - tag);
  for (var i = 0; i < frames; i++) {
    final pad = offset(i + 1) - offset(i) - 156;
    bytes.setAll(offset(i), [255, 251, 48 + pad * 2, 0]);
  }
  return bytes;
}

void main() {
  for (final fullClock in [false, true]) {
    test(
      'a capped 148117-byte range is distinct from the file length (full clock=$fullClock)',
      () async {
        // A 48k intro followed by 320k audio can produce a high-tier file.
        // Neither the size of the intro nor the total may replace frame timing.
        final head = _shortAudio()..setAll(56 + 36, 'Xing'.codeUnits);
        final total = head.length + (10145 - 942) * 1044;
        if (fullClock) {
          ByteData.sublistView(head, 56)
            ..setUint32(44, 10145)
            ..setUint32(48, total - 56);
        }
        final info = LxMediaInspection();
        final reader = EncodedFixtureRead(head, 0);
        EncodedFixtureRead? tail;
        final wire = LxMediaTransport(
          Uri.https('audio.fixture.invalid', '/stream'),
          PcmCancellation(),
          open: (_, headers, _) async {
            if (headers['range'] != 'bytes=0-') {
              expectSync(fullClock, isTrue);
              expectSync(headers['range'], 'bytes=${total - 128}-');
              expectSync(headers['if-range'], '"same"');
              return FixtureRangeResponse(
                status: 206,
                headers: {
                  'content-length': ['128'],
                  'content-range': ['bytes ${total - 128}-${total - 1}/$total'],
                  'content-type': ['audio/mpeg'],
                  'etag': ['"same"'],
                },
                body: tail = EncodedFixtureRead(Uint8List(128), 0),
              );
            }
            expectSync(headers['range'], 'bytes=0-');
            return FixtureRangeResponse(
              status: 206,
              headers: {
                'content-length': ['148117'],
                'content-range': ['bytes 0-148116/$total'],
                'content-type': ['audio/mpeg'],
                'etag': ['"same"'],
              },
              body: reader,
            );
          },
        );
        final pending = openLxAudio(
          wire,
          PcmCancellation(),
          check: LxAudioCheck(
            265000,
            playbackQuality: OnlineQuality.high,
            inspection: info,
          ),
        );
        if (fullClock) {
          final input = await pending as ControlledEncodedInput;
          expect(input.size, total - 56);
          input.close();
          expect(info.measuredMs, closeTo(265000, 30));
        } else {
          await expectLater(
            pending,
            throwsA(
              isA<LxAudioCheckFailure>().having(
                (e) => e.issue,
                'issue',
                LxAudioCheckIssue.wrongDuration,
              ),
            ),
          );
          expect(info.measuredMs, 24607);
        }
        expect(reader.closed, isTrue);
        expect(tail?.closed, fullClock ? isTrue : isNull);
        expect(info.probeBytes, 790 + (fullClock ? 128 : 0));
        expect(info.contentLength, 148117);
        expect(info.rangeEnd, 148116);
        expect(info.rangeTotal, total);
      },
    );
  }

  for (final fromQueue in [false, true]) {
    test(
      'short TX audio, timeout and six misses, then manual retry (next=$fromQueue)',
      () async {
        final root = await Directory.systemTemp.createTemp('motif-duration-');
        final qq = FakePlaybackSource('qq');
        final sources = MusicSourceRegistry(qq: qq);
        final catalog = CatalogFixture()
          ..rows[LxPlatform.kw] = []
          ..rows[LxPlatform.kg] = [];
        final short = EncodedFixtureTransport(_shortAudio());
        final complete = EncodedFixtureTransport(
          mp3Fixture(frames: 10145, kbps: 320, timing: true),
        );
        final calls = <String>[];
        var recovered = false;
        final manager = LxSourceManager(
          registry: sources,
          store: LxSourceStore(() async => root),
          catalog: LxPlatformCatalog(open: catalog.open),
          run:
              (
                _, {
                required info,
                event,
                required onRequest,
                required cancellation,
              }) async {
                if (event == null) {
                  return {
                    'capabilities': {
                      'sources': {
                        for (final p in ['tx', 'kw', 'kg'])
                          p: {
                            'type': 'music',
                            'actions': ['musicUrl'],
                            'qualitys': ['320k'],
                          },
                      },
                    },
                  };
                }
                final name = info['name']!;
                calls.add("${event['source']}/$name");
                return switch (name) {
                  'A' => {'error': 'unavailable'},
                  'B' => {
                    'url':
                        'https://secret.invalid/${recovered ? "full" : "clip"}',
                  },
                  _ => {'error': 'timeout'},
                };
              },
          mediaOpen: (uri, _, scope) =>
              (uri.path == '/clip' ? short : complete).open(0, null, scope),
        );
        final engine = _Engine();
        final settings = OnlinePlaybackSettingsController(
          MemoryPlaybackPreferencesStore(),
        );
        final log = DiagnosticRecorder()..setEnabled(true);
        final player = OnlinePlaybackController(
          engine: engine,
          settings: settings,
          diagnostics: log,
          resolver: TrackPlaybackResolver(
            sources: sources,
            matchLocal: (track, _) async => track.mid == 'songMid1'
                ? LocalPlaybackResolution(
                    status: LocalPlaybackStatus.selected,
                    reason: LocalPlaybackReason.uniqueVersion,
                    candidates: [playbackFile(1)],
                    selected: playbackFile(1),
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
          player.dispose();
          settings.dispose();
          log.dispose();
          await engine.dispose();
          manager.dispose();
          sources.close();
          await manager.store.urls.flush();
          await root.delete(recursive: true);
        });
        final ids = <String, String>{};
        for (final name in ['C', 'A', 'B']) {
          expect(
            await manager.import(utf8.encode('/*\n * @name $name\n */')),
            isTrue,
          );
          ids[name] = manager.sources.last.id;
        }
        await settings.initialize();
        await settings.save(
          OnlinePlaybackPreferences(
            quality: OnlineQuality.high,
            preferredSourceId: ids['A']!,
            fallbackOrder: [ids['B']!, ids['C']!],
            preloadNext: false,
          ),
        );
        final song = catalogTrack(duration: 265000);
        if (fromQueue) {
          expect(await player.playQueue([playbackTrack(1), song]), isTrue);
          expect(await player.next(), isFalse);
          expect(player.currentTrack?.mid, 'songMid1');
        } else {
          expect(await player.playQueue([song]), isFalse);
        }
        final report = utf8.decode(log.export({}).bytes);
        expect(report, isNot(contains('secret.invalid')));
        final rows = (jsonDecode(report)['events'] as List).cast<Map>();
        final media = rows.singleWhere((e) => e['event'] == 'lxMediaFailure');
        expect(media['reason'], 'wrongDuration');
        expect(media['durationMs'], 265000);
        expect(media['measuredMs'], 24607);
        expect(
          rows
              .where((e) => e['event'] == 'sourceRequest')
              .map((e) => e['sourceIndex']),
          [3, 4, 2, 3, 4, 2, 3, 4, 2],
        );
        expect(rows.where((e) => e['event'] == 'sourceFallback'), hasLength(8));
        expect(calls, ['tx/A', 'tx/B', 'tx/C']);
        expect(catalog.queries, [LxPlatform.kw, LxPlatform.kg]);
        expect(short.readers.single.closed, isTrue);
        expect(short.bytes, hasLength(148117));
        expect(media['toleranceMs'], 5300);
        expect(media['rangeTotal'], 148117);
        expect(media['contentLength'], 148117);
        expect(media['timingHeader'], 'info');
        expect(media['declaredFrames'], 942);
        expect(media['sampleRate'], 44100);
        expect(media['audioBitrate'], 48000);
        expect(media['prefixFrames'], 4);
        expect(media['probeBytes'], 790);
        expect(
          rows.lastWhere((e) => e['event'] == 'playbackFailed')['reason'],
          'unavailable',
        );
        expect(player.error, contains('已选音源'));
        expect(player.error, contains('24.607'));
        expect(player.error, contains('265'));
        expect(player.error, contains('超时'));
        expect(player.canRetry, isTrue);
        expect(complete.opens, isEmpty);

        // The same returned clip is still ineligible. The timed-out script
        // and the public catalogs can be asked again, once per selection.
        expect(await player.retry(), isFalse);
        expect(calls.skip(3), ['tx/A', 'tx/B', 'tx/C']);
        expect(catalog.queries.skip(2), [LxPlatform.kw, LxPlatform.kg]);
        expect(short.opens, hasLength(1));
        final retry = utf8.decode(log.export({}).bytes);
        final events = (jsonDecode(retry)['events'] as List).cast<Map>();
        final cooldown = events.singleWhere((e) => e['event'] == 'lxCooldown');
        expect(cooldown['reason'], 'wrongDuration');
        expect(cooldown['platform'], 'tx');
        expect(
          events.where((e) => e['event'] == 'lxMediaFailure'),
          hasLength(1),
        );
        expect(retry, isNot(contains('secret.invalid')));
        recovered = true;
        expect(await player.retry(), isTrue);
        expect(calls.skip(6), ['tx/A', 'tx/B']);
        expect(complete.opens, hasLength(1));
        expect(player.currentTrack?.mid, song.mid);
        expect(player.error, isNull);
        expect(qq.calls, isEmpty);
      },
    );
  }
}

class _Engine extends FakeAudioEngine implements ControlledEncodedAudioEngine {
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
  }) async {
    cancellation?.listen(input.close);
    await openQueue([AudioTrack(uri: identity, title: title)]);
  }
}
