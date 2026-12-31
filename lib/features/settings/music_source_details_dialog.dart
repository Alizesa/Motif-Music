import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../online/lx/lx_music_platform.dart';
import '../../online/lx/lx_source_manager.dart';
import '../../online/lx/lx_source_store.dart';
import 'settings_layout.dart';

class MusicSourceDetailsDialog extends StatelessWidget {
  const MusicSourceDetailsDialog({
    super.key,
    required this.manager,
    required this.sourceId,
    required this.importLocal,
    required this.importUrl,
    required this.remove,
  });

  final LxSourceManager manager;
  final String sourceId;
  final Future<void> Function() importLocal;
  final Future<void> Function() importUrl;
  final Future<bool> Function(LxStoredSource) remove;

  Widget _detail(BuildContext context, String label, String? value) {
    if (value == null || value.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(label, style: Theme.of(context).textTheme.labelMedium),
          const SizedBox(height: 2),
          SelectableText(value),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: manager,
    builder: (context, _) {
      final source = manager.sources.where((s) => s.id == sourceId).firstOrNull;
      final canEdit = manager.ready && !manager.busy;
      final release = source?.releaseSource;
      return AlertDialog(
        title: const Text('音源详情'),
        scrollable: true,
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        content: SizedBox(
          width: 480,
          child: source == null
              ? const Text('音源已移除')
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _detail(
                      context,
                      '名称',
                      source.identity['name'] ?? source.name,
                    ),
                    _detail(
                      context,
                      '版本',
                      source.info['version']!.isEmpty
                          ? '未标注版本'
                          : source.info['version'],
                    ),
                    _detail(context, '作者', source.info['author']),
                    _detail(context, '简介', source.info['description']),
                    _detail(context, '主页', source.info['homepage']),
                    _detail(context, '音源标识', source.identity['id']),
                    _detail(context, '来源', source.origin?.toString() ?? '本地文件'),
                    if (release != null)
                      _detail(
                        context,
                        '发布资产',
                        '${release.owner}/${release.repository} · ${release.tag}\n${release.asset}',
                      ),
                    _detail(
                      context,
                      '支持音质',
                      [
                        for (final entry
                            in source.capabilities.byPlatform.entries)
                          '${entry.key.label}：${entry.value.map((q) => q.label).join(' / ')}',
                      ].join('\n'),
                    ),
                    const Divider(),
                    SwitchListTile(
                      key: ValueKey('enable-$sourceId'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('启用音源'),
                      value: source.enabled,
                      onChanged: canEdit
                          ? (value) => unawaited(
                              manager.configure(sourceId, enable: value),
                            )
                          : null,
                    ),
                    if (source.capabilities.byPlatform.length > 1 ||
                        source.platform != null) ...[
                      const SizedBox(height: 8),
                      const SettingsDescription('固定后仅使用所选平台。'),
                      const SizedBox(height: 8),
                      InputDecorator(
                        decoration: const InputDecoration(
                          labelText: '取址通道',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                        child: DropdownButtonHideUnderline(
                          child: DropdownButton<String>(
                            key: ValueKey('platform-$sourceId'),
                            value: source.platform?.name ?? 'auto',
                            isExpanded: true,
                            isDense: true,
                            items: [
                              const DropdownMenuItem(
                                value: 'auto',
                                child: Text('自动换源'),
                              ),
                              for (final p in LxPlatform.values)
                                if (source.capabilities.byPlatform.containsKey(
                                      p,
                                    ) ||
                                    source.platform == p)
                                  DropdownMenuItem(
                                    value: p.name,
                                    child: Text('仅用${p.label}'),
                                  ),
                            ],
                            onChanged: canEdit
                                ? (value) {
                                    if (value == null) return;
                                    unawaited(
                                      manager.selectPlatform(
                                        sourceId,
                                        value == 'auto'
                                            ? null
                                            : LxPlatform.values.byName(value),
                                      ),
                                    );
                                  }
                                : null,
                          ),
                        ),
                      ),
                    ],
                    if (release != null)
                      SwitchListTile(
                        key: ValueKey('auto-update-$sourceId'),
                        contentPadding: EdgeInsets.zero,
                        title: const Text('自动更新'),
                        subtitle: const Text('启动及每 12 小时检查正式版'),
                        value: source.autoUpdate,
                        onChanged: canEdit
                            ? (value) => unawaited(
                                manager.setAutoUpdate(sourceId, value),
                              )
                            : null,
                      ),
                    if (manager.busy) const LinearProgressIndicator(),
                    if (manager.updateMessage(sourceId) case final message?)
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: SettingsDescription(
                          message,
                          isError: message.startsWith('更新失败'),
                        ),
                      ),
                    if (manager.error case final error?)
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: SettingsDescription(error, isError: true),
                      ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        if (release != null)
                          TextButton.icon(
                            onPressed: canEdit
                                ? () => unawaited(
                                    manager.checkForUpdates(id: sourceId),
                                  )
                                : null,
                            icon: const Icon(Icons.refresh),
                            label: const Text('检查更新'),
                          ),
                        TextButton(
                          onPressed: canEdit
                              ? () => unawaited(importLocal())
                              : null,
                          child: const Text('本地更新'),
                        ),
                        TextButton(
                          onPressed: canEdit
                              ? () => unawaited(importUrl())
                              : null,
                          child: const Text('网络更新'),
                        ),
                        TextButton(
                          onPressed: canEdit
                              ? () async {
                                  if (await remove(source) && context.mounted) {
                                    Navigator.pop(context);
                                  }
                                }
                              : null,
                          style: TextButton.styleFrom(
                            foregroundColor: Theme.of(context)
                                .colorScheme
                                .error,
                          ),
                          child: const Text('移除'),
                        ),
                      ],
                    ),
                  ],
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('完成'),
          ),
        ],
      );
    },
  );
}
