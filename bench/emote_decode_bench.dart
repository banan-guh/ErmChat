// Group: emote decode.
//
// Run: flutter test bench/emote_decode_bench.dart
//
// Decodes the real fixture emotes in test/fixtures with the production
// decodeEmoteBytes pipeline: sniff, engine codec, every frame materialized.
// Reports ms per decode, ms per frame and the RGBA budget the returned
// frames hold. Frames are disposed after each decode so the run measures
// steady state, not growth.
//
// The engine image codec is native and shared with a release build, but
// this harness is the desktop flutter_tester VM. It cannot tell you device
// codec cost, GPU texture memory, upload cost or paint cost. The memory
// figure is width x height x 4 per frame, not what Skia's allocator keeps.
// No static webp exists in the tree. The static path is measured on the
// real 96x96 emote PNG, plus one large static webp for pixel scaling.
//
// The streaming test mirrors runtime playback, what a live animated emote
// actually does: one codec, one frame decoded per tick, the previous frame
// disposed, two frames held. It reports per-frame decode cost, the CPU
// rate that implies at the emote's authored fps, and the memory held. The
// predecode test above reports the one-time cost and the all-frames memory
// for the same fixture, so the two emote strategies compare on one table.
// The targetWidth variant measures both strategies at display scale, the
// size the chat actually shows.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:ermchat/widgets/emote_decode.dart';
import 'package:flutter_test/flutter_test.dart';

import 'stats.dart';

const _reps = 30;

const _fixtures = [
  ('static.png', 'assets/erm_emote.png'),
  ('webp.static.large', 'assets/intro/emote_settings.webp'),
  ('webp.animated', 'test/fixtures/7tv_kiss_2x.webp'),
  ('webp.large', 'test/fixtures/7tv_transparent_4x.webp'),
  ('gif.animated', 'test/fixtures/7tv_kiss_2x.gif'),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('emote decode bench', () async {
    printGroupHeader('emote', 'flutter test bench/emote_decode_bench.dart');
    for (final (label, path) in _fixtures) {
      final bytes = File(path).readAsBytesSync();
      final format = sniffEmoteFormat(bytes);
      final stats = Stats();
      var frames = 0;
      var width = 0;
      var height = 0;
      var bytesPerEmote = 0;

      Future<void> once({required bool timed}) async {
        final sw = Stopwatch()..start();
        final data = await decodeEmoteBytes(bytes);
        sw.stop();
        if (timed) stats.addMicros(sw.elapsedMicroseconds);
        frames = data.frames.length;
        width = data.frames.first.width;
        height = data.frames.first.height;
        bytesPerEmote = 0;
        for (final frame in data.frames) {
          bytesPerEmote += frame.width * frame.height * 4;
          frame.dispose();
        }
      }

      await once(timed: false);
      for (var i = 0; i < _reps; i++) {
        await once(timed: true);
      }
      stats.printLine(
        'emote',
        'decode.$label',
        extra: 'format=${format.name} frames=$frames dims=${width}x$height sourceBytes=${bytes.length}',
      );
      // ignore: avoid_print
      print(
        'emote memory.$label mbPerEmote=${(bytesPerEmote / 1048576).toStringAsFixed(2)} '
        'kbPerFrame=${(bytesPerEmote / frames / 1024).toStringAsFixed(0)} '
        'webpAnmf=${webpIsAnimated(bytes)}',
      );
    }
  });

  test('emote streaming bench', () async {
    printGroupHeader('emote', 'flutter test bench/emote_decode_bench.dart');
    const streamReps = 120;
    for (final (label, path) in _fixtures) {
      final bytes = File(path).readAsBytesSync();
      // Variants: source scale and, when the emote is bigger than chat
      // shows it, the display scale a chat row requests.
      final probe = await ui.instantiateImageCodec(bytes);
      final frameCount = probe.frameCount;
      final first = await probe.getNextFrame();
      final variants = <(String, int?)>[('source', null)];
      if (first.image.width > 112) variants.add(('display112', 112));
      first.image.dispose();
      probe.dispose();
      if (frameCount < 2) continue;
      for (final (variant, target) in variants) {
        final codec = await ui.instantiateImageCodec(bytes, targetWidth: target);
        var info = await codec.getNextFrame();
        var held = info.image;
        final stats = Stats();
        var durMs = 0;
        for (var i = 0; i < streamReps; i++) {
          final sw = Stopwatch()..start();
          info = await codec.getNextFrame();
          sw.stop();
          stats.addMicros(sw.elapsedMicroseconds);
          durMs += info.duration.inMilliseconds;
          held.dispose();
          held = info.image;
        }
        final fps = durMs > 0 ? streamReps / (durMs / 1000) : 0;
        final kbHeld = held.width * held.height * 4 * 2 / 1024;
        final cpuMsPerSec = stats.meanUs / 1000 * fps;
        stats.printLine(
          'emote',
          'stream.$label.$variant',
          extra:
              'frames=${codec.frameCount} dims=${held.width}x${held.height} '
              'authoredFps=${fps.toStringAsFixed(1)} cpuMsPerSec=${cpuMsPerSec.toStringAsFixed(2)} '
              'kbHeld=${kbHeld.toStringAsFixed(0)}',
        );
        held.dispose();
        codec.dispose();
      }
    }
  });
}
