import 'dart:typed_data';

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
