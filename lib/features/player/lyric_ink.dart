import 'package:material_ui/material_ui.dart';

/// Choose opaque text against the surface actually behind the lyrics (which
/// can differ from ColorScheme.surface). Do not dim text with opacity masks.
class LyricInk {
  const LyricInk(this.sung, this.rest);
  final Color sung, rest;
  // Some mid-tone / high-contrast palettes leave only one usable ink color.
  // A swept underline still marks progress without sacrificing legibility.
  bool get needsUnderline {
    final a = sung.computeLuminance() + .05, b = rest.computeLuminance() + .05;
    return (a > b ? a / b : b / a) < 1.35;
  }

  factory LyricInk.of(BuildContext context) {
    final theme = Theme.of(context), scheme = theme.colorScheme;
    final background = Color.alphaBlend(
      theme.scaffoldBackgroundColor,
      scheme.surface.withValues(alpha: 1),
    );
    return LyricInk.against(
      background,
      scheme.primary,
      scheme.onSurfaceVariant,
      highContrast: MediaQuery.highContrastOf(context),
    );
  }
  factory LyricInk.against(
    Color background,
    Color accent,
    Color secondary, {
    bool highContrast = false,
  }) {
    final l = background.computeLuminance();
    double ratio(Color c) {
      final v = c.computeLuminance();
      return v > l ? (v + .05) / (l + .05) : (l + .05) / (v + .05);
    }

    final solid = ratio(Colors.white) > ratio(Colors.black)
        ? Colors.white
        : Colors.black;
    Color readable(Color preferred, double floor) {
      final c = Color.alphaBlend(preferred, background);
      if (ratio(c) >= floor) return c;
      if (ratio(solid) <= floor) return solid;
      var lo = 0.0, hi = 1.0;
      for (var i = 0; i < 10; i++) {
        final mid = (lo + hi) / 2;
        if (ratio(Color.lerp(c, solid, mid)!) >= floor) {
          hi = mid;
        } else {
          lo = mid;
        }
      }
      return Color.lerp(c, solid, hi)!;
    }

    return LyricInk(
      readable(accent, 7),
      readable(Color.lerp(background, secondary, .72)!, highContrast ? 7 : 4.5),
    );
  }
}
