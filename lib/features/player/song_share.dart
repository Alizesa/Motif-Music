import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

const _androidShare = MethodChannel('motif/song_share');

/// Share catalog identity, never a resolved audio URL or a local file path.
Future<void> sharePlayerSong(
  BuildContext context, {
  required String title,
  required String artist,
  String? qqMid,
}) async {
  final name = title.trim().isEmpty ? '未知曲目' : title.trim();
  final singer = artist.trim();
  final mid = qqMid?.trim();
  // LX Music X: src/utils/musicSdk/tx/index.js#getMusicDetailPageUrl.
  final url = mid == null || mid.isEmpty
      ? null
      : Uri(
          scheme: 'https',
          host: 'y.qq.com',
          pathSegments: ['n', 'yqq', 'song', '$mid.html'],
        ).toString();
  final caption = singer.isEmpty ? name : '$name - $singer';
  final text = url == null ? caption : '$caption\n$url';
  var systemShareFailed = false;
  if (defaultTargetPlatform == TargetPlatform.android) {
    try {
      await _androidShare.invokeMethod<void>('share', {
        'text': text,
        'title': '将「$name」分享到…',
        'subject': '歌曲分享',
      });
      return;
    } on Exception {
      systemShareFailed = true;
    }
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('分享歌曲'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(systemShareFailed ? '暂时无法打开系统分享，可复制下方文案。' : '复制歌曲信息，分享给朋友。'),
            const SizedBox(height: 12),
            SelectableText(text),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('关闭'),
        ),
        if (url != null)
          TextButton(
            onPressed: () => _copy(dialogContext, url),
            child: const Text('复制链接'),
          ),
        TextButton(
          onPressed: () => _copy(dialogContext, text),
          child: const Text('复制文案'),
        ),
      ],
    ),
  );
}

Future<void> _copy(BuildContext context, String text) async {
  try {
    await Clipboard.setData(ClipboardData(text: text));
    if (context.mounted) Navigator.of(context).pop();
  } on Exception {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('复制失败，请手动选择文案复制。')));
    }
  }
}
