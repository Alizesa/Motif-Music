import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/settings/online_playback_preferences.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';

import 'playback_fakes.dart';

void main() {
  test(
    'all preference versions remember position by default and preserve opt-out',
    () {
      for (final version in [1, 2, 3]) {
        final old = OnlinePlaybackPreferences.fromJson({
          'version': version,
          'quality': 'high',
          'preferredSourceId': 'qq',
          if (version == 2) 'scriptOrder': ['backup'],
          if (version == 3) 'fallbackOrder': ['backup'],
        });
        expect(old.rememberPosition, isTrue);
        final saved = old
            .copyWith(rememberPosition: false)
            .copyWith(mode: PlaybackMode.shuffle);
        final reopened = OnlinePlaybackPreferences.fromJson(saved.toJson());
        expect(reopened.rememberPosition, isFalse);
        expect(reopened.mode, PlaybackMode.shuffle);
        expect(reopened.copyWith(fallbackOrder: []).rememberPosition, isFalse);
      }
    },
  );

  test('disk cache defaults to 1 GiB; explicit capacities including zero survive edits and restart', () {
    const defaults = OnlinePlaybackPreferences();
    expect(defaults.preloadCacheBytes, 1024 * 1024 * 1024);
    for (final capacity in [0, 16, 32, 64, 1024]) {
      final saved = defaults
          .copyWith(preloadCacheMiB: capacity)
          .copyWith(quality: OnlineQuality.high, fallbackOrder: ['backup']);
      final restored = OnlinePlaybackPreferences.fromJson(saved.toJson());
      expect(restored.preloadCacheMiB, capacity);
      expect(restored.selectedBackups, ['backup']);
    }
    for (final invalid in [null, -1, '1024', 4096]) {
      expect(
        OnlinePlaybackPreferences.fromJson({
          ...defaults.toJson(),
          'preloadCacheMiB': invalid,
        }).preloadCacheBytes,
        0,
      );
    }
  });

  test('preload defaults on for new and old preferences; explicit off survives edits', () {
    expect(const OnlinePlaybackPreferences().preloadNext, isTrue);
    for (final version in [1, 2, 3]) {
      final old = OnlinePlaybackPreferences.fromJson({
        'version': version,
        'quality': 'high',
        'preferredSourceId': 'A',
        if (version == 2) 'scriptOrder': ['B'],
        if (version == 3) 'fallbackOrder': ['B'],
      });
      expect(old.preloadNext, isTrue);
      expect(old.preloadCacheMiB, 1024);
      final off = old
          .copyWith(preloadNext: false)
          .copyWith(quality: OnlineQuality.lossless);
      final again = OnlinePlaybackPreferences.fromJson(off.toJson());
      expect(again.preloadNext, isFalse);
      expect(again.preferredSourceId, 'A');
      expect(again.selectedBackups, old.selectedBackups);
      expect(
        OnlinePlaybackPreferences.fromJson(
          again.copyWith(preloadNext: true).toJson(),
        ).preloadNext,
        isTrue,
      );
    }
  });

  test('old single-source preferences never enroll other scripts; an ordered list survives restart', () {
    final legacy = OnlinePlaybackPreferences.fromJson({
      'version': 1,
      'quality': 'high',
      'preferredSourceId': 'A',
      'fallbackSourceId': 'B',
    });
    expect(legacy.scriptOrder, isEmpty);
    expect(legacy.preferredSourceId, 'A');
    expect(legacy.fallbackSourceId, 'B');
    final list = ['B', 'A', 'B'];
    final selected = legacy.copyWith(scriptOrder: list);
    list.clear();
    final again = OnlinePlaybackPreferences.fromJson(selected.toJson());
    expect(again.scriptOrder, ['B', 'A']);
    expect(again.quality, OnlineQuality.high);
    expect(
      OnlinePlaybackPreferences.fromJson(
        again.copyWith(scriptOrder: []).toJson(),
      ).scriptOrder,
      isEmpty,
    );
    for (final bad in [
      null,
      [''],
      [42],
      List.filled(13, 'A'),
    ]) {
      expect(
        () => OnlinePlaybackPreferences.fromJson({
          ...again.toJson(),
          'scriptOrder': bad,
        }),
        throwsFormatException,
      );
    }
  });

  test('one source editor projects the active legacy route without activating a download-only list', () {
    OnlinePlaybackPreferences old(String primary, List<String> scripts) =>
        OnlinePlaybackPreferences.fromJson({
          'version': 2,
          'preferredSourceId': primary,
          'fallbackSourceId': 'Q',
          'quality': 'high',
          'scriptOrder': scripts,
        });
    final single = old('A', ['X', 'Y']);
    expect(single.selectedPrimary, 'A');
    expect(single.selectedBackups, ['Q']);
    expect(single.copyWith(quality: OnlineQuality.standard).downloadOrder, [
      'X',
      'Y',
    ]);
    final ordered = old('lx:ordered', ['B', 'A', 'C']);
    expect(ordered.selectedPrimary, 'B');
    expect(ordered.selectedBackups, ['A', 'C']);
    final empty = old('lx:ordered', []);
    expect(empty.selectedPrimary, isNull);
    expect(empty.selectedBackups, isEmpty);
    expect(() => empty.copyWith(fallbackOrder: ['A']), throwsArgumentError);
    expect(ordered.copyWith(fallbackOrder: ['A', 'C']).preferredSourceId, 'B');
    final edited = ordered.copyWith(
      preferredSourceId: 'C',
      fallbackOrder: ['A', 'C', 'qq', 'A', 'B'],
    );
    final again = OnlinePlaybackPreferences.fromJson(
      edited.copyWith(quality: OnlineQuality.lossless).toJson(),
    );
    expect(again.toJson()['version'], 3);
    expect(again.selectedPrimary, 'C');
    expect(again.fallbackOrder, ['A', 'qq', 'B']);
    expect(again.downloadOrder, ['C', 'A', 'B']);
    expect(again.quality, OnlineQuality.lossless);
    expect(again.copyWith(fallbackOrder: []).selectedBackups, isEmpty);
    for (final bad in [
      null,
      'A',
      [''],
      [32],
      ['lx:ordered'],
      List.filled(33, 'x'),
    ]) {
      expect(
        () => OnlinePlaybackPreferences.fromJson({
          ...again.toJson(),
          'fallbackOrder': bad,
        }),
        throwsFormatException,
      );
    }
  });

  test('failed preference loading can be retried', () async {
    final store = MemoryPlaybackPreferencesStore()
      ..loadError = StateError('read failed');
    final settings = OnlinePlaybackSettingsController(store);
    addTearDown(settings.dispose);
    await settings.initialize();
    expect(settings.isReady, isFalse);
    expect(settings.isLoading, isFalse);
    store.loadError = null;
    await settings.initialize();
    expect(settings.isReady, isTrue);
    expect(settings.error, isNull);
  });

  test('failed save keeps the previously persisted selection', () async {
    final store = MemoryPlaybackPreferencesStore();
    final settings = OnlinePlaybackSettingsController(store);
    addTearDown(settings.dispose);
    await settings.initialize();
    store.saveError = StateError('write failed');
    expect(
      await settings.save(
        const OnlinePlaybackPreferences(quality: OnlineQuality.high),
      ),
      isFalse,
    );
    expect(settings.value.quality, OnlineQuality.standard);
    expect(settings.error, isNotNull);
  });

  test(
    'pending saves serialize user choices and do not publish early',
    () async {
      final pending = Completer<void>();
      final store = MemoryPlaybackPreferencesStore()..saveWait = pending.future;
      final settings = OnlinePlaybackSettingsController(store);
      addTearDown(settings.dispose);
      await settings.initialize();
      final saving = settings.save(
        const OnlinePlaybackPreferences(quality: OnlineQuality.high),
      );
      expect(settings.value.quality, OnlineQuality.standard);
      expect(
        await settings.save(
          const OnlinePlaybackPreferences(quality: OnlineQuality.lossless),
        ),
        isFalse,
      );
      expect(store.saves, 1);
      pending.complete();
      expect(await saving, isTrue);
      expect(settings.value.quality, OnlineQuality.high);
    },
  );

  test('a save finishing after disposal does not publish new state', () async {
    final pending = Completer<void>();
    final store = MemoryPlaybackPreferencesStore()..saveWait = pending.future;
    final settings = OnlinePlaybackSettingsController(store);
    await settings.initialize();
    var changes = 0;
    settings.addListener(() => changes++);
    final saving = settings.save(
      const OnlinePlaybackPreferences(quality: OnlineQuality.high),
    );
    final beforeDispose = changes;
    settings.dispose();
    pending.complete();
    expect(await saving, isFalse);
    expect(changes, beforeDispose);
  });
}
