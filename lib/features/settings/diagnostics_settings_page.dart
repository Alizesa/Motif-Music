import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../../diagnostics/diagnostic_recorder.dart';
import 'settings_layout.dart';

typedef DiagnosticSave = Future<bool> Function(DiagnosticReport report);
typedef DiagnosticSnapshot = Map<DiagnosticSection, DiagnosticFacts> Function();

Future<bool> _saveReport(DiagnosticReport report) async =>
    await FilePicker.saveFile(
      fileName: report.fileName,
      bytes: report.bytes,
      mimeType: 'application/json',
      dialogTitle: '保存诊断报告',
    ) !=
    null;

class DiagnosticsSettingsPage extends StatefulWidget {
  const DiagnosticsSettingsPage({
    super.key,
    required this.recorder,
    required this.snapshot,
    this.save,
  });

  final DiagnosticRecorder recorder;
  final DiagnosticSnapshot snapshot;
  final DiagnosticSave? save;

  @override
  State<DiagnosticsSettingsPage> createState() =>
      _DiagnosticsSettingsPageState();
}

class _DiagnosticsSettingsPageState extends State<DiagnosticsSettingsPage> {
  bool _saving = false;
  String? _result;

  Future<void> _export() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _result = null;
    });
    String? result;
    try {
      final report = widget.recorder.export(widget.snapshot());
      result = await (widget.save ?? _saveReport)(report)
          ? '诊断报告已保存，可手动发送给开发者。'
          : '已取消导出，记录仍保留。';
    } catch (_) {
      result = '无法保存诊断报告，请选择可写位置后重试。';
    } finally {
      if (mounted) {
        setState(() {
          _saving = false;
          _result = result;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => SettingsScaffold(
    title: '调试与诊断',
    child: SettingsList(
      children: [
        SettingsSection(
          title: '诊断记录',
          children: [
            AnimatedBuilder(
              animation: widget.recorder,
              builder: (context, _) {
                final enabled = widget.recorder.enabled;
                return SwitchListTile(
                  title: const Text('记录诊断信息'),
                  subtitle: Text(
                    enabled
                        ? '正在记录新事件'
                        : '未在记录 · 已保留 ${widget.recorder.retainedEvents} 条',
                  ),
                  value: enabled,
                  onChanged: _saving
                      ? null
                      : (value) {
                          widget.recorder.setEnabled(value);
                          setState(() => _result = null);
                        },
                );
              },
            ),
            const Padding(
              padding: EdgeInsets.all(16),
              child: SettingsDescription(
                '开启后返回播放器复现问题。关闭开关只停止新增记录，再开启会接着记录。只保留本次运行的近期事件，退出应用会清空。',
              ),
            ),
          ],
        ),
        SettingsSection(
          title: '报告与清理',
          footer: _result != null
              ? Semantics(liveRegion: true, child: Text(_result!))
              : null,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const SettingsDescription(
                    '随时可以导出已有事件和导出时的状态快照；没有事件时也可导出。播放或专辑请求失败时只记录诊断分类和状态码等信息，不含搜索词、歌曲名、链接、证书内容、账号凭据或本地路径，不会自动上传。清空不会删除已导出的文件。',
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      FilledButton.icon(
                        onPressed: _saving ? null : _export,
                        icon: const Icon(Icons.save_alt),
                        label: Text(_saving ? '正在保存…' : '导出诊断报告'),
                      ),
                      TextButton(
                        onPressed: _saving
                            ? null
                            : () {
                                widget.recorder.clear();
                                setState(() => _result = '已清空本次记录。');
                              },
                        child: const Text('清空本次记录'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    ),
  );
}
