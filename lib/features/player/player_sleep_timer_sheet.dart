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
          '将在 ${_formatDeadline(context, deadline!)} 暂停播放',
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
                key: const Key('sleep-timer-custom-duration'),
                title: const Text('自定义时长'),
                subtitle: const Text('输入分钟数（1–1440）'),
                onTap: () async {
                  final minutes = await showDialog<int>(
                    context: context,
                    builder: (_) => const _CustomDurationDialog(),
                  );
                  if (minutes == null || !context.mounted) return;
                  timer.start(Duration(minutes: minutes));
                  Navigator.pop(context);
                },
              ),
              ListTile(
                key: const Key('sleep-timer-clock-time'),
                title: const Text('时钟时间'),
                subtitle: const Text('选择停止时刻，已过则顺延至明天'),
                onTap: () async {
                  final time = await showTimePicker(
                    context: context,
                    initialTime: deadline == null
                        ? TimeOfDay.now()
                        : TimeOfDay.fromDateTime(deadline.toLocal()),
                    helpText: '选择停止播放时间',
                    cancelText: '取消',
                    confirmText: '确定',
                    hourLabelText: '时',
                    minuteLabelText: '分',
                  );
                  if (time == null || !context.mounted) return;
                  timer.startAt(hour: time.hour, minute: time.minute);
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

String _formatDeadline(BuildContext context, DateTime deadline) {
  final local = deadline.toLocal();
  final now = DateTime.now();
  final tomorrow = DateTime(now.year, now.month, now.day + 1);
  final day = DateUtils.isSameDay(local, now)
      ? '今天'
      : DateUtils.isSameDay(local, tomorrow)
      ? '明天'
      : '${local.month}月${local.day}日';
  return '$day ${TimeOfDay.fromDateTime(local).format(context)}';
}

class _CustomDurationDialog extends StatefulWidget {
  const _CustomDurationDialog();

  @override
  State<_CustomDurationDialog> createState() => _CustomDurationDialogState();
}

class _CustomDurationDialogState extends State<_CustomDurationDialog> {
  final _formKey = GlobalKey<FormState>();
  final _controller = TextEditingController();

  void _submit() {
    if (!_formKey.currentState!.validate()) return;
    Navigator.pop(context, int.parse(_controller.text.trim(), radix: 10));
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('自定义时长'),
    content: Form(
      key: _formKey,
      child: TextFormField(
        key: const Key('sleep-timer-minutes'),
        controller: _controller,
        autofocus: true,
        keyboardType: TextInputType.number,
        textInputAction: TextInputAction.done,
        decoration: const InputDecoration(
          labelText: '分钟数',
          helperText: '请输入 1–1440 的整数',
        ),
        validator: (value) {
          final minutes = int.tryParse(value?.trim() ?? '', radix: 10);
          return minutes == null || minutes < 1 || minutes > 1440
              ? '请输入 1–1440 的整数'
              : null;
        },
        onFieldSubmitted: (_) => _submit(),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _submit, child: const Text('确定')),
    ],
  );
}
