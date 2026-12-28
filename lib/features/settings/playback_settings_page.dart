import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../online/application/preload_disk_cache.dart';
import '../../settings/online_playback_preferences.dart';
import '../../settings/playback_quality_repository.dart';
import '../../settings/playback_quality_settings.dart';
import '../../settings/online_playback_settings_controller.dart';
import '../../online/domain/playback_source.dart';

class PlaybackSettingsPage extends StatefulWidget {
  const PlaybackSettingsPage({
    super.key,
    required this.repository,
    this.onlineSettings,
    this.preloadCache,
    this.onClearPreloadCache,
  });

  final PlaybackQualitySettingsRepository repository;
  final OnlinePlaybackSettingsController? onlineSettings;
  final PreloadDiskCache? preloadCache;
  final Future<void> Function()? onClearPreloadCache;

  @override
  State<PlaybackSettingsPage> createState() => _PlaybackSettingsPageState();
}

class _PlaybackSettingsPageState extends State<PlaybackSettingsPage> {
  PlaybackQualityMode? _mode;
  bool _loading = true;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    unawaited(widget.onlineSettings?.initialize() ?? Future.value());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final mode = await widget.repository.loadMode();
      if (mounted) setState(() => _mode = mode);
    } catch (_) {
      if (mounted) setState(() => _error = '无法读取播放设置，请重试。');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _save(PlaybackQualityMode? mode) async {
    if (mode == null || _saving || _loading || mode == _mode) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.repository.saveMode(mode);
      if (mounted) setState(() => _mode = mode);
    } catch (_) {
      if (mounted) setState(() => _error = '保存失败，请重新选择。');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('播放设置')),
    body: SafeArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              if (widget.onlineSettings case final settings?) ...[
                _onlineOptions(settings),
                const SizedBox(height: 28),
              ],
              Text('本地播放音质', style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 12),
              const Text('同一首歌曲有多个本地版本时，按以下偏好选择。歌曲信息和时长仍需匹配。'),
              const SizedBox(height: 20),
              if (_loading) const Center(child: CircularProgressIndicator()),
              if (!_loading && _mode != null)
                RadioGroup<PlaybackQualityMode>(
                  groupValue: _mode,
                  onChanged: (mode) => unawaited(_save(mode)),
                  child: Column(
                    children: [
                      _option(
                        PlaybackQualityMode.followOnline,
                        '跟随在线播放音质',
                        '优先选择与当前在线播放音质相符的本地版本。',
                      ),
                      const SizedBox(height: 12),
                      _option(
                        PlaybackQualityMode.highestLocal,
                        '本地最高音质',
                        '优先选择能够确认音质最高的本地版本。',
                      ),
                    ],
                  ),
                ),
              if (_saving)
                const Padding(
                  padding: EdgeInsets.only(top: 16),
                  child: Text('正在保存…', semanticsLabel: '正在保存播放设置'),
                ),
              if (_error != null) ...[
                const SizedBox(height: 16),
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
                if (_mode == null)
                  TextButton(
                    onPressed: () => unawaited(_load()),
                    child: const Text('重试'),
                  ),
              ],
              const SizedBox(height: 24),
              const Text('音质信息不足、版本冲突或存在多个同等版本时，会请你确认。'),
              if (widget.onlineSettings case final settings?) ...[
                const SizedBox(height: 28),
                _positionOption(settings),
                const SizedBox(height: 28),
                _preloadOption(settings),
              ],
            ],
          ),
        ),
      ),
    ),
  );

  Widget _option(PlaybackQualityMode mode, String title, String subtitle) =>
      Card(
        margin: EdgeInsets.zero,
        child: RadioListTile<PlaybackQualityMode>(
          key: ValueKey('quality-${mode.name}'),
          value: mode,
          enabled: !_saving,
          selected: _mode == mode,
          contentPadding: const EdgeInsets.all(16),
          title: Text(title),
          subtitle: Text(subtitle),
        ),
      );

  Future<void> _clearCache() async {
    var message = '已清理未使用的预加载缓存，正在播放的不受影响。';
    try {
      await widget.onClearPreloadCache?.call();
    } catch (_) {
      message = '暂时无法清理预加载缓存，请稍后重试。';
    }
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Widget _positionOption(OnlinePlaybackSettingsController settings) =>
      AnimatedBuilder(
        animation: settings,
        builder: (context, _) => Card(
          child: SwitchListTile(
            key: const ValueKey('remember-playback-position'),
            title: const Text('记忆歌曲播放位置'),
            subtitle: const Text('重新打开应用后，点播放可从上次的位置继续。关闭后仍会保留播放队列。'),
            value: settings.value.rememberPosition,
            onChanged: settings.isReady && !settings.isSaving
                ? (value) => unawaited(
                    settings.save(
                      settings.value.copyWith(rememberPosition: value),
                    ),
                  )
                : null,
          ),
        ),
      );

  Widget _preloadOption(
    OnlinePlaybackSettingsController settings,
  ) => AnimatedBuilder(
    animation: Listenable.merge([settings, widget.preloadCache]),
    builder: (context, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('播放预加载', style: Theme.of(context).textTheme.headlineSmall),
        const SizedBox(height: 8),
        Card(
          child: SwitchListTile(
            key: const ValueKey('preload-next-track'),
            title: const Text('预加载下一首'),
            subtitle: const Text(
              '当前歌曲稳定播放约 3 秒且缓冲充足后，提前准备下一首，手动切歌也能复用。可能增加流量。',
            ),
            value: settings.value.preloadNext,
            onChanged: settings.isReady && !settings.isSaving
                ? (value) => unawaited(
                    settings.save(settings.value.copyWith(preloadNext: value)),
                  )
                : null,
          ),
        ),
        if (widget.preloadCache case final cache?) ...[
          const SizedBox(height: 12),
          const Text('临时磁盘缓存总上限'),
          DropdownButton<int>(
            key: const ValueKey('preload-cache-capacity'),
            isExpanded: true,
            value: settings.value.preloadCacheMiB,
            items: [
              for (final capacity
                  in OnlinePlaybackPreferences.preloadCacheOptions)
                DropdownMenuItem(
                  value: capacity,
                  child: Text(switch (capacity) {
                    0 => '不使用磁盘（仅缓冲开头）',
                    OnlinePlaybackPreferences.defaultPreloadCacheMiB =>
                      '$capacity MiB（默认）',
                    _ => '$capacity MiB',
                  }),
                ),
            ],
            onChanged:
                settings.isReady &&
                    settings.value.preloadNext &&
                    !settings.isSaving &&
                    !cache.isClearing
                ? (value) {
                    if (value != null) {
                      unawaited(
                        settings.save(
                          settings.value.copyWith(preloadCacheMiB: value),
                        ),
                      );
                    }
                  }
                : null,
          ),
          Text(
            '本次运行占用 ${(cache.bytes / 1048576).toStringAsFixed(1)} MiB。'
            '单首 MP3 或 FLAC 最多预存 ${PreloadDiskCache.trackBudget(settings.value.preloadCacheBytes) ~/ (1024 * 1024)} MiB，超出部分在播放时读取，不作为离线下载保存。',
          ),
          if (widget.onClearPreloadCache != null)
            TextButton(
              key: const ValueKey('clear-preload-cache'),
              onPressed: cache.isClearing
                  ? null
                  : () => unawaited(_clearCache()),
              child: Text(cache.isClearing ? '正在清理…' : '清理未使用的预加载缓存'),
            ),
        ],
        if (settings.isReady && settings.error != null) Text(settings.error!),
      ],
    ),
  );

  Widget _onlineOptions(OnlinePlaybackSettingsController settings) =>
      AnimatedBuilder(
        animation: settings,
        builder: (context, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('在线播放音质', style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 8),
            const Text('新选择会用于下一次播放。'),
            const SizedBox(height: 12),
            if (settings.isLoading) const LinearProgressIndicator(),
            if (settings.isReady)
              RadioGroup<OnlineQuality>(
                groupValue: settings.value.quality,
                onChanged: (quality) {
                  if (quality != null) {
                    unawaited(
                      settings.save(settings.value.copyWith(quality: quality)),
                    );
                  }
                },
                child: Column(
                  children: [
                    for (final quality in OnlineQuality.values)
                      Card(
                        child: RadioListTile<OnlineQuality>(
                          key: ValueKey('online-quality-${quality.name}'),
                          title: Text(quality.label),
                          value: quality,
                          enabled: !settings.isSaving,
                        ),
                      ),
                  ],
                ),
              ),
            if (settings.error case final error?) ...[
              Text(error),
              if (!settings.isReady)
                TextButton(
                  onPressed: () => unawaited(settings.initialize()),
                  child: const Text('重试'),
                ),
            ],
          ],
        ),
      );
}
