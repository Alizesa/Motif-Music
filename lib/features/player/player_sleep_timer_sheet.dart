import 'package:material_ui/material_ui.dart';

import '../../audio/playback_sleep_timer.dart';
import '../../online/application/online_playback_controller.dart';

Future<void> showPlayerSleepTimer(
  BuildContext context,
  OnlinePlaybackController playback,
) => showModalBottomSheet<void>(
  context: context,
  showDragHandle: true,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (context) => AnimatedBuilder(
    animation: Listenable.merge([playback, playback.sleepTimer]),
    builder: (context, _) {
      final timer = playback.sleepTimer;
      final deadline = timer.deadline;
      final status = switch (timer.mode) {
        SleepTimerMode.off => '定时已关闭',
        SleepTimerMode.endOfTrack => '将在当前歌曲播完后暂停，手动切歌会取消',
        SleepTimerMode.duration =>
          '将在 ${TimeOfDay.fromDateTime(deadline!.toLocal()).format(context)} 暂停播放',
      };
      return ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * .8,
          maxWidth: 640,
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('定时停止播放', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 8),
              Text(status, key: const Key('sleep-timer-status')),
              const SizedBox(height: 8),
              for (final minutes in [10, 20, 30, 60, 90, 120])
                ListTile(
                  title: Text('$minutes 分钟后'),
                  onTap: () {
                    timer.start(Duration(minutes: minutes));
                    Navigator.pop(context);
                  },
                ),
              ListTile(
                title: const Text('播完当前歌曲'),
                selected: timer.mode == SleepTimerMode.endOfTrack,
                enabled: playback.canSleepAfterCurrentTrack,
                onTap: () {
                  timer.stopAfterCurrentTrack();
                  Navigator.pop(context);
                },
              ),
              ListTile(
                title: const Text('关闭定时'),
                selected: !timer.isActive,
                onTap: () {
                  timer.cancel();
                  Navigator.pop(context);
                },
              ),
            ],
          ),
        ),
      );
    },
  ),
);
