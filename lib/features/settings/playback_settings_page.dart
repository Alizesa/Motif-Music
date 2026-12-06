import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../settings/playback_quality_repository.dart';
import '../../settings/playback_quality_settings.dart';
import '../../settings/online_playback_settings_controller.dart';
import '../../online/domain/playback_source.dart';

class PlaybackSettingsPage extends StatefulWidget {
  const PlaybackSettingsPage({
    super.key,
    required this.repository,
    this.onlineSettings,
  });

  final PlaybackQualitySettingsRepository repository;
  final OnlinePlaybackSettingsController? onlineSettings;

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

  Widget _preloadOption(
    OnlinePlaybackSettingsController settings,
  ) => AnimatedBuilder(
    animation: settings,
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
              '缓冲充足且接近曲尾时，按已选音源顺序预读下一首 LX 音频的开头。可能用到少量流量，不保存文件。',
            ),
            value: settings.value.preloadNext,
            onChanged: settings.isReady && !settings.isSaving
                ? (value) => unawaited(
                    settings.save(settings.value.copyWith(preloadNext: value)),
                  )
                : null,
          ),
        ),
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
