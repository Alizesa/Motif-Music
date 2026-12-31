import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../online/application/preload_disk_cache.dart';
import '../../settings/online_playback_preferences.dart';
import '../../settings/playback_quality_repository.dart';
import '../../settings/playback_quality_settings.dart';
import '../../settings/online_playback_settings_controller.dart';
import '../../online/domain/playback_source.dart';
import 'settings_layout.dart';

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
  Widget build(BuildContext context) => SettingsScaffold(
    title: '播放设置',
    child: SettingsList(
      children: [
        if (widget.onlineSettings case final settings?)
          _onlineOptions(settings),
        _localOptions(),
        if (widget.onlineSettings case final settings?) ...[
          _positionOption(settings),
          _preloadOption(settings),
        ],
      ],
    ),
  );

  Widget _localOptions() => RadioGroup<PlaybackQualityMode>(
    groupValue: _mode,
    onChanged: (mode) => unawaited(_save(mode)),
    child: SettingsSection(
      title: '本地播放音质',
      description: '同一首歌曲有多个本地版本时，按以下偏好选择。歌曲信息和时长仍需匹配。',
      footer: const SettingsDescription('音质信息不足、版本冲突或存在多个同等版本时，会请你确认。'),
      children: [
        if (_loading)
          const Padding(
            padding: EdgeInsets.all(16),
            child: Center(child: CircularProgressIndicator()),
          ),
        if (!_loading && _mode != null) ...[
          _option(
            PlaybackQualityMode.followOnline,
            '跟随在线播放音质',
            '优先选择与当前在线播放音质相符的本地版本。',
          ),
          _option(
            PlaybackQualityMode.highestLocal,
            '本地最高音质',
            '优先选择能够确认音质最高的本地版本。',
          ),
        ],
        if (_saving)
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('正在保存…', semanticsLabel: '正在保存播放设置'),
          ),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SettingsDescription(error, isError: true),
                if (_mode == null)
                  TextButton(
                    onPressed: () => unawaited(_load()),
                    child: const Text('重试'),
                  ),
              ],
            ),
          ),
      ],
    ),
  );

  Widget _option(PlaybackQualityMode mode, String title, String subtitle) =>
      RadioListTile<PlaybackQualityMode>(
        key: ValueKey('quality-${mode.name}'),
        value: mode,
        enabled: !_saving,
        selected: _mode == mode,
        title: Text(title),
        subtitle: Text(subtitle),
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
        builder: (context, _) => SettingsSection(
          title: '播放记忆',
          children: [
            SwitchListTile(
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
          ],
        ),
      );

  Widget _preloadOption(
    OnlinePlaybackSettingsController settings,
  ) => AnimatedBuilder(
    animation: Listenable.merge([settings, widget.preloadCache]),
    builder: (context, _) => SettingsSection(
      title: '播放预加载',
      footer: settings.isReady && settings.error != null
          ? SettingsDescription(settings.error!, isError: true)
          : null,
      children: [
        SwitchListTile(
          key: const ValueKey('preload-next-track'),
          title: const Text('预加载下一首'),
          subtitle: const Text('当前歌曲稳定播放约 3 秒且缓冲充足后，提前准备下一首，手动切歌也能复用。可能增加流量。'),
          value: settings.value.preloadNext,
          onChanged: settings.isReady && !settings.isSaving
              ? (value) => unawaited(
                  settings.save(settings.value.copyWith(preloadNext: value)),
                )
              : null,
        ),
        if (widget.preloadCache case final cache?)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '临时磁盘缓存总上限',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 8),
                InputDecorator(
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(horizontal: 12),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<int>(
                      key: const ValueKey('preload-cache-capacity'),
                      isExpanded: true,
                      itemHeight: null,
                      value: settings.value.preloadCacheMiB,
                      items: [
                        for (final capacity
                            in OnlinePlaybackPreferences.preloadCacheOptions)
                          DropdownMenuItem(
                            value: capacity,
                            child: Text(
                              switch (capacity) {
                                0 => '不使用磁盘（仅缓冲开头）',
                                OnlinePlaybackPreferences
                                    .defaultPreloadCacheMiB =>
                                  '$capacity MiB（默认）',
                                _ => '$capacity MiB',
                              },
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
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
                                    settings.value.copyWith(
                                      preloadCacheMiB: value,
                                    ),
                                  ),
                                );
                              }
                            }
                          : null,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                SettingsDescription(
                  '本次运行占用 ${(cache.bytes / 1048576).toStringAsFixed(1)} MiB。'
                  '单首 MP3 或 FLAC 最多预存 ${PreloadDiskCache.trackBudget(settings.value.preloadCacheBytes) ~/ (1024 * 1024)} MiB，超出部分在播放时读取，不作为离线下载保存。',
                ),
                if (widget.onClearPreloadCache != null)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(
                      key: const ValueKey('clear-preload-cache'),
                      onPressed: cache.isClearing
                          ? null
                          : () => unawaited(_clearCache()),
                      child: Text(cache.isClearing ? '正在清理…' : '清理未使用的预加载缓存'),
                    ),
                  ),
              ],
            ),
          ),
      ],
    ),
  );

  Widget _onlineOptions(OnlinePlaybackSettingsController settings) =>
      AnimatedBuilder(
        animation: settings,
        builder: (context, _) => RadioGroup<OnlineQuality>(
          groupValue: settings.value.quality,
          onChanged: (quality) {
            if (quality != null) {
              unawaited(
                settings.save(settings.value.copyWith(quality: quality)),
              );
            }
          },
          child: SettingsSection(
            title: '在线播放音质',
            description: '新选择会用于下一次播放。',
            children: [
              if (settings.isLoading) const LinearProgressIndicator(),
              if (settings.isReady)
                for (final quality in OnlineQuality.values)
                  RadioListTile<OnlineQuality>(
                    key: ValueKey('online-quality-${quality.name}'),
                    title: Text(quality.label),
                    value: quality,
                    selected: settings.value.quality == quality,
                    enabled: !settings.isSaving,
                  ),
              if (settings.error case final error?)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SettingsDescription(error, isError: true),
                      if (!settings.isReady)
                        TextButton(
                          onPressed: () => unawaited(settings.initialize()),
                          child: const Text('重试'),
                        ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      );
}
