import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../lyrics/desktop/desktop_lyric_controller.dart';
import '../../lyrics/desktop/desktop_lyric_settings.dart';

class DesktopLyricSettingsPage extends StatefulWidget {
  const DesktopLyricSettingsPage({super.key, required this.controller});
  final DesktopLyricController controller;
  @override
  State<DesktopLyricSettingsPage> createState() =>
      _DesktopLyricSettingsPageState();
}

class _DesktopLyricSettingsPageState extends State<DesktopLyricSettingsPage> {
  int? _size, _opacity;
  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    return Scaffold(
      appBar: AppBar(title: const Text('桌面歌词')),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: AnimatedBuilder(
              animation: c,
              builder: (context, _) {
                final settings = c.value, editable = c.ready && !c.busy;
                return ListView(
                  padding: const EdgeInsets.all(20),
                  children: [
                    Card(
                      child: SwitchListTile(
                        title: const Text('启用桌面歌词'),
                        subtitle: const Text('在其他应用上方同步显示当前歌曲的歌词。'),
                        value: settings.enabled,
                        onChanged: editable
                            ? (v) => unawaited(
                                c.save(settings.copyWith(enabled: v)),
                              )
                            : null,
                      ),
                    ),
                    Card(
                      child: SwitchListTile(
                        title: const Text('锁定桌面歌词'),
                        subtitle: const Text(
                          '长按歌词可锁定。锁定后无法拖动，点击会穿透。关闭此开关即可解锁。',
                        ),
                        value: settings.locked,
                        onChanged: editable
                            ? (v) => unawaited(
                                c.save(settings.copyWith(locked: v)),
                              )
                            : null,
                      ),
                    ),
                    if (c.message case final message?)
                      Padding(
                        padding: const EdgeInsets.all(12),
                        child: Text(
                          message,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ),
                    if (!c.ready && !c.busy)
                      TextButton(
                        onPressed: c.initialize,
                        child: const Text('重新读取设置'),
                      ),
                    const SizedBox(height: 12),
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              '显示方向',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            const SizedBox(height: 8),
                            SegmentedButton<bool>(
                              segments: const [
                                ButtonSegment(value: false, label: Text('横排')),
                                ButtonSegment(value: true, label: Text('竖排')),
                              ],
                              selected: {settings.vertical},
                              onSelectionChanged: editable
                                  ? (v) => unawaited(
                                      c.save(
                                        settings.copyWith(vertical: v.single),
                                      ),
                                    )
                                  : null,
                            ),
                            const SizedBox(height: 20),
                            Text(
                              '歌词字号 · ${_size ?? settings.fontSize}',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            Slider(
                              semanticFormatterCallback: (v) =>
                                  '字号 ${v.round()}',
                              min: DesktopLyricSettings.minFont.toDouble(),
                              max: DesktopLyricSettings.maxFont.toDouble(),
                              divisions:
                                  (DesktopLyricSettings.maxFont -
                                      DesktopLyricSettings.minFont) ~/
                                  2,
                              value: (_size ?? settings.fontSize).toDouble(),
                              onChanged: editable
                                  ? (v) => setState(() => _size = v.round())
                                  : null,
                              onChangeEnd: (v) {
                                setState(() => _size = null);
                                unawaited(
                                  c.save(
                                    settings.copyWith(fontSize: v.round()),
                                  ),
                                );
                              },
                            ),
                            Text(
                              '文字不透明度 · ${_opacity ?? settings.opacity}%',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            Slider(
                              semanticFormatterCallback: (v) =>
                                  '不透明度 ${v.round()}%',
                              min: DesktopLyricSettings.minOpacity.toDouble(),
                              max: 100,
                              divisions: 16,
                              value: (_opacity ?? settings.opacity).toDouble(),
                              onChanged: editable
                                  ? (v) => setState(() => _opacity = v.round())
                                  : null,
                              onChangeEnd: (v) {
                                setState(() => _opacity = null);
                                unawaited(
                                  c.save(settings.copyWith(opacity: v.round())),
                                );
                              },
                            ),
                            const Text(
                              '歌词以粗体显示。具有逐字时间信息时，已演唱部分以绿色高亮；仅有行时间信息时，按行同步。',
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
