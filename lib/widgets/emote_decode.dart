import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

/// Decoded emote frames with per-frame durations. Owned by the shared completer; renderers must not dispose.
class EmoteFrameData {
  EmoteFrameData({required this.frames, required this.durations});

  final List<ui.Image> frames;
  final List<Duration> durations;

  bool get isAnimated => frames.length > 1;

  // Summed once: frame durations are fixed after decode and read every frame.
  late final Duration totalDuration = _sumDurations();

  Duration _sumDurations() {
    var total = Duration.zero;
    for (final d in durations) {
      total += d;
    }
    return total;
  }
}

enum EmoteFormat { gif, webp, other }

/// Sniffs image format from magic bytes. Exposed for tests.
EmoteFormat sniffEmoteFormat(Uint8List bytes) {
  if (bytes.length >= 6 &&
      bytes[0] == 0x47 && // G
      bytes[1] == 0x49 && // I
      bytes[2] == 0x46 && // F
      bytes[3] == 0x38) {
    return EmoteFormat.gif;
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 && // R
      bytes[1] == 0x49 && // I
      bytes[2] == 0x46 && // F
      bytes[3] == 0x46 && // F
      bytes[8] == 0x57 && // W
      bytes[9] == 0x45 && // E
      bytes[10] == 0x42 && // B
      bytes[11] == 0x50) {
    // 'RIFF'....'WEBP'
    return EmoteFormat.webp;
  }
  return EmoteFormat.other;
}

/// Production decode pipeline: sniff, decode, premultiply, emit ui.Image.
Future<EmoteFrameData> decodeEmoteBytes(Uint8List bytes) {
  switch (sniffEmoteFormat(bytes)) {
    case EmoteFormat.gif:
      // GIFs: engine codec handles them correctly. Route native to avoid isolate cost.
      return _decodeWithEngineCodec(bytes);
    case EmoteFormat.webp:
      // Animated WebP decodes correctly in the engine; transparency fallback removed.
      if (webpIsAnimated(bytes)) {
        return _decodeWithEngineCodec(bytes);
      }
      return _decodeStatic(bytes);
    case EmoteFormat.other:
      return _decodeStatic(bytes);
  }
}

/// True when a WebP has an ANMF chunk (animated). Exposed for tests.
bool webpIsAnimated(Uint8List bytes) {
  // RIFF 'WEBP' header (12 bytes) followed by chunks.
  if (bytes.length < 12 ||
      bytes[0] != 0x52 ||
      bytes[1] != 0x49 ||
      bytes[2] != 0x46 ||
      bytes[3] != 0x46 ||
      bytes[8] != 0x57 ||
      bytes[9] != 0x45 ||
      bytes[10] != 0x42 ||
      bytes[11] != 0x50) {
    return false;
  }
  int pos = 12;
  while (pos + 8 <= bytes.length) {
    if (bytes[pos] == 0x41 && // A
        bytes[pos + 1] == 0x4E && // N
        bytes[pos + 2] == 0x4D && // M
        bytes[pos + 3] == 0x46) {
      // F
      return true;
    }
    final chunkSize = bytes[pos + 4] | (bytes[pos + 5] << 8) | (bytes[pos + 6] << 16) | (bytes[pos + 7] << 24);
    if (chunkSize >= bytes.length) return false;
    pos += 8 + chunkSize + (chunkSize & 1);
  }
  return false;
}

/// Decode via the engine codec.
Future<EmoteFrameData> _decodeWithEngineCodec(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final frames = <ui.Image>[];
  final durations = <Duration>[];
  final count = codec.frameCount;
  try {
    for (var i = 0; i < count; i++) {
      final frame = await codec.getNextFrame();
      frames.add(frame.image);
      durations.add(frame.duration);
    }
  } catch (_) {
    for (final f in frames) {
      f.dispose();
    }
    rethrow;
  } finally {
    // Engine codec holds native memory; must dispose here too.
    codec.dispose();
  }
  return EmoteFrameData(frames: frames, durations: durations);
}

Future<EmoteFrameData> _decodeStatic(Uint8List bytes) async {
  // Static images: engine codec is safe (no animated-codec bug).
  final codec = await ui.instantiateImageCodec(bytes);
  try {
    final frame = await codec.getNextFrame();
    return EmoteFrameData(frames: [frame.image], durations: [Duration.zero]);
  } finally {
    codec.dispose();
  }
}
