import 'dart:math';

import 'package:material_ui/material_ui.dart';

import 'models/highlight_state.dart';

/// The `Color` value type is a shared domain type used by the kernel, models,
/// and pipeline. Re-export it so pipeline code depends on this leaf instead of
/// importing a rendering library directly.
export 'dart:ui' show Color;

const _officialColors = [
  '#FF0000',
  '#0000FF',
  '#008000',
  '#B22222',
  '#FF7F50',
  '#9ACD32',
  '#FF4500',
  '#2E8B57',
  '#DAA520',
  '#D2691E',
  '#5F9EA0',
  '#1E90FF',
  '#FF69B4',
  '#8A2BE2',
  '#00FF7F',
];

/// Announcement banner colors mapped from msg-param-color tag values.
/// PRIMARY/PURPLE is muted toward dankchat sub purple (S~0.47): same hue
/// at 60% saturation so row tints stay calm after contrast equalization.
/// Accent for stream started/ended rows: Twitch purple, kept apart from
/// [announcementColors] so the two can diverge.
const streamAccent = Color(0xFF7C47D1);

const announcementColors = <String, Color>{
  'PRIMARY': Color(0xFF7C47D1),
  'BLUE': Color(0xFF1F69FF),
  'GREEN': Color(0xFF00C853),
  'ORANGE': Color(0xFFFF6F00),
  'PURPLE': Color(0xFF7C47D1),
};

/// Banner color for a msg-param-color value, or null if unknown.
Color? announcementColorFor(String? value) {
  if (value == null) return null;
  return announcementColors[value.toUpperCase()];
}

String pickColor(String username) {
  final hash = username.codeUnits.fold(0, (h, c) => h * 31 + c);
  return _officialColors[hash.abs() % _officialColors.length];
}

/// Normalized colors by name and background, oldest first so the first key is
/// the eviction candidate. Rows rebuild often and the normalization runs
/// pow/sin, so one parse per distinct sender color lasts a session.
final _normalizedColors = <(String, Color), Color>{};
const _normalizedColorsKept = 512;

Color? parseColor(String? color, {Color? background}) {
  if (color == null || color.length != 7 || !color.startsWith('#')) return null;
  if (background == null) {
    final value = int.tryParse(color.replaceFirst('#', '0xff'));
    return value == null ? null : Color(value);
  }
  // Hit path skips the string replace and int parse: rows rebuild asking
  // for the same few sender colors on one surface.
  final key = (color, background);
  final cached = _normalizedColors.remove(key);
  if (cached != null) {
    _normalizedColors[key] = cached;
    return cached;
  }
  final value = int.tryParse(color.replaceFirst('#', '0xff'));
  if (value == null) return null;
  final normalized = _normalizeColor(Color(value), background);
  _normalizedColors[key] = normalized;
  if (_normalizedColors.length > _normalizedColorsKept) {
    _normalizedColors.remove(_normalizedColors.keys.first);
  }
  return normalized;
}

double _luminance(Color c) {
  double r = c.r;
  double g = c.g;
  double b = c.b;
  r = r <= 0.03928 ? r / 12.92 : (pow((r + 0.055) / 1.055, 2.4) as double);
  g = g <= 0.03928 ? g / 12.92 : (pow((g + 0.055) / 1.055, 2.4) as double);
  b = b <= 0.03928 ? b / 12.92 : (pow((b + 0.055) / 1.055, 2.4) as double);
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

Color _normalizeColor(Color color, Color background) {
  final hsl = HSLColor.fromColor(color);
  final hue = hsl.hue;
  final saturation = hsl.saturation;
  double lightness = hsl.lightness;

  final isLight = _luminance(background) > 0.5;
  final huePercentage = hue / 360.0;

  if (isLight) {
    if (lightness > 0.5) {
      lightness = 0.5;
    }
    if (lightness > 0.4 && huePercentage >= 0.1 && huePercentage <= 0.33333) {
      lightness -= sin((huePercentage - 0.1) / (0.33333 - 0.1) * pi) * saturation * 0.4;
    }
  } else {
    if (lightness < 0.5) {
      lightness = 0.5;
    }
    if (lightness < 0.6 && huePercentage >= 0.54444 && huePercentage <= 0.83333) {
      lightness += sin((huePercentage - 0.54444) / (0.83333 - 0.54444) * pi) * saturation * 0.4;
    }
  }

  lightness = lightness.clamp(0.0, 1.0);
  return HSLColor.fromAHSL(1, hue, saturation, lightness).toColor();
}

/// Perceptual brightness of [c] in 0..1. Unlike linear [_luminance] (which
/// over-weights green and makes reds/purples look brighter than they measure),
/// this sqrt-weighted metric tracks how bright a hue actually reads, so a
/// saturated red or purple is scored as bright as it looks.
double brightness(Color c) {
  final r = c.r;
  final g = c.g;
  final b = c.b;
  return sqrt(0.299 * r * r + 0.587 * g * g + 0.114 * b * b);
}

/// Global strength of equalized highlight tints. The anchor hue is lifted to
/// this fraction of its natural contrast so highlights read evenly without
/// blowing out at high opacity.
const _highlightStrength = 0.8;

/// Shift [color]'s HSL lightness so its blended _luminance distance from
/// [surface] matches [anchor]'s. Equalizes perceived contrast across hues
/// (the highlight-tint analogue of [_normalizeColor] for text). Hue and
/// saturation are preserved; only lightness moves.
Color matchTintContrast(Color color, Color surface, Color anchor, {double strength = _highlightStrength}) {
  assert(strength > 0 && strength <= 1, 'strength must be in (0, 1]');
  final bgLum = brightness(surface);
  final target = (brightness(anchor) - bgLum).abs() * strength;
  if (target <= 1e-4) return color;

  final hsl = HSLColor.fromColor(color);
  final hue = hsl.hue;
  final saturation = hsl.saturation;
  // On a light background, more contrast means a darker tint; on a dark
  // background, a lighter tint.
  final lightenForContrast = bgLum < 0.5;

  double lo = 0.0;
  double hi = 1.0;
  Color best = color;
  for (var i = 0; i < 16; i++) {
    final mid = (lo + hi) / 2;
    final candidate = HSLColor.fromAHSL(1, hue, saturation, mid).toColor();
    final delta = (brightness(candidate) - bgLum).abs();
    best = candidate;
    if ((delta - target).abs() < 1e-4) break;
    if (delta < target) {
      // Need more contrast: move lightness toward the contrast-increasing end.
      if (lightenForContrast) {
        lo = mid;
      } else {
        hi = mid;
      }
    } else {
      if (lightenForContrast) {
        hi = mid;
      } else {
        lo = mid;
      }
    }
  }
  return best;
}

/// [surface] with a system row's [accent] tinted over it at [opacity]. Blue
/// and purple hues read louder than they measure, so they are damped more.
/// Row rebuilds ask for the same few, so one entry per inputs lasts.
final _accentTints = <(Color, Color, double), Color>{};
const _accentTintsKept = 128;

Color accentRowColor(Color accent, Color surface, double opacity) {
  final key = (accent, surface, opacity);
  final cached = _accentTints.remove(key);
  if (cached != null) {
    _accentTints[key] = cached;
    return cached;
  }
  final tint = _accentRowTint(accent, surface, opacity);
  _accentTints[key] = tint;
  if (_accentTints.length > _accentTintsKept) _accentTints.remove(_accentTints.keys.first);
  return tint;
}

Color _accentRowTint(Color accent, Color surface, double opacity) {
  final hue = HSLColor.fromColor(accent).hue;
  final strength = (hue >= 210 && hue <= 300) ? _highlightStrength * 0.85 : _highlightStrength;
  final tint = matchTintContrast(accent, surface, highlightAnchor(surface), strength: strength);
  return Color.alphaBlend(tint.withValues(alpha: opacity), surface);
}

/// Built-in highlight palette, dark then light themes. Order:
/// mention/red, redemption/teal, elevated/gold, first-message/green,
/// automod/blue.
const _highlightPaletteDark = <Color>[
  Color(0xFF8C3A3B),
  Color(0xFF00606B),
  Color(0xFF6B5800),
  Color(0xFF3A6600),
  Color(0xFF1F4E8C),
];
const _highlightPaletteLight = <Color>[
  Color(0xFFCF5050),
  Color(0xFF458B93),
  Color(0xFFB08D2A),
  Color(0xFF558B2F),
  Color(0xFF4A7FBF),
];

/// Built-in highlight color with the strongest perceived contrast against
/// [surface]. Used as the contrast anchor when equalizing so no highlight is
/// dulled below its natural vividness (everything else is lifted up to it).
/// Surfaces are few per session, so one entry per surface lasts.
final _highlightAnchors = <Color, Color>{};
const _highlightAnchorsKept = 64;

Color highlightAnchor(Color surface) {
  final cached = _highlightAnchors.remove(surface);
  if (cached != null) {
    _highlightAnchors[surface] = cached;
    return cached;
  }
  final anchor = _findHighlightAnchor(surface);
  _highlightAnchors[surface] = anchor;
  if (_highlightAnchors.length > _highlightAnchorsKept) _highlightAnchors.remove(_highlightAnchors.keys.first);
  return anchor;
}

Color _findHighlightAnchor(Color surface) {
  final bg = brightness(surface);
  final palette = bg < 0.5 ? _highlightPaletteDark : _highlightPaletteLight;
  Color best = palette.first;
  var bestDist = (brightness(best) - bg).abs();
  for (final c in palette.skip(1)) {
    final d = (brightness(c) - bg).abs();
    if (d > bestDist) {
      bestDist = d;
      best = c;
    }
  }
  return best;
}

/// Row tint for [state]: the custom rule color wins, else the per-type palette
/// entry. Every base is contrast-equalized to the vivid anchor so the blend
/// reads with the same perceived contrast against [surface] at any [opacity].
Color highlightRowColor(HighlightState state, Color surface, {double opacity = 1.0}) {
  opacity = opacity.clamp(0.0, 1.0);
  final key = (state.customColor, state.tintPrimary, surface, opacity);
  final cached = _rowTints.remove(key);
  if (cached != null) {
    _rowTints[key] = cached;
    return cached;
  }
  final tint = _highlightRowTint(state, surface, opacity);
  _rowTints[key] = tint;
  if (_rowTints.length > _rowTintsKept) _rowTints.remove(_rowTints.keys.first);
  return tint;
}

/// Tints by the inputs that decide them. The equalizing search runs a 16-step
/// loop, and every highlighted row rebuild asks for the same few.
final _rowTints = <(Color?, HighlightType, Color, double), Color>{};
const _rowTintsKept = 512;

Color _highlightRowTint(HighlightState state, Color surface, double opacity) {
  final isDark = brightness(surface) < 0.5;
  final palette = isDark ? _highlightPaletteDark : _highlightPaletteLight;
  final anchor = highlightAnchor(surface);
  final base =
      state.customColor ??
      switch (state.tintPrimary) {
        HighlightType.username ||
        HighlightType.reply ||
        HighlightType.user ||
        HighlightType.badge ||
        HighlightType.tint ||
        HighlightType.custom => palette[0],
        HighlightType.redemption => palette[1],
        HighlightType.elevated => palette[2],
        HighlightType.firstMsg => palette[3],
        HighlightType.automod => palette[4],
      };
  final tint = matchTintContrast(base, surface, anchor);
  return Color.alphaBlend(tint.withValues(alpha: opacity), surface);
}
