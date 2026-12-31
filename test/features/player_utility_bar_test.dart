import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/audio/audio_engine.dart';
import 'package:motif/features/player/catalog_player_page.dart';
import 'package:motif/features/player/track_comments_sheet.dart';
import 'package:motif/library/domain/local_playback_matcher.dart';
import 'package:motif/lyrics/lyric_display_controller.dart';
import 'package:motif/lyrics/timed_lyrics.dart';
import 'package:motif/online/application/online_playback_controller.dart';
import 'package:motif/online/application/track_playback_resolver.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/online/qq/qq_track_comments.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';

import '../online/playback_fakes.dart';
import '../support/library_fixtures.dart';

class _Engine extends FakeAudioEngine {
  final equalizers = <List<double>>[];
  final preamps = <double>[];
  int failingPreamps = 0;

  @override
  Future<void> setEqualizer(List<double> gainsDb) async =>
      equalizers.add(List.of(gainsDb));
  @override
  Future<void> setPreamp(double gainDb) async {
    if (failingPreamps > 0) {
      failingPreamps--;
      throw StateError('refused');
    }
    preamps.add(gainDb);
  }
}

void main() {
  late _Engine engine;
  late OnlinePlaybackController playback;
  late List<QqTrack> downloads;
  late QqTrackCommentsLoader loader;
  final tracks = [
    for (var id = 1; id <= 3; id++)
      QqTrack(
        mid: 'track-$id',
        songId: id,
        title: 'Song $id',
        artists: const ['Artist'],
        album: 'Album',
        durationMs: 180000,
      ),
  ];

  Future<void> mount(
    WidgetTester t, {
    Size size = const Size(390, 844),
    double scale = 1,
    Brightness brightness = Brightness.light,
    bool local = false,
    bool empty = false,
    bool rejectComments = false,
    bool use24HourFormat = false,
    TargetPlatform platform = TargetPlatform.android,
  }) async {
    debugDefaultTargetPlatformOverride = platform;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = size;
    addTearDown(t.view.reset);
    engine = _Engine();
    downloads = [];
    final settings = OnlinePlaybackSettingsController(
      MemoryPlaybackPreferencesStore(),
    );
    await settings.initialize();
    playback = OnlinePlaybackController(
      engine: engine,
      settings: settings,
      resolver: TrackPlaybackResolver(
        sources: MusicSourceRegistry(qq: FakePlaybackSource('qq')),
        matchLocal: (_, _) async => LocalPlaybackResolution(
          status: LocalPlaybackStatus.noMatch,
          reason: LocalPlaybackReason.noCandidates,
          candidates: [],
        ),
        prepareLocal: (file) async => file,
      ),
      confirmLocal: (_, _) async => null,
    );
    if (local) {
      await engine.openQueue([
        const AudioTrack(uri: 'file:///local.flac', title: 'Local'),
      ]);
    } else if (!empty) {
      await playback.playQueue(tracks);
    }
    loader =
        (
          track, {
          int page = 1,
          QqTrackCommentSort sort = QqTrackCommentSort.latest,
          required cancellation,
        }) async {
          if (rejectComments) {
            throw const OnlineException(OnlineErrorKind.operationRejected);
          }
          return QqTrackCommentPage(
            comments: [
              QqTrackComment(
                id: track.mid,
                author: 'Listener',
                text: 'Comment for ${track.title}',
              ),
            ],
            total: track.songId == 1 ? 12043 : 1,
            page: page,
            hasMore: false,
          );
        };
    final lyrics = LyricDisplayController();
    await t.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(
            seedColor: Colors.teal,
            brightness: brightness,
          ),
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(scale),
            alwaysUse24HourFormat: use24HourFormat,
          ),
          child: child!,
        ),
        home: CatalogPlayerPage(
          playback: playback,
          lyricDisplay: lyrics,
          loadLyrics: (_, _) async => TimedLyrics.noLyrics(),
          loadComments: loader,
          onOpenSettings: () {},
          onDownload: downloads.add,
        ),
      ),
    );
    await t.pumpAndSettle();
    addTearDown(() async {
      await t.pumpWidget(const SizedBox.shrink());
      playback.dispose();
      lyrics.dispose();
      playback.resolver.sources.close();
      settings.dispose();
      await engine.dispose();
    });
  }

  const buttonKeys = [
    'player-sleep-timer',
    'player-audio-effects',
    'player-download',
    'player-comments',
    'player-track-actions',
  ];

  Future<void> openTimer(WidgetTester t) async {
    await t.tap(find.byKey(const Key('player-sleep-timer')));
    await t.pumpAndSettle();
  }

  Future<void> selectTimerOption(WidgetTester t, String label) async {
    await t.ensureVisible(find.text(label));
    await t.pumpAndSettle();
    await t.tap(find.text(label));
    await t.pumpAndSettle();
  }

  const shareChannel = MethodChannel('motif/song_share');
  List<MethodCall> captureShares(
    WidgetTester t, {
    Future<void> Function()? reply,
  }) {
    final calls = <MethodCall>[];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(shareChannel, (
      call,
    ) async {
      calls.add(call);
      await reply?.call();
      return null;
    });
    addTearDown(
      () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        shareChannel,
        null,
      ),
    );
    return calls;
  }

  testWidgets('header shares a song snapshot, then follows the next song', (
    t,
  ) async {
    final pending = Completer<void>();
    var first = true;
    final calls = captureShares(
      t,
      reply: () async {
        if (!first) return;
        first = false;
        return pending.future;
      },
    );
    await mount(t);
    expect(find.byTooltip('设置'), findsNothing);
    await t.tap(find.byTooltip('分享歌曲'));
    await t.pump();
    expect(
      t
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.share_outlined),
          )
          .onPressed,
      isNull,
    );
    await playback.next();
    await t.pumpAndSettle();
    expect(calls, hasLength(1));
    expect(calls.single.method, 'share');
    expect(calls.single.arguments, {
      'text': 'Song 1 - Artist\nhttps://y.qq.com/n/yqq/song/track-1.html',
      'title': '将「Song 1」分享到…',
      'subject': '歌曲分享',
    });
    pending.complete();
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await t.tap(find.byTooltip('分享歌曲'));
    await t.pumpAndSettle();
    expect(
      calls.last.arguments['text'],
      'Song 2 - Artist\nhttps://y.qq.com/n/yqq/song/track-2.html',
    );
  });

  testWidgets('local sharing contains only metadata', (t) async {
    final calls = captureShares(t);
    await mount(t, local: true);
    await t.tap(find.byTooltip('分享歌曲'));
    await t.pumpAndSettle();
    expect(calls.single.arguments['text'], 'Local');
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    testWidgets('sharing is disabled without a song on $platform', (t) async {
      final calls = captureShares(t);
      await mount(t, empty: true, platform: platform);
      expect(
        t
            .widget<IconButton>(
              find.widgetWithIcon(IconButton, Icons.share_outlined),
            )
            .onPressed,
        isNull,
      );
      expect(calls, isEmpty);
    });
  }

  testWidgets('narrow header offers sharing at large text scale', (t) async {
    final calls = captureShares(t);
    await mount(t, size: const Size(320, 568), scale: 2);
    await t.tap(find.byTooltip('更多操作'));
    await t.pumpAndSettle();
    expect(find.text('设置'), findsNothing);
    await t.tap(find.text('分享歌曲'));
    await t.pumpAndSettle();
    expect(calls.single.arguments['text'], contains('track-1.html'));
    expect(t.takeException(), isNull);
  });

  for (final linkOnly in [true, false]) {
    testWidgets(
      'failed system sharing can copy ${linkOnly ? 'link' : 'caption'}',
      (t) async {
        captureShares(
          t,
          reply: () async => throw PlatformException(code: 'failed'),
        );
        String? copied;
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              copied = call.arguments['text'] as String;
            }
            return null;
          },
        );
        addTearDown(
          () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        await mount(t);
        await t.tap(find.byTooltip('分享歌曲'));
        await t.pumpAndSettle();
        await playback.next();
        await t.pumpAndSettle();
        await t.tap(find.text(linkOnly ? '复制链接' : '复制文案'));
        await t.pumpAndSettle();
        expect(
          copied,
          linkOnly
              ? 'https://y.qq.com/n/yqq/song/track-1.html'
              : 'Song 1 - Artist\nhttps://y.qq.com/n/yqq/song/track-1.html',
        );
        expect(find.byType(AlertDialog), findsNothing);
        expect(t.takeException(), isNull);
      },
    );
  }

  for (final linkOnly in [true, false]) {
    testWidgets(
      'Windows sharing copies ${linkOnly ? 'link' : 'caption'} from a snapshot',
      (t) async {
        final calls = captureShares(t);
        String? copied;
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              copied = call.arguments['text'] as String;
            }
            return null;
          },
        );
        addTearDown(
          () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        await mount(
          t,
          platform: TargetPlatform.windows,
          size: const Size(1280, 720),
        );
        await t.tap(find.byTooltip('分享歌曲'));
        await t.pumpAndSettle();
        expect(find.text('复制歌曲信息，分享给朋友。'), findsOneWidget);
        expect(find.text('暂时无法打开系统分享，可复制下方文案。'), findsNothing);
        expect(
          t
              .widget<IconButton>(
                find.widgetWithIcon(IconButton, Icons.share_outlined),
              )
              .onPressed,
          isNull,
        );
        await playback.next();
        await t.pumpAndSettle();
        await t.tap(find.text(linkOnly ? '复制链接' : '复制文案'));
        await t.pumpAndSettle();
        expect(
          copied,
          linkOnly
              ? 'https://y.qq.com/n/yqq/song/track-1.html'
              : 'Song 1 - Artist\nhttps://y.qq.com/n/yqq/song/track-1.html',
        );
        expect(calls, isEmpty);
        expect(find.byType(AlertDialog), findsNothing);
        expect(
          t
              .widget<IconButton>(
                find.widgetWithIcon(IconButton, Icons.share_outlined),
              )
              .onPressed,
          isNotNull,
        );
        await t.tap(find.byTooltip('分享歌曲'));
        await t.pumpAndSettle();
        expect(
          t.widget<SelectableText>(find.byType(SelectableText)).data,
          'Song 2 - Artist\nhttps://y.qq.com/n/yqq/song/track-2.html',
        );
        expect(calls, isEmpty);
        expect(t.takeException(), isNull);
      },
    );
  }

  testWidgets('Windows local sharing offers only metadata at narrow width', (
    t,
  ) async {
    final calls = captureShares(t);
    String? copied;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = call.arguments['text'] as String;
        }
        return null;
      },
    );
    addTearDown(
      () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await mount(
      t,
      local: true,
      platform: TargetPlatform.windows,
      size: const Size(320, 568),
      scale: 2,
    );
    await t.tap(find.byTooltip('更多操作'));
    await t.pumpAndSettle();
    await t.tap(find.text('分享歌曲'));
    await t.pumpAndSettle();
    expect(find.text('复制链接'), findsNothing);
    expect(t.widget<SelectableText>(find.byType(SelectableText)).data, 'Local');
    await t.tap(find.text('复制文案'));
    await t.pumpAndSettle();
    expect(copied, 'Local');
    expect(calls, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('Windows clipboard failure keeps selectable sharing text', (
    t,
  ) async {
    final calls = captureShares(t);
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          throw PlatformException(code: 'clipboard_unavailable');
        }
        return null;
      },
    );
    addTearDown(
      () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await mount(t, platform: TargetPlatform.windows);
    await t.tap(find.byTooltip('分享歌曲'));
    await t.pumpAndSettle();
    await t.tap(find.text('复制链接'));
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(
      t.widget<SelectableText>(find.byType(SelectableText)).data,
      'Song 1 - Artist\nhttps://y.qq.com/n/yqq/song/track-1.html',
    );
    expect(find.text('复制失败，请手动选择文案复制。'), findsOneWidget);
    expect(calls, isEmpty);
    expect(t.takeException(), isNull);
    await t.tap(find.text('关闭'));
    await t.pumpAndSettle();
    expect(
      t
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.share_outlined),
          )
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('missing Android share channel still offers copying', (t) async {
    captureShares(t, reply: () async => throw MissingPluginException());
    await mount(t);
    await t.tap(find.byTooltip('分享歌曲'));
    await t.pumpAndSettle();
    expect(find.text('暂时无法打开系统分享，可复制下方文案。'), findsOneWidget);
    expect(find.text('复制链接'), findsOneWidget);
    expect(find.text('复制文案'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  for (final brightness in Brightness.values) {
    for (final size in [
      const Size(320, 568),
      const Size(720, 320),
      const Size(1280, 720),
    ]) {
      testWidgets(
        'five equal slots above seek and usable transport at $size / $brightness',
        (t) async {
          await mount(
            t,
            size: size,
            scale: size.width == 320 ? 2 : 1,
            brightness: brightness,
          );
          final centers = [
            for (final key in buttonKeys) t.getCenter(find.byKey(Key(key))),
          ];
          for (var i = 1; i < centers.length; i++) {
            expect(centers[i].dy, closeTo(centers.first.dy, .01));
            expect(
              centers[i].dx - centers[i - 1].dx,
              closeTo(centers[1].dx - centers[0].dx, .01),
            );
          }
          expect(
            t.getRect(find.byKey(const Key('player-utility-bar'))).bottom,
            lessThanOrEqualTo(
              t.getRect(find.byKey(const Key('catalog-seek'))).top,
            ),
          );
          for (final key in [
            ...buttonKeys,
            'catalog-toggle-play',
            'catalog-mode',
            'catalog-open-queue',
          ]) {
            expect(find.byKey(Key(key)).hitTestable(), findsOneWidget);
          }
          expect(find.text('1.2万'), findsOneWidget);
          expect(t.takeException(), isNull);
        },
      );
    }
  }

  testWidgets(
    'timer only offers duration and clock, then waits for the playing song',
    (t) async {
      await mount(t);
      await openTimer(t);
      expect(find.text('定时已关闭'), findsOneWidget);
      expect(find.text('关闭定时'), findsNothing);
      for (final minutes in [10, 20, 30, 60, 90, 120]) {
        expect(find.text('$minutes 分钟后'), findsNothing);
      }
      expect(find.text('时钟时间'), findsOneWidget);
      final toggle = find.byKey(const Key('sleep-timer-finish-track'));
      expect(t.widget<SwitchListTile>(toggle).value, isFalse);
      await selectTimerOption(t, '播完当前歌曲');
      expect(playback.sleepTimer.isActive, isFalse);
      expect(t.widget<SwitchListTile>(toggle).value, isTrue);
      await selectTimerOption(t, '自定义时长');
      await t.enterText(find.byKey(const Key('sleep-timer-minutes')), '10');
      await t.tap(find.widgetWithText(FilledButton, '确定'));
      await t.pumpAndSettle();
      expect(find.text('on'), findsOneWidget);
      await openTimer(t);
      expect(t.widget<SwitchListTile>(toggle).value, isTrue);
      expect(
        t
            .widget<ListTile>(
              find.byKey(const Key('sleep-timer-custom-duration')),
            )
            .selected,
        isTrue,
      );
      final deadline = playback.sleepTimer.deadline;
      await selectTimerOption(t, '播完当前歌曲');
      expect(playback.sleepTimer.deadline, deadline);
      expect(find.textContaining('暂停播放'), findsOneWidget);
      await selectTimerOption(t, '播完当前歌曲');
      expect(playback.sleepTimer.deadline, deadline);
      await t.pump(const Duration(minutes: 10));
      await t.pumpAndSettle();
      expect(find.text('已到点，当前歌曲播完后暂停'), findsOneWidget);
      expect(find.text('待停'), findsOneWidget);
      expect(playback.isPlaying, isTrue);
      expect(engine.pauseCount, 0);
      engine.completeTrack();
      await t.pumpAndSettle();
      expect(find.text('定时已关闭'), findsOneWidget);
      expect(playback.isPlaying, isFalse);
      expect(engine.pauseCount, 1);
      expect(find.text('off'), findsNWidgets(2));
    },
  );

  testWidgets('custom minutes validate, cancel and replace an existing timer', (
    t,
  ) async {
    await mount(t);
    playback.sleepTimer.start(const Duration(minutes: 10));
    final original = playback.sleepTimer.deadline;
    await openTimer(t);
    await selectTimerOption(t, '自定义时长');
    for (final invalid in ['', '0', '-1', '1.5', 'abc', '0x10', '1441']) {
      await t.enterText(find.byKey(const Key('sleep-timer-minutes')), invalid);
      await t.tap(find.widgetWithText(FilledButton, '确定'));
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(playback.sleepTimer.deadline, original);
    }
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(playback.sleepTimer.deadline, original);
    await selectTimerOption(t, '自定义时长');
    await t.enterText(find.byKey(const Key('sleep-timer-minutes')), '37');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byKey(const Key('sleep-timer-status')), findsNothing);
    expect(find.text('on'), findsOneWidget);
    await t.pump(const Duration(minutes: 10));
    expect(engine.pauseCount, 0);
    await t.pump(const Duration(minutes: 27));
    await t.pumpAndSettle();
    expect(engine.pauseCount, 1);
    expect(playback.isPlaying, isFalse);
    expect(find.text('off'), findsNWidgets(2));
  });

  for (final minutes in [1, 1440]) {
    testWidgets('custom duration accepts boundary $minutes minutes', (t) async {
      await mount(t);
      await openTimer(t);
      await selectTimerOption(t, '自定义时长');
      await t.enterText(
        find.byKey(const Key('sleep-timer-minutes')),
        '$minutes',
      );
      await t.tap(find.widgetWithText(FilledButton, '确定'));
      await t.pumpAndSettle();
      expect(playback.sleepTimer.isActive, isTrue);
      await t.pump(Duration(minutes: minutes));
      await t.pumpAndSettle();
      expect(engine.pauseCount, 1);
      expect(playback.sleepTimer.isActive, isFalse);
    });
  }

  testWidgets('clock picker selects next midnight and keeps badge in sync', (
    t,
  ) async {
    await mount(t, use24HourFormat: true);
    playback.sleepTimer.start(const Duration(minutes: 37));
    final original = playback.sleepTimer.deadline!;
    await openTimer(t);
    await selectTimerOption(t, '时钟时间');
    expect(
      t.widget<TimePickerDialog>(find.byType(TimePickerDialog)).initialTime,
      TimeOfDay.fromDateTime(original),
    );
    await t.tap(find.byIcon(Icons.keyboard_outlined));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextFormField).at(0), '00');
    await t.enterText(find.byType(TextFormField).at(1), '00');
    await t.tap(find.text('确定'));
    await t.pumpAndSettle();
    final now = DateTime.now();
    final midnight = DateTime(now.year, now.month, now.day + 1);
    expect(playback.sleepTimer.deadline, midnight);
    expect(find.text('on'), findsOneWidget);
    await openTimer(t);
    expect(
      t
          .widget<ListTile>(find.byKey(const Key('sleep-timer-clock-time')))
          .selected,
      isTrue,
    );
    expect(
      t.widget<Text>(find.byKey(const Key('sleep-timer-status'))).data,
      contains('明天 00:00'),
    );
    await selectTimerOption(t, '时钟时间');
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(playback.sleepTimer.deadline, midnight);
    Navigator.of(t.element(find.text('定时停止播放'))).pop();
    await t.pumpAndSettle();
    final remaining = midnight.difference(DateTime.now());
    await t.pump(remaining + const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(engine.pauseCount, 1);
    expect(playback.isPlaying, isFalse);
    expect(find.text('off'), findsNWidgets(2));
  });

  for (final size in [const Size(320, 568), const Size(720, 320)]) {
    testWidgets('custom timer remains usable and can be cancelled at $size', (
      t,
    ) async {
      await mount(t, size: size, scale: size.width == 320 ? 2 : 1);
      await openTimer(t);
      await selectTimerOption(t, '自定义时长');
      await t.enterText(find.byKey(const Key('sleep-timer-minutes')), '25');
      await t.tap(find.widgetWithText(FilledButton, '确定'));
      await t.pumpAndSettle();
      expect(find.text('on'), findsOneWidget);
      await openTimer(t);
      await selectTimerOption(t, '关闭定时');
      expect(playback.sleepTimer.isActive, isFalse);
      expect(find.text('off'), findsNWidgets(2));
      await t.pump(const Duration(minutes: 25));
      expect(engine.pauseCount, 0);
      expect(t.takeException(), isNull);
    });
  }

  Future<void> openEffects(WidgetTester t) async {
    await t.tap(find.byKey(const Key('player-audio-effects')));
    await t.pumpAndSettle();
  }

  Future<void> tapEffect(WidgetTester t, Finder target) async {
    await t.ensureVisible(target);
    await t.pumpAndSettle();
    await t.tap(target);
    await t.pumpAndSettle();
  }

  void expectEffect(WidgetTester t, String status, {String? selected}) {
    final label = t.widget<Text>(
      find.byKey(const Key('player-effects-status')),
    );
    expect(label.data, status);
    final chips = t.widgetList<ChoiceChip>(find.byType(ChoiceChip));
    expect(
      chips.where((chip) => chip.selected),
      hasLength(selected == null ? 0 : 1),
    );
    if (selected != null) {
      expect(
        t
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, selected))
            .selected,
        isTrue,
      );
    }
  }

  testWidgets('effects preset and bypass remain synchronized after reopening', (
    t,
  ) async {
    await mount(t);
    await openEffects(t);
    expectEffect(t, '音效已关闭');
    expect(find.byType(ChoiceChip), findsNWidgets(4));
    expect(find.byKey(const Key('player-effects-preamp')), findsNothing);
    await tapEffect(t, find.widgetWithText(ChoiceChip, '低音'));
    expectEffect(t, '当前生效 · 低音', selected: '低音');
    expect(engine.equalizers.last.first, 4);
    expect(engine.preamps.last, -4);
    final sheetContext = t.element(find.text('音效设置'));
    Navigator.of(sheetContext).pop();
    await t.pumpAndSettle();
    expect(find.text('低音'), findsOneWidget);
    expect(find.byTooltip('音效：低音'), findsOneWidget);
    await openEffects(t);
    expectEffect(t, '当前生效 · 低音', selected: '低音');
    expect(
      t
          .widget<SwitchListTile>(
            find.byKey(const Key('player-effects-enabled')),
          )
          .value,
      isTrue,
    );
    await t.tap(find.byKey(const Key('player-effects-enabled')));
    await t.pumpAndSettle();
    expectEffect(t, '音效已关闭');
    expect(engine.equalizers.last.every((gain) => gain == 0), isTrue);
    expect(engine.preamps.last, 0);
    await tapEffect(t, find.byKey(const Key('player-effects-enabled')));
    expectEffect(t, '当前生效 · 低音', selected: '低音');
    expect(engine.preamps.last, -4);
  });

  testWidgets(
    'EQ and preamp show custom settings, external changes and reset',
    (t) async {
      await mount(t);
      await openEffects(t);
      await tapEffect(t, find.widgetWithText(ChoiceChip, '低音'));
      await tapEffect(t, find.text('10 段均衡器'));
      final preamp = find.byKey(const Key('player-effects-preamp'));
      final bass = find.byKey(const Key('player-effects-band-0'));
      for (var index = 0; index < 10; index++) {
        final slider = t.widget<Slider>(
          find.byKey(Key('player-effects-band-$index')),
        );
        expect([slider.min, slider.max, slider.divisions], [-12, 12, 48]);
      }
      await tapEffect(t, preamp);
      expect(engine.preamps.last, 0);
      expect(engine.equalizers.last.first, 4);
      expectEffect(t, '当前生效 · 自定义');
      await playback.audioEffects.apply(preampDb: -4);
      await t.pumpAndSettle();
      expect(t.widget<Slider>(preamp).value, -4);
      expectEffect(t, '当前生效 · 低音', selected: '低音');
      await tapEffect(t, bass);
      expect(engine.equalizers.last.first, 0);
      expect(engine.equalizers.last[1], 4);
      expect(engine.preamps.last, -4);
      expectEffect(t, '当前生效 · 自定义');
      Navigator.of(t.element(find.text('音效设置'))).pop();
      await t.pumpAndSettle();
      expect(find.text('自定义'), findsOneWidget);
      await openEffects(t);
      expectEffect(t, '当前生效 · 自定义');
      await tapEffect(t, find.text('重置并关闭'));
      expectEffect(t, '音效已关闭');
      expect(playback.audioEffects.gainsDb, List<double>.filled(10, 0));
      expect(playback.audioEffects.preampDb, 0);
      await tapEffect(t, find.byKey(const Key('player-effects-enabled')));
      expectEffect(t, '当前生效 · 平直', selected: '平直');
    },
  );

  testWidgets(
    'editing a bypassed EQ enables it and a failed edit restores the slider',
    (t) async {
      await mount(t);
      await openEffects(t);
      await tapEffect(t, find.text('10 段均衡器'));
      final band = find.byKey(const Key('player-effects-band-0'));
      await t.drag(band, const Offset(45, 0));
      await t.pumpAndSettle();
      final gain = engine.equalizers.last.first;
      expect(gain, greaterThan(0));
      expectEffect(t, '当前生效 · 自定义');
      engine.failingPreamps = 1;
      await tapEffect(t, band);
      expect(engine.equalizers.last.first, gain);
      expect(t.widget<Slider>(band).value, gain);
      expectEffect(t, '当前生效 · 自定义');
      expect(find.textContaining('已恢复'), findsOneWidget);
    },
  );

  testWidgets(
    'only accepted presets are selected through failures and recovery',
    (t) async {
      await mount(t);
      await openEffects(t);
      await tapEffect(t, find.widgetWithText(ChoiceChip, '人声'));
      engine.failingPreamps = 1;
      await tapEffect(t, find.widgetWithText(ChoiceChip, '明亮'));
      expectEffect(t, '当前生效 · 人声', selected: '人声');
      expect(find.textContaining('已恢复'), findsOneWidget);
      engine.failingPreamps = 2;
      await tapEffect(t, find.widgetWithText(ChoiceChip, '明亮'));
      expectEffect(t, '音效状态未确认');
      expect(find.text('?'), findsOneWidget);
      expect(find.textContaining('无法确认'), findsOneWidget);
      await tapEffect(t, find.text('关闭音效'));
      expectEffect(t, '音效已关闭');
      expect(find.byKey(const Key('player-effects-error')), findsNothing);
    },
  );

  for (final size in [
    const Size(320, 568),
    const Size(720, 320),
    const Size(1280, 720),
  ]) {
    testWidgets('effects controls and status remain accessible at $size', (
      t,
    ) async {
      await mount(
        t,
        size: size,
        scale: size.width == 320 ? 2 : 1,
        brightness: Brightness.dark,
      );
      await openEffects(t);
      await tapEffect(t, find.widgetWithText(ChoiceChip, '明亮'));
      expectEffect(t, '当前生效 · 明亮', selected: '明亮');
      await tapEffect(t, find.text('10 段均衡器'));
      await tapEffect(t, find.byKey(const Key('player-effects-band-9')));
      expectEffect(t, '当前生效 · 自定义');
      expect(
        find.byKey(const Key('player-effects-status')).hitTestable(),
        findsOneWidget,
      );
      await tapEffect(t, find.text('重置并关闭'));
      expectEffect(t, '音效已关闭');
      expect(t.takeException(), isNull);
    });
  }

  testWidgets(
    'download follows the current track; menu captures the opened song',
    (t) async {
      await mount(t);
      await t.tap(find.byKey(const Key('player-download')));
      await playback.next();
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('player-download')));
      expect(downloads, [tracks[0], tracks[1]]);
      await t.tap(find.byKey(const Key('player-track-actions')));
      await t.pumpAndSettle();
      await playback.next();
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(PopupMenuItem<VoidCallback>, '下载'));
      await t.pumpAndSettle();
      expect(downloads.last, tracks[1]);
    },
  );

  testWidgets('comments count and open sheet follow the live song', (t) async {
    await mount(t);
    await t.tap(find.byKey(const Key('player-comments')));
    await t.pumpAndSettle();
    expect(find.byType(TrackCommentsSheet), findsOneWidget);
    expect(find.text('Comment for Song 1'), findsOneWidget);
    await playback.next();
    await t.pumpAndSettle();
    expect(find.text('Comment for Song 1'), findsNothing);
    expect(find.text('Comment for Song 2'), findsOneWidget);
  });

  testWidgets(
    'comment failure is explicit and never pretends to have zero comments',
    (t) async {
      await mount(t, rejectComments: true);
      expect(find.text('—'), findsOneWidget);
      await t.tap(find.byKey(const Key('player-comments')));
      await t.pumpAndSettle();
      expect(find.textContaining('评论接口暂不可用'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
    },
  );

  testWidgets(
    'local media keeps utilities and explains unavailable online actions',
    (t) async {
      await mount(t, local: true);
      expect(
        t
            .widget<IconButton>(find.byKey(const Key('player-download')))
            .onPressed,
        isNull,
      );
      expect(
        t
            .widget<IconButton>(find.byKey(const Key('player-comments')))
            .onPressed,
        isNull,
      );
      expect(find.byTooltip('当前歌曲暂无可用的在线评论接口'), findsOneWidget);
      expect(
        find.byKey(const Key('player-sleep-timer')).hitTestable(),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('player-audio-effects')).hitTestable(),
        findsOneWidget,
      );
    },
  );
}
