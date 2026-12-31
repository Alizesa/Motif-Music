import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../online/application/online_playback_controller.dart';
import '../../online/qq/qq_catalog_item.dart';
import '../../online/qq/qq_track.dart';
import '../../online/qq/qq_track_comments.dart';
import 'player_audio_effects_sheet.dart';
import 'player_sleep_timer_sheet.dart';
import 'track_action_menu.dart';
import 'track_comments_sheet.dart';

class PlayerUtilityBar extends StatelessWidget {
  const PlayerUtilityBar({
    super.key,
    required this.playback,
    required this.onOpenSettings,
    this.onDownload,
    this.onBrowseCredit,
    this.loadComments,
  });

  final OnlinePlaybackController playback;
  final VoidCallback onOpenSettings;
  final ValueChanged<QqTrack>? onDownload;
  final void Function(QqSearchKind, String, String?)? onBrowseCredit;
  final QqTrackCommentsLoader? loadComments;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: Listenable.merge([
      playback,
      playback.sleepTimer,
      playback.audioEffects,
    ]),
    builder: (context, _) {
      final track = playback.currentTrack;
      final timer = playback.sleepTimer;
      final effects = playback.audioEffects;
      final activeEffect = effects.activeName;
      final download = track == null || onDownload == null
          ? null
          : () => onDownload!(track);
      final browse = onBrowseCredit;
      return Row(
        key: const Key('player-utility-bar'),
        children: [
          Expanded(
            child: _UtilityButton(
              buttonKey: const Key('player-sleep-timer'),
              label: '定时',
              tooltip: '定时停止播放，${sleepTimerStatus(context, timer)}',
              icon: Icons.timer_outlined,
              badge: timer.isWaitingForTrack
                  ? '待停'
                  : timer.isActive
                  ? 'on'
                  : 'off',
              active: timer.isActive,
              onPressed: () => unawaited(showPlayerSleepTimer(context, timer)),
            ),
          ),
          Expanded(
            child: _UtilityButton(
              buttonKey: const Key('player-audio-effects'),
              label: '音效',
              tooltip: effects.isApplying
                  ? '正在应用音效…'
                  : !effects.isStateKnown
                  ? '音效状态未确认，请打开设置重试'
                  : activeEffect != null
                  ? '音效：$activeEffect'
                  : '音效：已关闭',
              icon: Icons.equalizer_rounded,
              badge: effects.isApplying
                  ? '…'
                  : !effects.isStateKnown
                  ? '?'
                  : activeEffect ?? 'off',
              active: activeEffect != null,
              onPressed: () =>
                  unawaited(showPlayerAudioEffects(context, effects)),
            ),
          ),
          Expanded(
            child: _UtilityButton(
              buttonKey: const Key('player-download'),
              label: '下载',
              tooltip: download == null ? '当前歌曲无法下载' : '下载当前歌曲',
              icon: Icons.download_outlined,
              onPressed: download,
            ),
          ),
          Expanded(
            child: TrackCommentsButton(
              track: track,
              loadPage: loadComments,
              builder: (context, total, open) => _UtilityButton(
                buttonKey: const Key('player-comments'),
                label: '评论',
                tooltip: open == null
                    ? '当前歌曲暂无可用的在线评论接口'
                    : total == null
                    ? '查看歌曲评论'
                    : '查看歌曲评论：共 $total 条',
                icon: Icons.chat_bubble_outline_rounded,
                badge: _commentCount(total),
                onPressed: open,
              ),
            ),
          ),
          Expanded(
            child: _UtilitySlot(
              label: '更多',
              child: SizedBox.square(
                dimension: 48,
                child: TrackActionMenu(
                  key: const Key('player-track-actions'),
                  enabled: playback.hasMedia,
                  icon: const Icon(Icons.more_horiz_rounded, size: 26),
                  actions: [
                    if (track != null && browse != null) ...[
                      for (final artist in track.artists)
                        (
                          label: '歌手：$artist',
                          run: () => browse(
                            QqSearchKind.singer,
                            artist,
                            track.artistMids[artist],
                          ),
                        ),
                      if (track.album.trim().isNotEmpty && track.album != '空')
                        (
                          label: '专辑：${track.album}',
                          run: () => browse(
                            QqSearchKind.album,
                            track.album,
                            track.albumMid,
                          ),
                        ),
                    ],
                    (label: '播放设置', run: onOpenSettings),
                  ],
                  onDownload: download,
                ),
              ),
            ),
          ),
        ],
      );
    },
  );
}

String _commentCount(int? total) => switch (total) {
  null => '—',
  >= 100000 => '10万+',
  >= 10000 => '${(total / 10000).toStringAsFixed(1)}万',
  >= 1000 => '${(total / 1000).toStringAsFixed(1)}k',
  _ => '$total',
};

class _UtilityButton extends StatelessWidget {
  const _UtilityButton({
    required this.buttonKey,
    required this.label,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.badge,
    this.active = false,
  });

  final Key buttonKey;
  final String label, tooltip;
  final IconData icon;
  final VoidCallback? onPressed;
  final String? badge;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return _UtilitySlot(
      label: label,
      child: SizedBox(
        width: 60,
        height: 48,
        child: Stack(
          alignment: Alignment.center,
          children: [
            IconButton(
              key: buttonKey,
              tooltip: tooltip,
              onPressed: onPressed,
              iconSize: 26,
              color: active ? colors.primary : colors.onSurfaceVariant,
              icon: Icon(icon),
              constraints: const BoxConstraints.tightFor(width: 48, height: 48),
            ),
            if (badge case final text?)
              Positioned(
                top: 2,
                right: 0,
                child: IgnorePointer(
                  child: ExcludeSemantics(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: active
                            ? colors.primaryContainer
                            : colors.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(color: colors.surface, width: 1.5),
                      ),
                      child: Text(
                        text,
                        textScaler: MediaQuery.textScalerOf(context)
                            .clamp(maxScaleFactor: 1.3),
                        style: TextStyle(
                          fontSize: 10,
                          height: 1.1,
                          color: active
                              ? colors.onPrimaryContainer
                              : colors.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _UtilitySlot extends StatelessWidget {
  const _UtilitySlot({required this.label, required this.child});
  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      child,
      Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.labelSmall
            ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
      ),
    ],
  );
}
