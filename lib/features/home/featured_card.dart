import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../artwork_tint_builder.dart';

class FeaturedCard extends StatelessWidget {
  const FeaturedCard({
    super.key,
    required this.title,
    required this.count,
    required this.icon,
    required this.subtitle,
    required this.action,
    this.actionIcon = Icons.arrow_forward_rounded,
    required this.cover,
    required this.onTap,
  });

  final String title, subtitle, action;
  final String? count;
  final IconData icon;
  final IconData actionIcon;
  final Uri? cover;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 4),
      clipBehavior: Clip.antiAlias,
      child: LayoutBuilder(
        builder: (context, box) {
          final width = box.maxWidth;
          final artWidth = math.min(width * .5, box.maxHeight * 1.4);
          // Keep the fade beyond the text even at larger accessibility sizes.
          final textWidth = math.max(
            width - artWidth,
            math.min(width * .64, scaler.scale(14) * 10 + 16),
          );
          return Stack(
            fit: StackFit.expand,
            children: [
              _Backdrop(
                cover: cover,
                artWidth: artWidth,
                textEnd: textWidth / width,
              ),
              Material(
                type: MaterialType.transparency,
                child: InkWell(
                  onTap: onTap,
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(16, 16, width - textWidth, 16),
                    child: _content(
                      context,
                      showIcon: textWidth >= scaler.scale(22) * 4 + 48,
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _content(BuildContext context, {required bool showIcon}) {
    final theme = Theme.of(context);
    final styles = theme.textTheme;
    final ink = theme.colorScheme.onSurface;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Row(
          children: [
            if (showIcon) ...[
              Icon(icon, size: 22, color: ink),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: styles.titleLarge?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        if (count case final label?)
          Text(label, maxLines: 1, style: styles.headlineSmall),
        Text(
          subtitle,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: styles.bodyMedium,
        ),
        Row(
          children: [
            Flexible(
              child: Text(
                action,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: styles.labelMedium,
              ),
            ),
            const SizedBox(width: 4),
            Icon(actionIcon, size: 16, color: ink),
          ],
        ),
      ],
    );
  }
}

class _Backdrop extends StatelessWidget {
  const _Backdrop({
    required this.cover,
    required this.artWidth,
    required this.textEnd,
  });

  final Uri? cover;
  final double artWidth, textEnd;

  @override
  Widget build(BuildContext context) => ArtworkTintBuilder(
    cover: cover,
    builder: (context, image, tint) {
      final theme = Theme.of(context);
      final surface = theme.scaffoldBackgroundColor;
      final dark = theme.brightness == Brightness.dark;
      return Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: tint),
          Positioned(
            right: 0,
            top: 0,
            bottom: 0,
            width: artWidth,
            child: image == null
                ? FittedBox(
                    child: Icon(
                      Icons.album_rounded,
                      color: dark ? surface : theme.colorScheme.primary,
                    ),
                  )
                : RawImage(image: image, fit: BoxFit.cover),
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  Color.lerp(surface, tint, .2)!,
                  Color.lerp(surface, tint, dark ? .32 : .38)!,
                  tint.withAlpha(0),
                ],
                stops: [0, textEnd, textEnd + (1 - textEnd) * .48],
              ),
            ),
          ),
        ],
      );
    },
  );
}
