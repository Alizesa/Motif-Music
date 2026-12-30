import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;

import '../../audio/controlled_pcm.dart';
import '../../online/application/online_playback_controller.dart';
import '../../online/qq/qq_track.dart';
import '../timed_lyrics.dart';
import '../lyric_display_controller.dart';
import 'desktop_lyric_host.dart';
import 'desktop_lyric_layout.dart';
import 'desktop_lyric_settings.dart';

/// Independent of the detail route and its foreground-only lyric reader. Both
/// use the same cancellable QQ cache, but neither owns the other's request.
final class DesktopLyricController extends ChangeNotifier {
  DesktopLyricController({
    required this.playback,
    required this.lyricDisplay,
    required this.load,
    required this.store,
    required this.host,
  }) {
    lyricDisplay.addListener(_translationChanged);
  }
  final LyricDisplayController lyricDisplay;
  final OnlinePlaybackController playback;
  final Future<TimedLyrics> Function(QqTrack, PcmCancellation) load;
  final DesktopLyricStore store;
  final DesktopLyricHost host;
  DesktopLyricSettings _settings = const DesktopLyricSettings();
  DesktopLyricSettings get value => _settings;
  bool _closed = false, _busy = false, _ready = false, _attached = false;
  bool get busy => _busy;
  bool get ready => _ready;
  String? _message;
  String? get message => _message;
  static const _denied = '未获得悬浮窗权限。请在系统设置中允许 Motif 显示在其他应用的上层。';
  int _permissionEpoch = 0;
  late Future<void> _writes = Future<void>.value();
  Future<void> _persist(DesktopLyricSettings settings) {
    // An automatic permission revocation must not race a user preference write.
    final write = _writes.then((_) => store.save(settings));
    _writes = write.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return write;
  }

  void _notify() {
    if (!_closed) notifyListeners();
  }

  Future<void> initialize() async {
    if (_closed || _ready || _busy) return;
    _busy = true;
    _notify();
    try {
      var settings = await store.load();
      if (_closed) return;
      if (settings.enabled && !await host.permission()) {
        settings = settings.copyWith(enabled: false);
        _message = _denied;
        if (!_closed) {
          try {
            await _persist(settings);
          } catch (_) {
            _message = '$_denied 本地设置未能保存。';
          }
        }
      } else {
        _message = null;
      }
      if (_closed) return;
      _ready = true;
      _apply(settings);
    } on FormatException {
      if (_closed) return;
      _ready = true;
      _message = '桌面歌词配置无效，已采用默认设置。';
      _apply(const DesktopLyricSettings());
    } catch (_) {
      _message = '无法读取桌面歌词设置。';
    } finally {
      _busy = false;
      _notify();
    }
  }

  Future<void> save(DesktopLyricSettings next) async {
    if (_closed || !_ready || _busy) return;
    _busy = true;
    final stamp = ++_permissionEpoch;
    final turningOff = _settings.enabled && !next.enabled;
    _message = null;
    if (turningOff) {
      _apply(next); // Hide immediately, even if persistence fails.
    }
    _notify();
    try {
      if (next.enabled &&
          !_settings.enabled &&
          !await host.permission(request: true)) {
        _message = _denied;
        return;
      }
      if (_closed) return;
      await _persist(next);
      if (_closed || stamp != _permissionEpoch) return;
      if (!turningOff) _apply(next);
    } catch (_) {
      _message = turningOff ? '桌面歌词已关闭，但本地设置未能保存。' : '桌面歌词设置未能生效，请重试。';
    } finally {
      _busy = false;
      _notify();
    }
  }

  Future<void> onResume() async {
    if (_closed || _busy || !_settings.enabled) return;
    final stamp = ++_permissionEpoch;
    try {
      final allowed = await host.permission();
      if (_closed || _permissionEpoch != stamp || !_settings.enabled) return;
      if (!allowed) {
        _suspend(_denied);
      } else {
        _displayChanged();
      }
    } catch (_) {
      if (!_closed && _permissionEpoch == stamp) _suspend('无法访问桌面歌词窗口。');
    }
  }

  void _suspend(String reason) {
    final stamp = ++_permissionEpoch;
    _message = reason;
    final off = _settings.copyWith(enabled: false);
    _apply(off);
    _notify();
    unawaited(
      _persist(off).catchError((Object _) {
        if (!_closed && stamp == _permissionEpoch) {
          _message = '$reason 本地设置未能保存。';
          _notify();
        }
      }),
    );
  }

  void _apply(DesktopLyricSettings next) {
    _settings = next;
    if (next.enabled != _attached) {
      _attached = next.enabled;
      if (_attached) {
        _display = null;
        host.watch(onDisplayChanged: _displayChanged, onLockRequested: _lock);
        playback.addListener(_tick);
      } else {
        playback.removeListener(_tick);
        host.watch();
        _clearTrack();
      }
    }
    if (_attached) {
      _discardLayout();
      _tick();
    }
  }

  String? _track;
  PcmCancellation? _owner;
  TimedLyrics? _doc;
  LyricLine? _line;
  int? _endMs;
  LyricDisplay? _display;
  DesktopLyricLayout? _layout;
  int _revision = 0, _page = -1, _frame = 0;
  Int32List? _lastRects;
  bool _rendering = false, _dirty = false, _visible = false;
  void _lock() {
    if (!_attached || !_visible || _settings.locked) return;
    unawaited(save(_settings.copyWith(locked: true)));
  }

  void _translationChanged() {
    if (!_attached || _closed) return;
    _discardLayout();
    _tick();
  }

  void _displayChanged() {
    if (!_attached || _closed) return;
    _display = null;
    _discardLayout();
    _tick();
  }

  void _discardLayout() {
    _revision++;
    _layout?.dispose();
    _layout = null;
    _page = -1;
    _lastRects = null;
  }

  void _hide() {
    if (!_visible) return;
    _visible = false;
    unawaited(host.hide().catchError((Object _) {}));
  }

  void _clearTrack() {
    _owner?.cancel();
    _owner = null;
    _track = null;
    _doc = null;
    _line = null;
    _discardLayout();
    _hide();
  }

  void _tick() {
    if (_closed || !_attached) return;
    final track =
        playback.isRestored || playback.isLoading || playback.error != null
        ? null
        : playback.currentTrack;
    if (track?.identity != _track) {
      _clearTrack();
      if (track != null) {
        _track = track.identity;
        final owner = _owner = PcmCancellation();
        unawaited(_fetch(track, owner));
      }
      return;
    }
    final doc = _doc;
    if (doc == null || doc.lines.isEmpty) return;
    final index = doc.lineAt(playback.position.inMilliseconds);
    final at = index < 0 ? 0 : index;
    final line = doc.lines[at];
    _endMs = at + 1 < doc.lines.length
        ? doc.lines[at + 1].startMs
        : playback.duration.inMilliseconds;
    if (!identical(line, _line)) {
      _discardLayout();
      _line = line;
    }
    _dirty = true;
    if (!_rendering) unawaited(_drain());
  }

  Future<void> _fetch(QqTrack track, PcmCancellation owner) async {
    try {
      final lyrics = await load(track, owner);
      if (_closed ||
          !_attached ||
          !identical(owner, _owner) ||
          owner.cancelled) {
        return;
      }
      _doc = lyrics;
      _tick();
    } catch (_) {
      /* No window for unavailable lyrics; do not retry on position ticks. */
    }
  }

  bool _current(int rev) => !_closed && _attached && rev == _revision;
  // Coalesce progress while a raster/platform call is pending. Never queue a
  // bitmap per tick; a changed page sends one mask with its current highlight.
  Future<void> _drain() async {
    _rendering = true;
    try {
      while (_dirty && _attached && !_closed) {
        _dirty = false;
        final rev = _revision, line = _line;
        if (line == null) continue;
        try {
          final display = _display ?? await host.display();
          if (!_current(rev)) continue;
          _display = display;
          final layout = _layout ??= DesktopLyricLayout.build(
            line,
            _settings,
            display,
            translation: lyricDisplay.translation,
          );
          final ms = playback.position.inMilliseconds,
              page = layout.pageAt(ms, endMs: _endMs);
          if (page != _page) {
            final pixels = await layout.raster(page);
            if (!_current(rev)) continue;
            final now = playback.position.inMilliseconds;
            if (layout.pageAt(now, endMs: _endMs) != page) {
              _dirty = true;
              continue;
            }
            final rects = layout.highlights(page, now);
            _visible = true;
            await host.present(
              ++_frame,
              layout.width(page),
              layout.height(page),
              pixels,
              rects,
              _settings.opacity,
              vertical: _settings.vertical,
              locked: _settings.locked,
            );
            if (!_current(rev)) continue;
            _page = page;
            _lastRects = rects;
          } else {
            final rects = layout.highlights(page, ms);
            if (!listEquals(rects, _lastRects)) {
              await host.highlight(_frame, rects);
              if (_current(rev)) _lastRects = rects;
            }
          }
        } catch (error) {
          if (_current(rev)) {
            _suspend(
              error is PlatformException && error.code == 'permission'
                  ? _denied
                  : '桌面歌词窗口暂不可用，请重新启用。',
            );
          }
        }
      }
    } finally {
      _rendering = false;
    }
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    lyricDisplay.removeListener(_translationChanged);
    _permissionEpoch++;
    if (_attached) {
      playback.removeListener(_tick);
      host.watch();
      _attached = false;
    }
    _clearTrack();
    super.dispose();
  }
}
