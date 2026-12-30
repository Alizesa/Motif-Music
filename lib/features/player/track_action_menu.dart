import 'package:material_ui/material_ui.dart';

/// Each entry captures the row it was opened for, even if the list rebuilds.
class TrackActionMenu extends StatelessWidget {
  const TrackActionMenu({
    super.key,
    this.actions = const [],
    this.onDownload,
    this.icon = const Icon(Icons.more_vert),
    this.enabled = true,
  });

  final List<({String label, VoidCallback run})> actions;
  final VoidCallback? onDownload;
  final Widget icon;
  final bool enabled;

  @override
  Widget build(BuildContext context) => PopupMenuButton<VoidCallback>(
    tooltip: '歌曲操作',
    icon: icon,
    enabled: enabled,
    onSelected: (run) => run(),
    itemBuilder: (_) => [
      for (final action in actions)
        PopupMenuItem(value: action.run, child: Text(action.label)),
      if (onDownload case final download?)
        PopupMenuItem(value: download, child: const Text('下载')),
    ],
  );
}
