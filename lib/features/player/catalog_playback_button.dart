import 'package:material_ui/material_ui.dart';

/// Quiet, theme-aware playback actions shared by catalog headers and lists.
class CatalogPlaybackButton extends StatelessWidget {
  const CatalogPlaybackButton.play({
    super.key,
    required this.onPressed,
    this.label = '播放全部',
  }) : _play = true;

  const CatalogPlaybackButton.queue({super.key, required this.onPressed})
    : label = '加入队列',
      _play = false;

  final VoidCallback? onPressed;
  final String label;
  final bool _play;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final enabled = onPressed != null;
    final dark = theme.brightness == Brightness.dark;
    return TextButton.icon(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        foregroundColor: _play ? colors.primary : colors.onSurfaceVariant,
        backgroundColor: _play
            ? colors.primary.withValues(alpha: dark ? .18 : .10)
            : colors.surfaceContainerHighest.withValues(alpha: .55),
        disabledForegroundColor: colors.onSurface.withValues(alpha: .38),
        disabledBackgroundColor: colors.onSurface.withValues(alpha: .04),
        side: BorderSide(
          color: enabled
              ? (_play ? colors.primary : colors.outlineVariant).withValues(
                  alpha: _play ? .18 : .60,
                )
              : colors.onSurface.withValues(alpha: .08),
        ),
        shape: const StadiumBorder(),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        minimumSize: const Size(0, 40),
        tapTargetSize: MaterialTapTargetSize.padded,
        iconSize: 18,
        textStyle: theme.textTheme.labelLarge?.copyWith(
          fontWeight: FontWeight.w600,
        ),
      ),
      icon: Icon(_play ? Icons.play_arrow_rounded : Icons.queue_music_rounded),
      label: Text(label),
    );
  }
}
