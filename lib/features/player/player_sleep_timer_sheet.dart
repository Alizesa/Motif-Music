import 'package:material_ui/material_ui.dart';

import '../../audio/playback_sleep_timer.dart';

Future<void> showPlayerSleepTimer(
  BuildContext context,
  PlaybackSleepTimer timer,
) => showModalBottomSheet<void>(
  context: context,
  showDragHandle: true,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (context) => SafeArea(
    top: false,
    child: ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * .8,
        maxWidth: 640,
      ),
      child: ListenableBuilder(
        listenable: timer,
        builder: (context, _) => _SleepTimerSheet(timer: timer),
      ),
    ),
  ),
);

class _SleepTimerSheet extends StatelessWidget {
  const _SleepTimerSheet({required this.timer});

  final PlaybackSleepTimer timer;

  Future<void> _chooseDuration(BuildContext context) async {
    final minutes = await showDialog<int>(
      context: context,
      builder: (_) => const _CustomDurationDialog(),
    );
    if (minutes == null || !context.mounted) return;
    timer.start(Duration(minutes: minutes));
    Navigator.pop(context);
  }

  Future<void> _chooseTime(BuildContext context) async {
    final deadline = timer.deadline;
    final time = await showTimePicker(
      context: context,
      initialTime: deadline == null
          ? TimeOfDay.now()
          : TimeOfDay.fromDateTime(deadline.toLocal()),
      helpText: '选择定时时刻',
      cancelText: '取消',
      confirmText: '确定',
      hourLabelText: '时',
      minuteLabelText: '分',
    );
    if (time == null || !context.mounted) return;
    timer.startAt(hour: time.hour, minute: time.minute);
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final statusColor = timer.isActive
        ? colors.primary
        : colors.onSurfaceVariant;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('定时停止播放', style: theme.textTheme.titleLarge),
          const SizedBox(height: 8),
          Row(
            children: [
              Icon(
                timer.isActive
                    ? Icons.timer_outlined
                    : Icons.timer_off_outlined,
                color: statusColor,
                size: 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  sleepTimerStatus(context, timer),
                  key: const Key('sleep-timer-status'),
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: statusColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Material(
            color: colors.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(20),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                ListTile(
                  key: const Key('sleep-timer-custom-duration'),
                  leading: const Icon(Icons.hourglass_bottom_rounded),
                  title: const Text('自定义时长'),
                  subtitle: const Text('1–1440 分钟'),
                  selected: timer.mode == SleepTimerMode.duration,
                  trailing: Icon(
                    timer.mode == SleepTimerMode.duration
                        ? Icons.check_circle_rounded
                        : Icons.chevron_right_rounded,
                  ),
                  onTap: () => _chooseDuration(context),
                ),
                const Divider(height: 1, indent: 56, endIndent: 16),
                ListTile(
                  key: const Key('sleep-timer-clock-time'),
                  leading: const Icon(Icons.schedule_rounded),
                  title: const Text('时钟时间'),
                  subtitle: const Text('已过则顺延至明天'),
                  selected: timer.mode == SleepTimerMode.clock,
                  trailing: Icon(
                    timer.mode == SleepTimerMode.clock
                        ? Icons.check_circle_rounded
                        : Icons.chevron_right_rounded,
                  ),
                  onTap: () => _chooseTime(context),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          SwitchListTile(
            key: const Key('sleep-timer-finish-track'),
            contentPadding: EdgeInsets.zero,
            title: const Text('播完当前歌曲'),
            subtitle: Text(
              timer.isWaitingForTrack ? '手动切歌或关闭开关会取消定时' : '到点后，等正在播放的歌曲结束再停',
            ),
            value: timer.finishCurrentTrack,
            onChanged: timer.setFinishCurrentTrack,
          ),
          if (timer.isActive) ...[
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: () {
                timer.cancel();
                Navigator.pop(context);
              },
              child: const Text('关闭定时'),
            ),
          ],
        ],
      ),
    );
  }
}

String sleepTimerStatus(BuildContext context, PlaybackSleepTimer timer) {
  if (!timer.isActive) return '定时已关闭';
  if (timer.isWaitingForTrack) return '已到点，当前歌曲播完后暂停';
  final time = _formatDeadline(context, timer.deadline!);
  return timer.finishCurrentTrack ? '$time 到点，播完再停' : '$time 暂停播放';
}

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
