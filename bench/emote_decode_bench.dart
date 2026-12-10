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
import 'dart:io';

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
}
