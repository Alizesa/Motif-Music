import 'dart:async';

import 'package:flutter/rendering.dart' show OverflowBoxFit;
import 'package:material_ui/material_ui.dart';

/// Keep the title's moving area independent of the stationary heart button.
class PlayerTrackTitle extends StatelessWidget {
  const PlayerTrackTitle(this.title, {super.key});
  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = theme.textTheme.headlineSmall!.copyWith(
      color: theme.colorScheme.onSurface,
      fontWeight: FontWeight.w600,
      height: 1.2,
    );
    final text = Text(
      title,
      style: style,
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.ellipsis,
    );
    if (MediaQuery.disableAnimationsOf(context) ||
        !TickerMode.valuesOf(context).enabled) {
      return text;
    }
    return LayoutBuilder(
      builder: (context, bounds) {
        final width = TextPainter.computeWidth(
          text: TextSpan(text: title, style: style),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          locale: Localizations.maybeLocaleOf(context),
          maxLines: 1,
        );
        if (width <= bounds.maxWidth) return text;
        return _Marquee(
          key: ValueKey((title, width, bounds.maxWidth)),
          text: text,
          width: width,
        );
      },
    );
  }
}

class _Marquee extends StatefulWidget {
  const _Marquee({required super.key, required this.text, required this.width});
  final Text text;
  final double width;

  @override
  State<_Marquee> createState() => _MarqueeState();
}

class _MarqueeState extends State<_Marquee>
    with SingleTickerProviderStateMixin {
  static const _gap = 40.0;
  static const _pixelsPerSecond = 36;
  late final _controller = AnimationController(
    vsync: this,
    duration: Duration(
      milliseconds: ((widget.width + _gap) * 1000 / _pixelsPerSecond).round(),
    ),
  );
  late Timer _pause;

  @override
  void initState() {
    super.initState();
    _controller.addStatusListener((status) {
      if (status == AnimationStatus.completed) _schedule();
    });
    _schedule();
  }

  void _schedule() {
    _pause = Timer(const Duration(milliseconds: 1800), () {
      _controller.forward(from: 0);
    });
  }

  @override
  void dispose() {
    _pause.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: const LinearGradient(
        colors: [Colors.white, Colors.transparent],
        stops: [.92, 1],
      ).createShader,
      child: ClipRect(
        child: OverflowBox(
          alignment: Alignment.centerLeft,
          fit: OverflowBoxFit.deferToChild,
          minWidth: 0,
          maxWidth: double.infinity,
          child: SlideTransition(
            position: _controller.drive(
              Tween(begin: Offset.zero, end: const Offset(-.5, 0)),
            ),
            // Two equal runs make the end and start of each lap identical.
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                widget.text,
                const SizedBox(width: _gap),
                ExcludeSemantics(child: widget.text),
                const SizedBox(width: _gap),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
