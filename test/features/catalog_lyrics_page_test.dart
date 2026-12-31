import 'dart:async';

import 'package:flutter/gestures.dart'
    show PointerDeviceKind, PointerScrollEvent;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/audio/audio_engine.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/features/player/catalog_player_page.dart';
import 'package:motif/features/player/catalog_player_widgets.dart';
import 'package:motif/features/player/player_track_title.dart';
import 'package:motif/features/player/track_lyrics_pane.dart';
import 'package:motif/features/player/word_timed_lyric.dart';
import 'package:motif/library/domain/local_playback_matcher.dart';
import 'package:motif/lyrics/timed_lyrics.dart';
import 'package:motif/lyrics/lyric_display_controller.dart';
import 'package:motif/online/application/online_playback_controller.dart';
import 'package:motif/online/application/track_playback_resolver.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';

import '../online/playback_fakes.dart';
import '../support/library_fixtures.dart';

class _Engine extends FakeAudioEngine implements ControlledEncodedAudioEngine {
  final clock = StreamController<Duration>.broadcast();
  final total = StreamController<Duration>.broadcast();
  final seeks = <Duration>[];
  @override
  Stream<Duration> get position => clock.stream;
  @override
  Stream<Duration> get duration => total.stream;
  @override
  Future<void> seek(Duration p) async {
    seeks.add(p);
    clock.add(p);
  }

  @override
  Future<void> openControlledEncoded(
    ControlledEncodedInput input, {
    required String title,
    Duration? start,
    required String identity,
    String? artist,
    String? album,
    Uri? artwork,
    PcmCancellation? cancellation,
    PcmCancellation? opening,
  }) => openQueue([
    AudioTrack(uri: identity, title: title, artist: artist, album: album),
  ]);
  @override
  Future<void> dispose() async {
    await clock.close();
    await total.close();
    await super.dispose();
  }
}

class _Sequential implements ControlledEncodedInput {
  @override
  int get size => 128;
  @override
  bool get seekable => false;
  @override
  ControlledAudioFormat get format => ControlledAudioFormat.mp3;
  @override
  Future<ControlledPcmRead> openAt(int offset, PcmCancellation request) =>
      throw UnimplementedError();
  @override
  void close() {}
}

void main() {
  late _Engine engine;
  late FakePlaybackSource source;
  late OnlinePlaybackSettingsController settings;
  late OnlinePlaybackController player;
  late LyricDisplayController lyricDisplay;
  late GlobalKey<NavigatorState> navigator;
  late List<String> ids;
  late List<PcmCancellation> owners;
  late LoadTrackLyrics reply;
  final tracks = [playbackTrack(1), playbackTrack(2)];
  TimedLyrics sheet(String id) => TimedLyrics([
    for (var i = 0; i < 110; i++)
      LyricLine(
        i * 1000,
        '$id / $i',
        translation: 'Translation $i',
        romanization: 'Reading $i',
        words: [
          LyricWord(i * 1000, i * 1000 + 500, id),
          LyricWord(i * 1000 + 500, i * 1000 + 1000, ' / $i'),
        ],
      ),
  ]);
  setUp(() {
    source = FakePlaybackSource('qq');
    navigator = GlobalKey<NavigatorState>();
    ids = [];
    owners = [];
    lyricDisplay = LyricDisplayController();
    reply = (track, _) async => sheet(track.mid);
  });
  tearDown(() async {
    player.dispose();
    lyricDisplay.dispose();
    player.resolver.sources.close();
    settings.dispose();
    await engine.dispose();
  });
  Future<TimedLyrics> load(QqTrack t, PcmCancellation c) {
    ids.add(t.mid);
    owners.add(c);
    return reply(t, c);
  }

  Future<void> mount(
    WidgetTester t, {
    bool catalog = true,
    Size size = const Size(390, 844),
    double scale = 1,
    Brightness brightness = Brightness.light,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = size;
    addTearDown(t.view.reset);
    engine = _Engine();
    settings = OnlinePlaybackSettingsController(
      MemoryPlaybackPreferencesStore(),
    );
    await settings.initialize();
    player = OnlinePlaybackController(
      engine: engine,
      settings: settings,
      resolver: TrackPlaybackResolver(
        sources: MusicSourceRegistry(qq: source),
        matchLocal: (_, _) async => LocalPlaybackResolution(
          status: LocalPlaybackStatus.noMatch,
          reason: LocalPlaybackReason.noCandidates,
          candidates: [],
        ),
        prepareLocal: (f) async => f,
      ),
      confirmLocal: (_, _) async => null,
    );
    if (catalog) await player.playQueue(tracks);
    await t.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        theme: ThemeData(brightness: brightness),
        builder: (ctx, child) => MediaQuery(
          data: MediaQuery.of(ctx)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: CatalogPlayerPage(
          lyricDisplay: lyricDisplay,
          playback: player,
          loadLyrics: load,
          onOpenSettings: () {
            unawaited(
              navigator.currentState!.push<void>(
                MaterialPageRoute(
                  builder: (_) => const Scaffold(body: Text('SettingsFixture')),
                ),
              ),
            );
          },
        ),
      ),
    );
    engine.total.add(const Duration(minutes: 3));
    await t.pumpAndSettle();
    addTearDown(() async {
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  Future<void> tab(WidgetTester t, String name) async {
    await t.tap(find.byTooltip('$name页'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    await t.pump();
  }

  Future<void> openQueue(WidgetTester t) async {
    await t.tap(find.byKey(const Key('catalog-open-queue')));
    await t.pumpAndSettle();
  }

  bool selected(WidgetTester t, int ms) => t
      .widget<Semantics>(find.byKey(ValueKey('lyric-line-$ms')))
      .properties
      .selected!;
  void expectReadingPosition(WidgetTester t, Finder original) {
    final viewport = t.getRect(find.byType(CustomScrollView));
    final fraction =
        (t.getCenter(original).dy - viewport.top) / viewport.height;
    expect(fraction, closeTo(.37, .015));
  }

  testWidgets(
    'current original stays in the upper middle on advance, far seek and reverse',
    (t) async {
      await mount(t);
      await tab(t, '歌词');
      final original = find.byKey(const Key('active-lyric-words'));
      for (final second in [1, 2, 70, 69, 109, 0]) {
        engine.clock.add(Duration(seconds: second));
        await t.pumpAndSettle();
        expect(selected(t, second * 1000), isTrue);
        expectReadingPosition(t, original);
      }
      expect(ids, hasLength(1));
      expect(engine.seeks, isEmpty);
    },
  );

  testWidgets(
    'idle return restores a paused line outside the lazy list without seeking',
    (t) async {
      await mount(t);
      await tab(t, '歌词');
      await engine.pause();
      await t.pumpAndSettle();
      final original = find.byKey(const Key('active-lyric-words'));
      expectReadingPosition(t, original);
      await t.drag(find.byType(CustomScrollView), const Offset(0, -1800));
      await t.pumpAndSettle();
      expect(original, findsNothing);
      expect(find.text('回到当前句'), findsNothing);
      await t.pump(const Duration(seconds: 3));
      await t.pumpAndSettle();
      expectReadingPosition(t, original);
      expect(engine.seeks, isEmpty);
      expect(player.isPlaying, isFalse);
    },
  );

  testWidgets(
    'lyrics wait through repeated drags and return to the latest line',
    (t) async {
      await mount(t);
      await tab(t, '歌词');
      final view = find.byType(CustomScrollView);
      final scroll = t.widget<CustomScrollView>(view).controller!;
      await t.drag(view, const Offset(0, -300));
      await t.pumpAndSettle();
      await t.pump(const Duration(seconds: 2));
      final held = scroll.offset;
      final drag = await t.startGesture(t.getCenter(view));
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(scroll.offset, held);
      await drag.moveBy(const Offset(0, -140));
      await drag.moveBy(const Offset(0, -60));
      await t.pump();
      final offset = scroll.offset;
      expect(offset, greaterThan(held));
      engine.clock.add(const Duration(seconds: 60));
      await t.pump();
      await t.pump(const Duration(seconds: 4));
      expect(scroll.offset, offset);
      await drag.up();
      await t.pumpAndSettle();
      await t.pump(const Duration(seconds: 2));
      engine.clock.add(const Duration(seconds: 61));
      await t.pump();
      expect(scroll.offset, offset);
      expect(find.byKey(const ValueKey('lyric-line-61000')), findsNothing);
      await t.pump(const Duration(seconds: 1));
      await t.pumpAndSettle();
      expect(selected(t, 61000), isTrue);
      expectReadingPosition(t, find.byKey(const Key('active-lyric-words')));
      expect(engine.seeks, isEmpty);
      engine.clock.add(const Duration(seconds: 62));
      await t.pumpAndSettle();
      expectReadingPosition(t, find.byKey(const Key('active-lyric-words')));
    },
  );

  testWidgets('lyrics restart the idle delay after each wheel scroll', (
    t,
  ) async {
    await mount(t);
    await tab(t, '歌词');
    final view = find.byType(CustomScrollView);
    final scroll = t.widget<CustomScrollView>(view).controller!;
    for (var i = 0; i < 2; i++) {
      final before = scroll.offset;
      await t.sendEventToBinding(
        PointerScrollEvent(
          position: t.getCenter(view),
          scrollDelta: const Offset(0, 120),
        ),
      );
      await t.pump();
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(scroll.offset, closeTo(before + 120, .1));
    }
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expectReadingPosition(t, find.byKey(const Key('active-lyric-words')));
  });

  for (final keyboard in [true, false]) {
    final action = keyboard ? 'Page Down' : 'a scrollbar track click';
    testWidgets(
      'paused lyrics return after three idle seconds following $action',
      (t) async {
        await mount(t);
        await tab(t, '歌词');
        await engine.pause();
        await t.pumpAndSettle();
        final view = find.byType(CustomScrollView);
        final original = find.byKey(const Key('active-lyric-words'));
        final scroll = t.widget<CustomScrollView>(view).controller!;
        final start = scroll.offset;
        if (keyboard) {
          Focus.of(t.element(original)).requestFocus();
          await t.pumpAndSettle();
          await t.sendKeyEvent(LogicalKeyboardKey.pageDown);
        } else {
          final track = t.getRect(view).centerRight - const Offset(3, 0);
          final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
          await mouse.addPointer();
          await mouse.moveTo(track);
          await t.pumpAndSettle();
          await mouse.down(track);
          await mouse.up();
          await mouse.removePointer();
        }
        await t.pumpAndSettle();
        final paged = scroll.offset;
        expect(paged, greaterThan(start + t.getSize(view).height / 2));
        await t.pump(const Duration(seconds: 2));
        expect(scroll.offset, paged);
        await t.pump(const Duration(seconds: 1));
        await t.pumpAndSettle();
        expect(original, findsOneWidget);
        expectReadingPosition(t, original);
        expect(engine.seeks, isEmpty);
        expect(player.isPlaying, isFalse);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );
  }

  testWidgets(
    'Page Down can interrupt lyric auto-scroll until the next idle return',
    (t) async {
      await mount(t);
      await tab(t, '歌词');
      final original = find.byKey(const Key('active-lyric-words'));
      Focus.of(t.element(original)).requestFocus();
      await t.pumpAndSettle();
      final view = find.byType(CustomScrollView);
      final scroll = t.widget<CustomScrollView>(view).controller!;
      engine.clock.add(const Duration(seconds: 1));
      await t.pump();
      await t.pump(const Duration(milliseconds: 60));
      expect(scroll.position.isScrollingNotifier.value, isTrue);
      await t.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await t.pumpAndSettle();
      final paged = scroll.offset;
      engine.clock.add(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(scroll.offset, paged);
      await t.pump(const Duration(seconds: 3));
      await t.pumpAndSettle();
      expect(selected(t, 2000), isTrue);
      expectReadingPosition(t, original);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'leaving lyrics cancels browsing and reopening follows playback',
    (t) async {
      await mount(t);
      await tab(t, '歌词');
      final view = find.byType(CustomScrollView);
      await t.drag(view, const Offset(0, -400));
      await t.pumpAndSettle();
      await tab(t, '封面');
      engine.clock.add(const Duration(seconds: 70));
      await tab(t, '歌词');
      await t.pumpAndSettle();
      expect(selected(t, 70000), isTrue);
      expectReadingPosition(t, find.byKey(const Key('active-lyric-words')));
      await t.drag(view, const Offset(0, -200));
      await t.pumpAndSettle();
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('lyrics start the idle delay only after a fling settles', (
    t,
  ) async {
    await mount(t);
    await tab(t, '歌词');
    final view = find.byType(CustomScrollView);
    final scroll = t.widget<CustomScrollView>(view).controller!;
    await t.fling(view, const Offset(0, -280), 3000);
    await t.pump();
    expect(scroll.position.isScrollingNotifier.value, isTrue);
    await t.pumpAndSettle();
    final stopped = scroll.offset;
    await t.pump(const Duration(milliseconds: 2700));
    await t.pump();
    expect(scroll.offset, stopped);
    await t.pump(const Duration(milliseconds: 300));
    await t.pumpAndSettle();
    expectReadingPosition(t, find.byKey(const Key('active-lyric-words')));
  });

  testWidgets(
    'two-line header shows live metadata and fits long names at large text size',
    (t) async {
      await mount(t, size: const Size(320, 568), scale: 2, catalog: false);
      final bar = find.byType(AppBar);
      Finder heading(String text) =>
          find.descendant(of: bar, matching: find.text(text));
      expect(heading('暂无播放'), findsOneWidget);
      await engine.openQueue([
        const AudioTrack(uri: 'file:///untitled.flac', title: ' '),
      ]);
      await t.pumpAndSettle();
      expect(heading('未知曲目'), findsOneWidget);
      expect(
        find.descendant(of: bar, matching: find.byType(Text)),
        findsOneWidget,
      );
      const title = '回到海边的漫长旅途 · 现场录音特别版';
      const artist = '群星合唱团、海岸室内乐团';
      await engine.openQueue([
        const AudioTrack(
          uri: 'file:///long.flac',
          title: title,
          artist: artist,
        ),
      ]);
      await t.pumpAndSettle();
      final name = heading(title), singer = heading(artist);
      final nameStyle = t.widget<Text>(name),
          singerStyle = t.widget<Text>(singer);
      expect(
        nameStyle.style!.fontSize,
        greaterThan(singerStyle.style!.fontSize!),
      );
      for (final text in [nameStyle, singerStyle]) {
        expect(text.maxLines, 1);
        expect(text.overflow, TextOverflow.ellipsis);
      }
      final nameRect = t.getRect(name), singerRect = t.getRect(singer);
      expect(nameRect.top, greaterThanOrEqualTo(t.getRect(bar).top));
      expect(nameRect.bottom, lessThanOrEqualTo(singerRect.top));
      expect(singerRect.bottom, lessThanOrEqualTo(t.getRect(bar).bottom));
      expect(
        singerRect.right,
        lessThanOrEqualTo(t.getRect(find.byTooltip('更多操作')).left),
      );
      await player.playQueue(tracks);
      await tab(t, '歌词');
      expect(heading('Song 1'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(TrackLyricsPane),
          matching: find.text('Song 1'),
        ),
        findsNothing,
      );
      await player.next();
      await t.pumpAndSettle();
      expect(heading('Song 2'), findsOneWidget);
      expect(heading('Artist'), findsOneWidget);
      expect(heading('Song 1'), findsNothing);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'cover keeps the heart still while a long title loops and pauses',
    (t) async {
      await mount(t);
      final title = find.byType(PlayerTrackTitle);
      final heart = find.byKey(const Key('player-favorite'));
      final labels = find.descendant(of: title, matching: find.byType(Text));
      expect(labels, findsOneWidget);
      expect(t.widget<Text>(labels).maxLines, 1);
      final origin = t.getRect(title);
      final button = t.getRect(heart);
      final art = t.getRect(find.byType(SongArtwork));
      expect(origin.left, closeTo(art.left, .1));
      expect(button.right, closeTo(art.right, .1));
      expect(origin.center.dy, closeTo(button.center.dy, .1));
      expect(origin.right, lessThan(button.left));
      await t.pump(const Duration(seconds: 3));
      expect(t.getTopLeft(labels).dx, origin.left);

      await player.playQueue([
        QqTrack(
          mid: 'long',
          title: 'Empty Dream feat. A long title that cannot fit in one row',
          artists: const ['Artist'],
          album: '',
        ),
        tracks.last,
      ]);
      await t.pump();
      expect(labels, findsNWidgets(2));
      await t.pump(const Duration(milliseconds: 1700));
      expect(t.getTopLeft(labels.first).dx, origin.left);
      await t.pump(const Duration(milliseconds: 100));
      await t.pump(const Duration(seconds: 1));
      expect(t.getTopLeft(labels.first).dx, closeTo(origin.left - 36, .1));
      expect(t.getRect(heart), button);
      await t.pump(const Duration(minutes: 2));
      expect(t.getTopLeft(labels.last).dx, closeTo(origin.left, .1));
      await t.pump(const Duration(seconds: 1));
      expect(t.getTopLeft(labels.last).dx, closeTo(origin.left, .1));
      await t.pump(const Duration(seconds: 1));
      await t.pump(const Duration(seconds: 1));
      expect(t.getTopLeft(labels.first).dx, closeTo(origin.left - 36, .1));
      await player.next();
      await t.pumpAndSettle();
      expect(t.getTopLeft(labels).dx, origin.left);
      expect(t.widget<Text>(labels).data, 'Song 2');
    },
  );

  testWidgets('title respects reduced motion and remeasures after resize', (
    t,
  ) async {
    t.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await mount(t, size: const Size(320, 640), catalog: false);
    await engine.openQueue([
      const AudioTrack(uri: 'file:///long.flac', title: 'Longer name'),
    ]);
    await t.pumpAndSettle();
    final titles = find.descendant(
      of: find.byType(PlayerTrackTitle),
      matching: find.text('Longer name'),
    );
    expect(titles, findsOneWidget);
    t.platformDispatcher.clearAccessibilityFeaturesTestValue();
    await t.pump();
    expect(titles, findsNWidgets(2));
    t.view.physicalSize = const Size(720, 1024);
    await t.pumpAndSettle();
    expect(titles, findsOneWidget);
    await t.pump(const Duration(seconds: 2));
    expect(t.binding.hasScheduledFrame, isFalse);
  });

  Future<OnlineStream> standardStream(QqTrack track, OnlineQuality q) async =>
      OnlineStream(
        uri: Uri.https('media.example', '/song'),
        sourceId: 'qq',
        requestedQuality: q,
        effectiveQuality: OnlineQuality.standard,
        accountStandardOnly: true,
      );

  for (final floating in [true, false]) {
    testWidgets(
      'mini player shows only title and optional artist when floating=$floating',
      (t) async {
        source.reply = standardStream;
        await mount(t);
        expect(player.qualityNotice, isNotNull);
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: CatalogMiniPlayer(
                playback: player,
                onOpenPlayer: () {},
                floating: floating,
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        final labels = find.descendant(
          of: find.byType(CatalogMiniPlayer),
          matching: find.byType(Text),
        );
        expect(t.widgetList<Text>(labels).map((text) => text.data), [
          'Song 1',
          'Artist',
        ]);
        await player.playQueue([
          QqTrack(mid: 'solo', title: 'Solo', artists: const [], album: ''),
        ]);
        await t.pumpAndSettle();
        expect(player.qualityNotice, isNotNull);
        expect(t.widgetList<Text>(labels).map((text) => text.data), ['Solo']);
      },
    );
  }

  testWidgets(
    'the badge follows the resolved tier and keeps the account cap in a tooltip',
    (t) async {
      source.reply = standardStream;
      await mount(t);
      expect(find.text('标准'), findsOneWidget);
      expect(find.byTooltip('QQ 音乐 · 标准音质'), findsOneWidget);
      source.reply = (_, q) async => OnlineStream(
        uri: Uri.https('media.example', '/second'),
        sourceId: 'qq',
        requestedQuality: q,
        effectiveQuality: OnlineQuality.lossless,
      );
      await player.select(1);
      await t.pumpAndSettle();
      expect(find.byTooltip('QQ 音乐 · 标准音质'), findsNothing);
      expect(find.text('无损'), findsOneWidget);
      await player.playLocal(playbackFile(1));
      await t.pumpAndSettle();
      expect(find.text('128 kbps'), findsOneWidget);
      await engine.openQueue([
        const AudioTrack(uri: 'file:///unknown.flac', title: 'Unknown'),
      ]);
      await t.pumpAndSettle();
      expect(find.byKey(const Key('player-quality')), findsNothing);
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets('artist and outlined quality stay on one line in $brightness', (
      t,
    ) async {
      await mount(t, brightness: brightness);
      final line = find.byKey(const Key('player-artist-line'));
      final badge = find.byKey(const Key('player-quality'));
      final artist = find.descendant(of: line, matching: find.text('Artist'));
      final title = find.byType(PlayerTrackTitle);
      expect(t.getRect(artist).left, t.getRect(title).left);
      expect(t.getRect(artist).top, greaterThan(t.getRect(title).bottom));
      expect(t.getRect(badge).left, closeTo(t.getRect(artist).right + 10, .1));
      final theme = Theme.of(t.element(line));
      expect(theme.brightness, brightness);
      final decoration =
          t.widget<Container>(badge).decoration! as BoxDecoration;
      expect(decoration.border, Border.all(color: theme.colorScheme.outline));
      expect(
        t.widget<Text>(artist).style!.color,
        theme.colorScheme.onSurfaceVariant,
      );

      t.view.physicalSize = const Size(320, 568);
      const name = '特别长的歌手名称、第二位演唱者、第三位演唱者';
      await player.playQueue([
        QqTrack(mid: 'solo', title: 'Song', artists: const [name], album: ''),
      ]);
      await t.pumpAndSettle();
      final longName = find.descendant(of: line, matching: find.text(name));
      expect(t.widget<Text>(longName).maxLines, 1);
      expect(t.getRect(longName).right, lessThan(t.getRect(badge).left));
      expect(
        t.getRect(badge).right,
        lessThanOrEqualTo(t.getRect(line).right + .1),
      );
      expect(t.getCenter(badge).dy, closeTo(t.getCenter(longName).dy, .1));
      expect(t.takeException(), isNull);
    });
  }

  for (final scale in [1.0, 2.0]) {
    testWidgets('queue rows fit both lines at text scale $scale', (t) async {
      await mount(t, catalog: false, scale: scale);
      await player.playLocal(playbackFile(1));
      player.append([tracks.last]);
      await t.pumpAndSettle();
      await openQueue(t);
      final rows = find.descendant(
        of: find.byType(BottomSheet),
        matching: find.byType(ListTile),
      );
      expect(rows, findsNWidgets(2));
      for (final row in [rows.first, rows.last]) {
        final tile = t.widget<ListTile>(row);
        final rect = t.getRect(row);
        final title = t.getRect(find.byWidget(tile.title!));
        final artist = t.getRect(find.byWidget(tile.subtitle!));
        expect(rect.height, scale == 1 ? equals(60) : greaterThan(60));
        expect(title.top, greaterThan(rect.top));
        expect(artist.top, greaterThanOrEqualTo(title.bottom));
        expect(artist.bottom, lessThan(rect.bottom));
      }
    });
  }

  Finder queueRow(QqTrack track) =>
      find.byKey(ValueKey('queue-${track.identity}'));

  final queueList = find.descendant(
    of: find.byType(BottomSheet),
    matching: find.byType(ListView),
  );

  testWidgets('queue opens on a distant song and locates it again on demand', (
    t,
  ) async {
    await mount(t, catalog: false);
    final songs = List.generate(10000, playbackTrack);
    await player.playQueue(songs, startIndex: 8750, allowLargeCatalog: true);
    await t.pumpAndSettle();
    await openQueue(t);
    final current = queueRow(songs[8750]);
    final top = t.getTopLeft(queueList).dy;
    expect(t.getTopLeft(current).dy, closeTo(top, .1));
    expect(t.widget<ListTile>(current).selected, isTrue);
    expect(queueRow(songs.first), findsNothing);

    await t.drag(queueList, const Offset(0, -1200));
    await t.pumpAndSettle();
    engine.clock.add(const Duration(seconds: 12));
    await t.pumpAndSettle();
    expect(current, findsNothing);
    await t.tap(find.byTooltip('定位当前歌曲'));
    await t.pumpAndSettle();
    expect(t.getTopLeft(current).dy, closeTo(top, .1));

    final next = queueRow(songs[8752]);
    final before = t.getRect(next);
    await t.tap(next);
    await t.pumpAndSettle();
    expect(player.currentTrack, songs[8752]);
    expect(t.getRect(next), before);
    await t.tap(find.byTooltip('定位当前歌曲'));
    await t.pumpAndSettle();
    expect(t.getRect(next), before);
    await t.tap(find.byTooltip('关闭队列'));
    await t.pumpAndSettle();
    await openQueue(t);
    expect(t.getTopLeft(next).dy, closeTo(top, .1));
  });

  testWidgets('locating a fully visible song stops a queue fling in place', (
    t,
  ) async {
    await mount(t, catalog: false);
    final songs = List.generate(100, playbackTrack);
    await player.playQueue(songs, startIndex: 50);
    await t.pumpAndSettle();
    await openQueue(t);
    final current = queueRow(songs[50]);
    final position = t.widget<ListView>(queueList).controller!.position;
    await t.fling(queueList, const Offset(0, 120), 2400);
    await t.pump();
    expect(position.isScrollingNotifier.value, isTrue);
    final before = t.getRect(current);
    final viewport = t.getRect(queueList);
    expect(before.top, greaterThan(viewport.top));
    expect(before.bottom, lessThan(viewport.bottom));
    await t.tap(find.byTooltip('定位当前歌曲'));
    expect(position.isScrollingNotifier.value, isFalse);
    await t.pumpAndSettle();
    expect(t.getRect(current), before);
  });

  testWidgets('queue clamps the last song to the viewport at large text size', (
    t,
  ) async {
    await mount(t, scale: 2);
    final songs = List.generate(80, playbackTrack);
    await player.playQueue(songs, startIndex: songs.length - 1);
    await t.pumpAndSettle();
    await openQueue(t);
    final last = queueRow(songs.last);
    final bottom = t.getBottomLeft(queueList).dy;
    expect(t.getBottomLeft(last).dy, closeTo(bottom, .1));
    await t.drag(queueList, const Offset(0, 1000));
    await t.pumpAndSettle();
    expect(last.hitTestable(), findsNothing);
    await t.tap(find.byTooltip('定位当前歌曲'));
    await t.pumpAndSettle();
    expect(t.getBottomLeft(last).dy, closeTo(bottom, .1));
  });

  testWidgets(
    'queue locator requires a current song and handles the local first row',
    (t) async {
      await mount(t, catalog: false);
      await openQueue(t);
      final locate = find.widgetWithIcon(IconButton, Icons.my_location_rounded);
      expect(t.widget<IconButton>(locate).onPressed, isNull);
      player.append(tracks);
      await t.pumpAndSettle();
      expect(t.widget<IconButton>(locate).onPressed, isNull);
      expect(t.widget<ListTile>(queueRow(tracks.first)).selected, isFalse);
      await player.playLocal(playbackFile(1));
      player.append(List.generate(40, playbackTrack));
      await t.pumpAndSettle();
      final local = find.descendant(
        of: queueList,
        matching: find.byIcon(Icons.graphic_eq_rounded),
      );
      expect(local, findsOneWidget);
      await t.drag(queueList, const Offset(0, -1000));
      await t.pumpAndSettle();
      expect(local, findsNothing);
      await t.tap(locate);
      await t.pumpAndSettle();
      expect(local.hitTestable(), findsOneWidget);
      await t.tap(queueRow(playbackTrack(1)));
      await t.pumpAndSettle();
      expect(player.currentTrack?.mid, playbackTrack(1).mid);
    },
  );

  testWidgets(
    'detail transport is mode, previous, play, next, queue with no text tabs or dividers',
    (t) async {
      await mount(t);
      expect(find.byType(TabBar), findsNothing);
      expect(find.byType(Divider), findsNothing);
      for (final label in ['歌手', '封面', '歌词']) {
        expect(find.text(label), findsNothing);
      }
      final controls = [
        find.byKey(const Key('catalog-mode')),
        find.byTooltip('上一首'),
        find.byKey(const Key('catalog-toggle-play')),
        find.byTooltip('下一首'),
        find.byKey(const Key('catalog-open-queue')),
      ];
      final xs = controls.map((f) => t.getCenter(f).dx).toList();
      expect(xs, orderedEquals(xs.toList()..sort()));
      for (final next in ['单曲循环', '随机播放', '列表循环']) {
        await t.tap(controls.first);
        await t.pumpAndSettle();
        expect(find.byTooltip('播放模式：$next'), findsOneWidget);
      }
      await t.tap(controls.last);
      await t.pumpAndSettle();
      expect(find.text('播放队列 · ${tracks.length}'), findsOneWidget);
    },
  );
  testWidgets(
    'opens at the cover, swipes right to singers and left to lazily loaded lyrics',
    (t) async {
      await mount(t);
      expect(
        t.widget<TabBarView>(find.byType(TabBarView)).controller!.index,
        1,
      );
      expect(ids, isEmpty);
      await t.drag(
        find.byKey(const Key('play-detail-pages')),
        const Offset(360, 0),
      );
      await t.pumpAndSettle();
      expect(find.text('本曲歌手'), findsOneWidget);
      expect(ids, isEmpty);
      await tab(t, '封面');
      await t.drag(
        find.byKey(const Key('play-detail-pages')),
        const Offset(-360, 0),
      );
      await t.pumpAndSettle();
      expect(ids, ['songMid1']);
      expect(selected(t, 0), isTrue);
      engine.clock.add(const Duration(milliseconds: 1500));
      await t.pumpAndSettle();
      expect(selected(t, 1000), isTrue);
      await tab(t, '封面');
      await tab(t, '歌词');
      expect(ids, ['songMid1']);
      expect(engine.openCount, 1);
    },
  );
  testWidgets(
    'word highlighting follows the engine clock and translation layers can be toggled',
    (t) async {
      await mount(t);
      await tab(t, '歌词');
      KaraokeText words() => t.widget<KaraokeText>(find.byType(KaraokeText));
      double first() =>
          words().line.words.first.progressAt(words().clock.value);
      expect(first(), 0);
      engine.clock.add(const Duration(milliseconds: 250));
      await t.pump();
      await t.pump(const Duration(milliseconds: 120));
      expect(first(), closeTo(.5, .01));
      engine.clock.add(const Duration(milliseconds: 600));
      await t.pumpAndSettle();
      expect(first(), 1);
      expect(
        words().line.words.last.progressAt(words().clock.value),
        closeTo(.2, .01),
      );
      await engine.pause();
      engine.clock.add(const Duration(milliseconds: 125));
      await t.pump();
      await t.pump(const Duration(seconds: 2));
      expect(first(), closeTo(.25, .01));
      expect(find.text('Translation 0'), findsOneWidget);
      expect(find.text('Reading 0'), findsNothing);
      await t.tap(find.byKey(const Key('lyric-layers')));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(CheckedPopupMenuItem<bool>, '译文'));
      await t.pumpAndSettle();
      expect(find.text('Translation 0'), findsNothing);
      expect(lyricDisplay.translation, isFalse);
      // The same app choice also drives the reader when changed elsewhere.
      lyricDisplay.toggleTranslation();
      await t.pumpAndSettle();
      expect(find.text('Translation 0'), findsOneWidget);
      await t.tap(find.byKey(const Key('lyric-layers')));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(CheckedPopupMenuItem<bool>, '音译'));
      await t.pumpAndSettle();
      expect(find.text('Reading 0'), findsOneWidget);
      expectReadingPosition(t, find.byKey(const Key('active-lyric-words')));
      expect(ids, hasLength(1));
    },
  );
  testWidgets(
    'instrumental and unknown empty lyrics are separate static, non-retry states',
    (t) async {
      reply = (_, _) async => TimedLyrics.instrumental();
      await mount(t);
      await tab(t, '歌词');
      expect(find.text('纯音乐，无歌词'), findsOneWidget);
      expect(find.byType(KaraokeText), findsNothing);
      expect(find.text('重试'), findsNothing);
      await tab(t, '封面');
      await tab(t, '歌词');
      expect(ids, hasLength(1));
      reply = (_, _) async => TimedLyrics(const []);
      await player.select(1);
      await t.pumpAndSettle();
      expect(find.text('暂无歌词'), findsOneWidget);
      expect(find.text('纯音乐，无歌词'), findsNothing);
    },
  );
  testWidgets(
    'paused deep entry, manual browse, distant seek, idle return and exact tap',
    (t) async {
      await mount(t);
      await engine.pause();
      engine.clock.add(const Duration(seconds: 83));
      await t.pump();
      await tab(t, '歌词');
      await t.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('lyric-line-83000')).hitTestable(),
        findsOneWidget,
      );
      expect(selected(t, 83000), isTrue);
      expect(find.byKey(const ValueKey('lyric-line-0')), findsNothing);
      final view = find.byType(CustomScrollView);
      await t.drag(view, const Offset(0, -230));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('lyric-refocus')), findsNothing);
      expect(engine.seeks, isEmpty);
      engine.clock.add(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('lyric-line-2000')), findsNothing);
      await t.pump(const Duration(seconds: 3));
      await t.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('lyric-line-2000')).hitTestable(),
        findsOneWidget,
      );
      expectReadingPosition(t, find.byKey(const Key('active-lyric-words')));
      await t.drag(view, const Offset(0, -120));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('lyric-line-3000')));
      await t.pumpAndSettle();
      expect(engine.seeks, [const Duration(seconds: 3)]);
      expectReadingPosition(t, find.byKey(const Key('active-lyric-words')));
      expect(player.isPlaying, isFalse);
    },
  );
  testWidgets(
    'late track completion cannot replace new lyrics, or appear after disposal',
    (t) async {
      var first = Completer<TimedLyrics>(), second = Completer<TimedLyrics>();
      reply = (track, _) =>
          track == tracks.first ? first.future : second.future;
      await mount(t);
      await tab(t, '歌词');
      expect(ids, ['songMid1']);
      await player.next();
      await t.pump();
      expect(owners.first.cancelled, isTrue);
      expect(ids, ['songMid1', 'songMid2']);
      second.complete(sheet('second'));
      await t.pumpAndSettle();
      first.complete(sheet('stale'));
      await t.pumpAndSettle();
      expect(find.text('stale / 0', findRichText: true), findsNothing);
      expect(
        t.widget<KaraokeText>(find.byType(KaraokeText)).line.text,
        'second / 0',
      );
      first = Completer<TimedLyrics>();
      await player.previous();
      await t.pump();
      await t.pumpWidget(const SizedBox.shrink());
      expect(owners.last.cancelled, isTrue);
      first.complete(sheet('late'));
      await t.pump();
      expect(t.takeException(), isNull);
    },
  );
  testWidgets(
    'settings covering a pending lyric request suspends work until the route is current',
    (t) async {
      final pending = Completer<TimedLyrics>();
      reply = (_, _) => pending.future;
      await mount(t);
      await tab(t, '歌词');
      await t.tap(find.byKey(const Key('player-track-actions')));
      await t.pumpAndSettle();
      await t.tap(find.text('播放设置'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.text('SettingsFixture'), findsOneWidget);
      expect(owners.first.cancelled, isTrue);
      await player.next();
      await t.pump();
      expect(ids, ['songMid1']);
      reply = (t, _) async => sheet(t.mid);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(ids, ['songMid1', 'songMid2']);
      pending.complete(sheet('obsolete'));
      await t.pumpAndSettle();
      expect(find.text('obsolete / 0', findRichText: true), findsNothing);
    },
  );
  testWidgets(
    'background cancels immediately and resume loads only the committed song',
    (t) async {
      final pending = Completer<TimedLyrics>();
      reply = (_, _) => pending.future;
      await mount(t);
      await tab(t, '歌词');
      try {
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        expect(owners.single.cancelled, isTrue);
        await player.next();
        await t.pump();
        expect(ids, ['songMid1']);
        pending.complete(sheet('old'));
        reply = (q, _) async => sheet(q.mid);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await t.pumpAndSettle();
        expect(ids, ['songMid1', 'songMid2']);
        expect(find.text('old / 0', findRichText: true), findsNothing);
      } finally {
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
    },
  );
  testWidgets(
    'lyrics have a separate safe failure, retry and empty state that do not disturb audio',
    (t) async {
      reply = (_, _) async => throw StateError('private fixture');
      await mount(t);
      await tab(t, '歌词');
      expect(find.textContaining('private fixture'), findsNothing);
      expect(find.byKey(const Key('lyrics-retry')), findsOneWidget);
      expect(player.error, isNull);
      expect(player.isPlaying, isTrue);
      reply = (_, _) async => TimedLyrics([]);
      await t.tap(find.byKey(const Key('lyrics-retry')));
      await t.pumpAndSettle();
      expect(find.text('暂无歌词'), findsOneWidget);
      expect(engine.openCount, 1);
    },
  );
  testWidgets('local-only media never guesses a QQ lyric by title', (t) async {
    await mount(t, catalog: false);
    await tab(t, '歌词');
    expect(find.text('播放一首歌后，在这里看歌词'), findsOneWidget);
    await engine.openQueue([
      const AudioTrack(
        uri: 'file:///other.flac',
        title: 'Song 1',
        artist: 'Local artist',
      ),
    ]);
    await t.pumpAndSettle();
    expect(find.text('当前曲目没有关联的在线歌词'), findsOneWidget);
    expect(ids, isEmpty);
    await tab(t, '歌手');
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('credit-singer-Local artist')),
        matching: find.text('Local artist'),
      ),
      findsOneWidget,
    );
  });
  testWidgets(
    'sequential-only checked audio can follow lyrics but cannot seek through them',
    (t) async {
      source.reply = (track, q) async => ControlledOnlineStream(
        uri: Uri.parse('motif-controlled:fixture/song'),
        sourceId: 'qq',
        requestedQuality: q,
        owner: PcmCancellation(),
        input: _Sequential(),
      );
      await mount(t);
      await tab(t, '歌词');
      expect(
        t.widget<Slider>(find.byKey(const Key('catalog-seek'))).onChanged,
        isNull,
      );
      await t.tap(find.byKey(const ValueKey('lyric-line-1000')));
      await t.pump();
      expect(engine.seeks, isEmpty);
      expect(player.error, isNull);
    },
  );
  testWidgets(
    'paused lyric remains in view when the window reflows multi-line rows',
    (t) async {
      reply = (_, _) async => TimedLyrics([
        for (var i = 0; i < 80; i++)
          LyricLine(i * 1000, '$i · ${'一行需要随窗口宽度换行的歌词' * 4}'),
      ]);
      await mount(t, size: const Size(1060, 700));
      await tab(t, '歌词');
      for (var i = 1; i <= 12; i++) {
        engine.clock.add(Duration(seconds: i));
        await t.pumpAndSettle();
      }
      await engine.pause();
      await t.pump();
      t.view.physicalSize = const Size(320, 600);
      await t.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('lyric-line-12000')).hitTestable(),
        findsOneWidget,
      );
      expectReadingPosition(
        t,
        find.descendant(
          of: find.byKey(const ValueKey('lyric-line-12000')),
          matching: find.byType(Text),
        ),
      );
      expect(ids, hasLength(1));
      expect(engine.seeks, isEmpty);
    },
  );
  for (final size in [
    const Size(320, 568),
    const Size(720, 320),
    const Size(1280, 720),
  ]) {
    testWidgets(
      'three pages retain usable playback and lyric controls at $size',
      (t) async {
        await mount(t, size: size, scale: size.width == 320 ? 2 : 1);
        final pane = t.getRect(find.byKey(const Key('play-detail-pages')));
        for (final key in ['player-favorite', 'player-quality']) {
          final rect = t.getRect(find.byKey(Key(key)));
          expect(rect.top, greaterThanOrEqualTo(pane.top));
          expect(rect.bottom, lessThanOrEqualTo(pane.bottom));
        }
        await tab(t, '歌词');
        await t.pumpAndSettle();
        expect(
          find.byKey(const Key('catalog-toggle-play')).hitTestable(),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('lyric-line-0')).hitTestable(),
          findsOneWidget,
        );
        expect(t.takeException(), isNull);
      },
    );
  }
}
