import 'dart:typed_data';
import 'dart:ui' as ui;

/// ANMF frame metadata + bitstream (ALPH + VP8/VP8L subchunks).
class WebpFrameMeta {
  const WebpFrameMeta({
    required this.x,
    required this.y,
    required this.w,
    required this.h,
    required this.durationMs,
    required this.noBlend,
    required this.disposeToBackground,
    required this.bitstream,
  });

  final int x, y, w, h;
  final int durationMs;
  final bool noBlend;
  final bool disposeToBackground;
  final Uint8List bitstream;
}

/// Parsed animated-WebP container: global canvas + per-frame metadata.
class WebpAnimInfo {
  const WebpAnimInfo({
    required this.isAnimated,
    required this.hasAlpha,
    required this.canvasW,
    required this.canvasH,
    required this.bgColor,
    required this.frames,
  });

  final bool isAnimated;
  final bool hasAlpha;
  final int canvasW, canvasH;
  final int bgColor;
  final List<WebpFrameMeta> frames;
}

int _u24(Uint8List b, int o) => (b[o] & 0xff) | ((b[o + 1] & 0xff) << 8) | ((b[o + 2] & 0xff) << 16);

void _writeU24(Uint8List b, int o, int v) {
  b[o] = v & 0xff;
  b[o + 1] = (v >> 8) & 0xff;
  b[o + 2] = (v >> 16) & 0xff;
}

void _writeU32(Uint8List b, int o, int v) {
  b[o] = v & 0xff;
  b[o + 1] = (v >> 8) & 0xff;
  b[o + 2] = (v >> 16) & 0xff;
  b[o + 3] = (v >> 24) & 0xff;
}

/// Parses WebP RIFF for animation metadata. Returns non-animated info if not WebP or no ANMF chunks.
WebpAnimInfo parseWebpAnim(Uint8List bytes) {
  if (bytes.length < 12 ||
      bytes[0] != 0x52 ||
      bytes[1] != 0x49 ||
      bytes[2] != 0x46 ||
      bytes[3] != 0x46 ||
      bytes[8] != 0x57 ||
      bytes[9] != 0x45 ||
      bytes[10] != 0x42 ||
      bytes[11] != 0x50) {
    return const WebpAnimInfo(isAnimated: false, hasAlpha: false, canvasW: 0, canvasH: 0, bgColor: 0, frames: []);
  }
  var hasAlpha = false;
  var isAnimated = false;
  var canvasW = 0;
  var canvasH = 0;
  var bgColor = 0;
  final frames = <WebpFrameMeta>[];
  var pos = 12;
  while (pos + 8 <= bytes.length) {
    final fourcc = String.fromCharCodes(bytes.sublist(pos, pos + 4));
    final size =
        (bytes[pos + 4] & 0xff) |
        ((bytes[pos + 5] & 0xff) << 8) |
        ((bytes[pos + 6] & 0xff) << 16) |
        ((bytes[pos + 7] & 0xff) << 24);
    final bodyStart = pos + 8;
    final bodyEnd = bodyStart + size;
    if (bodyEnd > bytes.length) break;
    if (fourcc == 'VP8X' && size >= 10) {
      hasAlpha = (bytes[bodyStart] & 0x10) != 0;
      canvasW = _u24(bytes, bodyStart + 4) + 1;
      canvasH = _u24(bytes, bodyStart + 7) + 1;
    } else if (fourcc == 'ANIM' && size >= 6) {
      isAnimated = true;
      bgColor =
          bytes[bodyStart] | (bytes[bodyStart + 1] << 8) | (bytes[bodyStart + 2] << 16) | (bytes[bodyStart + 3] << 24);
    } else if (fourcc == 'ANMF' && size >= 16) {
      isAnimated = true;
      // ANMF stores each offset halved: the true coordinate is 2 * value.
      final x = _u24(bytes, bodyStart) * 2;
      final y = _u24(bytes, bodyStart + 3) * 2;
      final w = _u24(bytes, bodyStart + 6) + 1;
      final h = _u24(bytes, bodyStart + 9) + 1;
      final dur = _u24(bytes, bodyStart + 12);
      final flags = bytes[bodyStart + 15];
      final disposeToBackground = (flags & 0x01) != 0;
      // ANMF flags: bit 1 = blending (0=alpha-blend, 1=overwrite).
      final noBlend = ((flags >> 1) & 0x01) != 0;
      // A view keeps the whole bitstream out of the steady-path copy heap.
      final bitstream = Uint8List.sublistView(bytes, bodyStart + 16, bodyEnd);
      frames.add(
        WebpFrameMeta(
          x: x,
          y: y,
          w: w,
          h: h,
          durationMs: dur,
          noBlend: noBlend,
          disposeToBackground: disposeToBackground,
          bitstream: bitstream,
        ),
      );
    }
    if (size >= bytes.length) break;
    pos = bodyEnd + (size & 1);
  }
  return WebpAnimInfo(
    isAnimated: isAnimated,
    hasAlpha: hasAlpha,
    canvasW: canvasW,
    canvasH: canvasH,
    bgColor: bgColor,
    frames: frames,
  );
}

/// Whether [b] contains an ALPH subchunk (frame has its own alpha).
bool _frameHasAlpha(Uint8List b) {
  var p = 0;
  while (p + 8 <= b.length) {
    final fc = String.fromCharCodes(b.sublist(p, p + 4));
    final sz = (b[p + 4] & 0xff) | ((b[p + 5] & 0xff) << 8) | ((b[p + 6] & 0xff) << 16) | ((b[p + 7] & 0xff) << 24);
    if (fc == 'ALPH') return true;
    // The alpha chunk always precedes the bitstream chunk when present.
    if (fc == 'VP8 ' || fc == 'VP8L') return false;
    final end = p + 8 + sz;
    if (end > b.length) break;
    p = end + (sz & 1);
  }
  return false;
}

/// Wraps a frame's ALPH+VP8/VP8L payload in a standalone single-frame WebP for independent decode.
Uint8List buildStandaloneFrameWebp(WebpFrameMeta f) {
  // One buffer sized up front; setRange copies are memcpy without int boxing.
  final fa = _frameHasAlpha(f.bitstream);
  final innerLen = (fa ? 18 : 0) + f.bitstream.length;
  final out = Uint8List(12 + innerLen);
  out[0] = 0x52; // R
  out[1] = 0x49; // I
  out[2] = 0x46; // F
  out[3] = 0x46; // F
  _writeU32(out, 4, 4 + innerLen);
  out[8] = 0x57; // W
  out[9] = 0x45; // E
  out[10] = 0x42; // B
  out[11] = 0x50; // P
  var p = 12;
  if (fa) {
    out[p] = 0x56; // V
    out[p + 1] = 0x50; // P
    out[p + 2] = 0x38; // 8
    out[p + 3] = 0x58; // X
    _writeU32(out, p + 4, 10);
    out[p + 8] = 0x10; // alpha flag
    out[p + 9] = 0;
    out[p + 10] = 0;
    out[p + 11] = 0;
    _writeU24(out, p + 12, f.w - 1);
    _writeU24(out, p + 15, f.h - 1);
    p += 18;
  }
  out.setRange(p, p + f.bitstream.length, f.bitstream);
  return out;
}

/// Composites WebP frames into full-canvas ui.Images using Flutter canvas, implementing blend/dispose rules. Feeds the crash-only fallback when the engine cannot decode animated WebP.
///
/// [composite] holds references only and never disposes; every output is owned by the caller. The streaming methods retain one canvas and own it.
class WebpEngineCompositor {
  WebpEngineCompositor(this.canvasW, this.canvasH);

  final int canvasW;
  final int canvasH;
  ui.Image? _prev;

  /// Retained canvas for the streaming fallback. Owned by the compositor.
  ui.Image? _stream;

  /// Composites [frameBitmap] atop the previous canvas with prior disposal applied. Caller owns the returned image.
  Future<ui.Image> composite(WebpFrameMeta? prevMeta, WebpFrameMeta meta, ui.Image frameBitmap) async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    if (_prev != null) {
      canvas.drawImage(_prev!, ui.Offset.zero, ui.Paint());
      if (prevMeta != null && prevMeta.disposeToBackground) {
        // Dispose-to-background: clear prev frame's rect to transparent.
        final p = ui.Paint()..blendMode = ui.BlendMode.clear;
        canvas.drawRect(
          ui.Rect.fromLTWH(prevMeta.x.toDouble(), prevMeta.y.toDouble(), prevMeta.w.toDouble(), prevMeta.h.toDouble()),
          p,
        );
      }
    }
    final paint = ui.Paint()..blendMode = meta.noBlend ? ui.BlendMode.src : ui.BlendMode.srcOver;
    canvas.drawImage(frameBitmap, ui.Offset(meta.x.toDouble(), meta.y.toDouble()), paint);
    final image = await recorder.endRecording().toImage(canvasW, canvasH);
    _prev = image;
    return image;
  }

  /// Seeds the streaming canvas with the engine's last good frame. The
  /// compositor takes ownership; the caller must not dispose [canvas].
  void seedStream(ui.Image canvas) {
    _stream?.dispose();
    _prev = canvas;
    _stream = canvas;
  }

  /// Composites one frame onto the retained streaming canvas and frees the
  /// previous one. The returned image is the retained canvas: clone it to
  /// display, but never dispose it. The compositor frees it on the next tick.
  Future<ui.Image> compositeStream(WebpFrameMeta? prevMeta, WebpFrameMeta meta, ui.Image frameBitmap) async {
    final out = await composite(prevMeta, meta, frameBitmap);
    final old = _stream;
    _stream = out;
    if (old != null && !identical(old, out)) old.dispose();
    return out;
  }

  /// Frees the retained streaming canvas so the next composite starts blank.
  /// Call at a loop wrap and on teardown.
  void resetStream() {
    final canvas = _stream;
    _stream = null;
    if (identical(_prev, canvas)) _prev = null;
    canvas?.dispose();
  }
}
