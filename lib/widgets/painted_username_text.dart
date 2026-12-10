import 'dart:ui' as ui show Image, Picture, PictureRecorder;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'seven_tv_paint_service.dart';

/// Shadows are immutable and catalog paints are shared, so one list per paint
/// serves every name wearing it. The expando drops it with the paint.
final Expando<List<Shadow>> _shadowCache = Expando<List<Shadow>>();

/// Flutter text shadows for [paint], reversed so the API's first shadow sits
/// on top as CSS draws it. Parallel draws skip the chain's outer halo growth.
/// The returned list is shared, so callers must not mutate it.
List<Shadow> paintTextShadows(SevenTvPaint paint) {
  final cached = _shadowCache[paint];
  if (cached != null) return cached;
  return _shadowCache[paint] = [
    for (final shadow in paint.shadows.reversed)
      Shadow(
        color: shadow.color,
        offset: Offset(shadow.offsetX, shadow.offsetY),
        blurRadius: _flutterBlur(shadow.blur),
      ),
  ];
}

/// CSS drop-shadow blur radius -> Flutter [Shadow.blurRadius] with the same
/// Gaussian sigma (CSS uses radius/2, Flutter radius*0.57735+0.5).
double _flutterBlur(double radius) => radius <= 1 ? 0 : (radius - 1) * 0.8660254037844386;

/// Username filled with a gradient or image 7TV paint. Paints one paragraph
/// whose foreground carries the shader, so no ShaderMask layer and no
/// shadow underlay. Solid paints never reach here: they ride a TextSpan.
class PaintedUsernameText extends StatefulWidget {
  final SevenTvPaintService service;
  final SevenTvPaint paint;
  final String text;

  /// Font size/weight only; color comes from the paint or [fallbackColor].
  final TextStyle baseStyle;
  final Color fallbackColor;

  /// Name color under transparent fills, 7TV's background-color: currentColor.
  final Color baseColor;

  const PaintedUsernameText({
    super.key,
    required this.service,
    required this.paint,
    required this.text,
    required this.baseStyle,
    required this.fallbackColor,
    required this.baseColor,
  });

  @override
  State<PaintedUsernameText> createState() => _PaintedUsernameTextState();
}

class _PaintedUsernameTextState extends State<PaintedUsernameText> {
  _NamePainter? _painter;

  @override
  void dispose() {
    _painter?.disposePainter();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // The texture tick repaints the name alone while the row is on screen.
    // Its first frame lands on that same tick, so no rebuild is needed.
    final ticker = TickerMode.valuesOf(context).enabled ? widget.service.frameTicker(widget.paint) : null;
    final style = DefaultTextStyle.of(context).style.merge(widget.baseStyle);
    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final size = _measure(style, textDirection, textScaler);
    final shadows = paintTextShadows(widget.paint);
    // Row rebuilds are frequent in fast chats. Reusing the painter keeps the
    // ticker subscription (and the paragraph) stable across them.
    var painter = _painter;
    if (painter == null ||
        !painter.reusable(
          service: widget.service,
          namePaint: widget.paint,
          text: widget.text,
          style: style,
          fallbackColor: widget.fallbackColor,
          baseColor: widget.baseColor,
          shadows: shadows,
          textDirection: textDirection,
          textScaler: textScaler,
          ticker: ticker,
        )) {
      painter = _NamePainter(
        service: widget.service,
        namePaint: widget.paint,
        text: widget.text,
        style: style,
        fallbackColor: widget.fallbackColor,
        baseColor: widget.baseColor,
        shadows: shadows,
        textDirection: textDirection,
        textScaler: textScaler,
        ticker: ticker,
      );
      // The build replaces the attached painter, so release the old paragraph
      // now instead of waiting for GC.
      _painter?.disposePainter();
      _painter = painter;
    }
    // A paragraph paints at its parent offset without moving the canvas, so
    // a foreground shader would sit at the row origin and show only its end
    // stops. CustomPaint translates first, aligning the shader with the name.
    // The boundary keeps emote frames in the row from re-rasterizing the
    // shader and shadows; a ticker repaints this layer only.
    final Widget name = RepaintBoundary(
      child: CustomPaint(size: size, painter: painter),
    );
    return Semantics(label: widget.text, child: name);
  }

  // Measured sizes by text, style and scaler: a texture revision rebuilds the
  // name but never changes its size.
  static final _sizes = <(String, TextStyle, TextDirection, TextScaler), Size>{};

  Size _measure(TextStyle style, TextDirection textDirection, TextScaler textScaler) {
    final key = (widget.text, style, textDirection, textScaler);
    final known = _sizes[key];
    if (known != null) return known;
    final painter = TextPainter(
      text: TextSpan(text: widget.text, style: style),
      textDirection: textDirection,
      textScaler: textScaler,
    )..layout();
    final size = painter.size;
    painter.dispose();
    if (_sizes.length >= 512) _sizes.clear();
    return _sizes[key] = size;
  }
}

/// Paints the name with the paint's current shader, read at paint time so
/// an animated texture advances through [repaint] without a rebuild.
class _NamePainter extends CustomPainter {
  _NamePainter({
    required this.service,
    required this.namePaint,
    required this.text,
    required this.style,
    required this.fallbackColor,
    required this.baseColor,
    required this.shadows,
    required this.textDirection,
    required this.textScaler,
    required this.ticker,
  }) : _animated = namePaint.layers.firstOrNull is SevenTvImagePaintLayer,
       super(repaint: ticker);

  final SevenTvPaintService service;
  final SevenTvPaint namePaint;
  final String text;
  final TextStyle style;
  final Color fallbackColor;
  final Color baseColor;
  final List<Shadow> shadows;
  final TextDirection textDirection;
  final TextScaler textScaler;
  final ValueListenable<ui.Image?>? ticker;

  /// Whether a rebuild with the same inputs can keep this painter, and with
  /// it the ticker subscription, instead of detaching and re-adding.
  bool reusable({
    required SevenTvPaintService service,
    required SevenTvPaint namePaint,
    required String text,
    required TextStyle style,
    required Color fallbackColor,
    required Color baseColor,
    required List<Shadow> shadows,
    required TextDirection textDirection,
    required TextScaler textScaler,
    required Listenable? ticker,
  }) =>
      identical(this.service, service) &&
      identical(this.namePaint, namePaint) &&
      this.text == text &&
      this.style == style &&
      this.fallbackColor == fallbackColor &&
      this.baseColor == baseColor &&
      identical(this.shadows, shadows) &&
      this.textDirection == textDirection &&
      this.textScaler == textScaler &&
      identical(this.ticker, ticker);

  /// Only image paints advance a shader on the ticker. Other shaders depend
  /// solely on the paint and size, both fixed for this painter's lifetime.
  final bool _animated;

  Shader? _staticShader;
  Size? _shaderSize;

  // Pre-laid-out content. The frame shader never flows through a paragraph:
  // the mask, shadow and base pictures are recorded once, then each frame
  // draws them with the frame's shader. Nothing here lays out inside paint().
  TextPainter? _fallbackPainter;
  ui.Picture? _maskPicture;
  ui.Picture? _shadowPicture;
  ui.Picture? _basePicture;

  /// Records [text] once in [style]; the caller draws the picture per frame.
  ui.Picture _record(TextStyle recordStyle) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: recordStyle),
      textDirection: textDirection,
      textScaler: textScaler,
    )..layout();
    final recorder = ui.PictureRecorder();
    painter.paint(Canvas(recorder), Offset.zero);
    painter.dispose();
    return recorder.endRecording();
  }

  /// Releases the cached paragraph and pictures when this painter is replaced
  /// or its owning widget disposes.
  void disposePainter() {
    _fallbackPainter?.dispose();
    _fallbackPainter = null;
    _maskPicture?.dispose();
    _maskPicture = null;
    _shadowPicture?.dispose();
    _shadowPicture = null;
    _basePicture?.dispose();
    _basePicture = null;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final Shader? shader;
    if (_animated || _shaderSize != size) {
      shader = service.shaderFor(namePaint, size);
      if (!_animated) {
        _staticShader = shader;
        _shaderSize = size;
      }
    } else {
      shader = _staticShader;
    }

    if (shader == null) {
      final painter = _fallbackPainter ??= TextPainter(textDirection: textDirection, textScaler: textScaler)
        ..text = TextSpan(
          text: text,
          style: style.copyWith(color: fallbackColor, shadows: shadows.isEmpty ? null : shadows),
        )
        ..layout();
      painter.paint(canvas, Offset.zero);
      return;
    }
    // Shadows sit under the name in their own colors, as in the paragraph
    // path; the base shows through transparent fill like 7TV's background.
    if (shadows.isNotEmpty) {
      _shadowPicture ??= _record(style.copyWith(color: const Color(0x00000000), shadows: shadows));
      canvas.drawPicture(_shadowPicture!);
    }
    _basePicture ??= _record(style.copyWith(color: baseColor));
    canvas.drawPicture(_basePicture!);
    // The mask carries the glyph shape; the frame shader fills it. One layer
    // per animated frame replaces one paragraph layout per animated frame.
    _maskPicture ??= _record(style.copyWith(color: const Color(0xFFFFFFFF)));
    final bounds = Offset.zero & size;
    canvas.saveLayer(bounds, Paint());
    canvas.drawPicture(_maskPicture!);
    canvas.drawRect(
      bounds,
      Paint()
        ..shader = shader
        ..blendMode = BlendMode.srcIn,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_NamePainter old) =>
      old.namePaint != namePaint ||
      old.text != text ||
      old.style != style ||
      old.fallbackColor != fallbackColor ||
      old.baseColor != baseColor ||
      old.textDirection != textDirection ||
      old.textScaler != textScaler;
}
