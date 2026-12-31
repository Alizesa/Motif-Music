import 'package:material_ui/material_ui.dart';

import 'settings_layout.dart';

class ApplicationSettingsPage extends StatelessWidget {
  const ApplicationSettingsPage({
    super.key,
    this.onThemeChanged,
    required this.onOpenQuality,
    required this.onOpenDesktopLyrics,
    required this.onOpenSources,
    required this.onOpenAudioTest,
    required this.onOpenDiagnostics,
  });

  final ValueChanged<ThemeMode>? onThemeChanged;
  final VoidCallback onOpenQuality;
  final VoidCallback onOpenDesktopLyrics;
  final VoidCallback onOpenSources;
  final VoidCallback onOpenAudioTest;
  final VoidCallback onOpenDiagnostics;

  @override
  Widget build(BuildContext context) => SettingsScaffold(
    title: '设置',
    child: SettingsList(
      children: [
        if (onThemeChanged case final changeTheme?)
          SettingsSection(
            title: '外观',
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.dark_mode_outlined),
                title: const Text('深色模式'),
                value: Theme.of(context).brightness == Brightness.dark,
                onChanged: (dark) =>
                    changeTheme(dark ? ThemeMode.dark : ThemeMode.light),
              ),
            ],
          ),
        SettingsSection(
          title: '播放与音源',
          children: [
            ListTile(
              leading: const Icon(Icons.tune_rounded),
              title: const Text('播放设置'),
              subtitle: const Text('在线音质、本地版本、播放记忆与预加载'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: onOpenQuality,
            ),
            ListTile(
              key: const Key('settings-source-management'),
              leading: const Icon(Icons.extension_outlined),
              title: const Text('音源管理'),
              subtitle: const Text('优先播放来源与备用来源'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: onOpenSources,
            ),
            ListTile(
              leading: const Icon(Icons.lyrics_outlined),
              title: const Text('桌面歌词'),
              subtitle: const Text('悬浮显示、文字方向与样式'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: onOpenDesktopLyrics,
            ),
          ],
        ),
        SettingsSection(
          title: '工具与诊断',
          children: [
            ListTile(
              leading: const Icon(Icons.graphic_eq_rounded),
              title: const Text('音频测试'),
              subtitle: const Text('播放、均衡器与前级'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: onOpenAudioTest,
            ),
            ListTile(
              key: const Key('settings-diagnostics'),
              leading: const Icon(Icons.bug_report_outlined),
              title: const Text('调试与诊断'),
              subtitle: const Text('记录并导出播放和下载问题'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: onOpenDiagnostics,
            ),
          ],
        ),
      ],
    ),
  );
}
