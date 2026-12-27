import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../artwork_tint.dart';

class FeaturedCard extends StatelessWidget {
  const FeaturedCard({
    super.key,
    required this.title,
    required this.count,
    required this.icon,
    required this.subtitle,
    required this.action,
    required this.cover,
    required this.onTap,
  });

  final String title, subtitle, action;
  final String? count;
  final IconData icon;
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
                key: ValueKey(cover),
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
            Icon(Icons.arrow_forward_rounded, size: 16, color: ink),
          ],
        ),
      ],
    );
  }
}

// Keyed by URI so a refresh or sign-out also retires the previous image and tint.
class _Backdrop extends StatefulWidget {
  const _Backdrop({
    super.key,
    required this.cover,
    required this.artWidth,
    required this.textEnd,
  });

  final Uri? cover;
  final double artWidth, textEnd;

  @override
  State<_Backdrop> createState() => _BackdropState();
}

class _BackdropState extends State<_Backdrop> {
  ImageStream? _stream;
  late final ImageStreamListener _listener;
  ImageInfo? _cover;
  Color _tint = artworkMint;

  @override
  void initState() {
    super.initState();
    final uri = widget.cover;
    if (uri == null) return;
    _stream = ResizeImage(
      NetworkImage(uri.toString()),
      width: 300,
    ).resolve(ImageConfiguration.empty);
    _listener = ImageStreamListener(
      (info, _) {
        _detach();
        unawaited(_show(info));
      },
      onError: (_, _) => _detach(),
      reportErrors: false,
    );
    _stream!.addListener(_listener);
  }

  void _detach() {
    _stream?.removeListener(_listener);
    _stream = null;
  }

  Future<void> _show(ImageInfo info) async {
    Color tint;
    try {
      tint = await sampleArtworkTint(info.image);
    } catch (_) {
      // The cover can still be painted when pixel readback fails.
      tint = artworkMint;
    }
    if (!mounted) {
      info.dispose();
      return;
    }
    setState(() {
      _cover = info;
      _tint = tint;
    });
  }

  @override
  void dispose() {
    _detach();
    _cover?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final surface = theme.scaffoldBackgroundColor;
    final dark = theme.brightness == Brightness.dark;
    return Stack(
      fit: StackFit.expand,
      children: [
        ColoredBox(color: _tint),
        Positioned(
          right: 0,
          top: 0,
          bottom: 0,
          width: widget.artWidth,
          child: _cover == null
              ? FittedBox(
                  child: Icon(
                    Icons.album_rounded,
                    color: dark ? surface : theme.colorScheme.primary,
                  ),
                )
              : RawImage(image: _cover!.image, fit: BoxFit.cover),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: [
                Color.lerp(surface, _tint, .2)!,
                Color.lerp(surface, _tint, dark ? .32 : .38)!,
                _tint.withAlpha(0),
              ],
              stops: [
                0,
                widget.textEnd,
                widget.textEnd + (1 - widget.textEnd) * .48,
              ],
            ),
          ),
        ),
      ],
    );
  }
}
