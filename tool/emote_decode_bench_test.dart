// Emote decode cost bench: engine decode vs pure-Dart compositor fallback.
//
// Run: flutter test --no-pub -r expanded tool/emote_decode_bench_test.dart
//
// Uses the REAL fixtures in test/fixtures through the REAL production
// path (decodeEmoteBytes). The fallback section drives the same public
// pieces the private fallback uses (parseWebpAnim,
// buildStandaloneFrameWebp, WebpEngineCompositor) frame by frame.
// The fixture table also prints per-fixture cycle bytes for cap math.
//
// Method:
// * Cold: first decode of each fixture after process start (engine fresh).
// * Warm: interleaved rounds (A B C D A B C D ...) so turbo drift hits
//   every fixture equally. Median + MAD + min/max reported, no assertions.
// * Concurrent: Future.wait of K decodes of the same bytes; fps counts
//   decoded frames per wall second.
// * Memory: decoded-frame bytes (sum w*h*4) plus ProcessInfo.currentRss
//   delta across a run that retains N animated emotes, then disposes.
// * Load: /proc/loadavg + nproc sampled before/after each section.
// * Absolute ms are PC-only; only deltas between runs on this PC matter.

// ignore_for_file: invalid_use_of_visible_for_testing_member, avoid_print

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ermchat/util/webp_anim.dart';
import 'package:ermchat/widgets/emote_decode.dart';
import 'package:flutter_test/flutter_test.dart';

const _fixtures = [
  'test/fixtures/7tv_kiss_2x.gif',
  'test/fixtures/7tv_kiss_2x.webp',
  'test/fixtures/7tv_boink_2x.webp',
  'test/fixtures/7tv_uneven_2x.webp',
  'test/fixtures/7tv_transparent_2x.webp',
];

const _warmupDecodes = 2;
const _rounds = 7;
const _concurrentKs = [1, 4];
const _concurrentReps = 3;
const _retainN = 12;

String _loadLine() {
  try {
    final load = File('/proc/loadavg').readAsStringSync().trim();
    return 'loadavg=$load nproc=${Platform.numberOfProcessors}';
  } on Object {
    return 'loadavg=unavailable nproc=${Platform.numberOfProcessors}';
  }
}

double _median(List<double> xs) {
  final s = List.of(xs)..sort();
  final n = s.length;
  if (n.isOdd) return s[n ~/ 2];
  return (s[n ~/ 2 - 1] + s[n ~/ 2]) / 2;
}

double _mad(List<double> xs, double med) {
  final dev = [for (final x in xs) (x - med).abs()]..sort();
  return _median(dev);
}

String _stats(String label, List<double> xs, String unit) {
  final med = _median(xs);
  final mad = _mad(xs, med);
  final s = List.of(xs)..sort();
  return '$label med=${med.toStringAsFixed(2)}$unit '
      'mad=${mad.toStringAsFixed(2)} min=${s.first.toStringAsFixed(2)} '
      'max=${s.last.toStringAsFixed(2)} n=${xs.length}';
}

String _statsUs(List<double> xs) {
  final med = _median(xs);
  final mad = _mad(xs, med);
  final s = List.of(xs)..sort();
  return 'med=${med.toStringAsFixed(1)}us mad=${mad.toStringAsFixed(1)} '
      'min=${s.first.toStringAsFixed(1)} max=${s.last.toStringAsFixed(1)} n=${xs.length}';
}

Future<EmoteFrameData> _decodeAndOwn(Uint8List bytes) => decodeEmoteBytes(bytes);

void _disposeFrames(EmoteFrameData d) {
  for (final f in d.frames) {
    f.dispose();
  }
}

/// Mirrors _decodeAnimatedWebpPerFrame using only public pieces, so the
/// bench measures the fallback without touching private production code.
Future<EmoteFrameData> _fallbackDecode(Uint8List bytes) async {
  final meta = parseWebpAnim(bytes);
  if (meta.frames.isEmpty) throw StateError('no ANMF frames');
  final compositor = WebpEngineCompositor(meta.canvasW, meta.canvasH);
  final frames = <ui.Image>[];
  final durations = <Duration>[];
  try {
    for (var i = 0; i < meta.frames.length; i++) {
      final f = meta.frames[i];
      final standalone = buildStandaloneFrameWebp(f);
      final codec = await ui.instantiateImageCodec(standalone);
      final hi = await codec.getNextFrame();
      final prev = i > 0 ? meta.frames[i - 1] : null;
      final out = await compositor.composite(prev, f, hi.image);
      hi.image.dispose();
      codec.dispose();
      frames.add(out);
      durations.add(Duration(milliseconds: f.durationMs));
    }
  } on Object {
    for (final f in frames) {
      f.dispose();
    }
    rethrow;
  }
  return EmoteFrameData(frames: frames, durations: durations);
}

void main() {
  test('emote decode bench', () async {
    TestWidgetsFlutterBinding.ensureInitialized();

    final bytesByFixture = <String, Uint8List>{};
    for (final path in _fixtures) {
      bytesByFixture[path] = File(path).readAsBytesSync();
    }
    String short(String p) => p.split('/').last;

    print('--- emote decode bench ---');
    print('before ${_loadLine()}');

    // Stopwatch overhead calibration: the noise floor for tiny timings.
    final calib = Stopwatch()..start();
    var sink = 0;
    for (var i = 0; i < 10000; i++) {
      sink += i;
    }
    calib.stop();
    if (sink == -1) print('unreachable');
    print('calib 10k iterations: ${calib.elapsedMicroseconds}us');

    // Cold: first decode of each fixture, engine fresh.
    final coldMs = <String, double>{};
    final coldFrames = <String, int>{};
    for (final path in _fixtures) {
      final sw = Stopwatch()..start();
      final data = await _decodeAndOwn(bytesByFixture[path]!);
      sw.stop();
      coldMs[path] = sw.elapsedMicroseconds / 1000.0;
      coldFrames[path] = data.frames.length;
      _disposeFrames(data);
    }
    print('cold first decode (engine fresh, one sample each):');
    for (final path in _fixtures) {
      final ms = coldMs[path]!;
      final n = coldFrames[path]!;
      print(
        '  ${short(path)} frames=$n wall=${ms.toStringAsFixed(2)}ms '
        'per-frame=${(ms / n).toStringAsFixed(2)}ms',
      );
    }

    // Warmup so the interleaved rounds measure steady state, not init.
    for (var w = 0; w < _warmupDecodes; w++) {
      for (final path in _fixtures) {
        _disposeFrames(await _decodeAndOwn(bytesByFixture[path]!));
      }
    }

    // Warm: interleaved rounds, rotating start offset per round.
    final samples = <String, List<double>>{for (final p in _fixtures) p: []};
    final frameCounts = <String, int>{};
    for (var r = 0; r < _rounds; r++) {
      final order = [for (var i = 0; i < _fixtures.length; i++) _fixtures[(i + r) % _fixtures.length]];
      for (final path in order) {
        final sw = Stopwatch()..start();
        final data = await _decodeAndOwn(bytesByFixture[path]!);
        sw.stop();
        samples[path]!.add(sw.elapsedMicroseconds / 1000.0);
        frameCounts[path] = data.frames.length;
        _disposeFrames(data);
      }
    }
    print('warm interleaved engine decode (rounds=$_rounds):');
    for (final path in _fixtures) {
      final n = frameCounts[path]!;
      final s = samples[path]!;
      final med = _median(s);
      print(
        '  ${_stats(short(path), s, 'ms')} frames=$n '
        'per-frame-med=${(med / n).toStringAsFixed(2)}ms '
        'fps-med=${(n / (med / 1000)).toStringAsFixed(1)}',
      );
    }
    // Breakdown: isolate pure-Dart overhead from engine decode. Each
    // component runs interleaved (round-robin) so drift hits all equally.
    print('breakdown pure-Dart vs engine (boink 252f + kiss 47f):');
    for (final path in ['test/fixtures/7tv_boink_2x.webp', 'test/fixtures/7tv_kiss_2x.webp']) {
      final bytes = bytesByFixture[path]!;
      // sniff + isAnimated + parse, no engine involved.
      final sniffWalls = <double>[];
      final parseWalls = <double>[];
      for (var r = 0; r < 200; r++) {
        var sw = Stopwatch()..start();
        for (var i = 0; i < 10; i++) {
          sniffEmoteFormat(bytes);
          webpIsAnimated(bytes);
        }
        sw.stop();
        sniffWalls.add(sw.elapsedMicroseconds / 10 / 1000.0);
        sw = Stopwatch()..start();
        parseWebpAnim(bytes);
        sw.stop();
        parseWalls.add(sw.elapsedMicroseconds / 1000.0);
      }
      print('  ${_stats('${short(path)} sniff+isAnimated', sniffWalls, 'ms')}');
      print('  ${_stats('${short(path)} parseWebpAnim', parseWalls, 'ms')}');
    }
    // Per-frame .timeout() wrapper cost vs bare getNextFrame, same codec.
    for (final path in ['test/fixtures/7tv_kiss_2x.webp', 'test/fixtures/7tv_uneven_2x.webp']) {
      final bytes = bytesByFixture[path]!;
      final bareWalls = <double>[];
      final wrappedWalls = <double>[];
      for (var r = 0; r < 5; r++) {
        var codec = await ui.instantiateImageCodec(bytes);
        var sw = Stopwatch()..start();
        for (var i = 0; i < codec.frameCount; i++) {
          final f = await codec.getNextFrame();
          f.image.dispose();
        }
        sw.stop();
        bareWalls.add(sw.elapsedMicroseconds / 1000.0);
        codec.dispose();
        codec = await ui.instantiateImageCodec(bytes);
        sw = Stopwatch()..start();
        for (var i = 0; i < codec.frameCount; i++) {
          final pending = codec.getNextFrame();
          try {
            final f = await pending.timeout(const Duration(seconds: 3));
            f.image.dispose();
          } on Object {
            pending.then((f) => f.image.dispose(), onError: (_) {});
            rethrow;
          }
        }
        sw.stop();
        wrappedWalls.add(sw.elapsedMicroseconds / 1000.0);
        codec.dispose();
      }
      final bareMed = _median(bareWalls);
      final wrapMed = _median(wrappedWalls);
      print('  ${_stats('${short(path)} loop bare', bareWalls, 'ms')}');
      print(
        '  ${_stats('${short(path)} loop +timeout', wrappedWalls, 'ms')} '
        'wrapper-delta=${(wrapMed - bareMed).toStringAsFixed(2)}ms',
      );
    }
    // Standalone-wrap build cost per frame (no decode): the fallback's copy.
    {
      final bytes = bytesByFixture['test/fixtures/7tv_boink_2x.webp']!;
      final meta = parseWebpAnim(bytes);
      final sw = Stopwatch()..start();
      var totalLen = 0;
      for (final f in meta.frames) {
        totalLen += buildStandaloneFrameWebp(f).length;
      }
      sw.stop();
      print(
        '  boink buildStandalone x${meta.frames.length}: '
        '${(sw.elapsedMicroseconds / 1000.0).toStringAsFixed(2)}ms '
        'total-bytes=$totalLen',
      );
    }
    print('mid ${_loadLine()}');

    // Concurrent: K simultaneous decodes of the same bytes.
    for (final k in _concurrentKs) {
      for (final path in _fixtures) {
        final bytes = bytesByFixture[path]!;
        final n = frameCounts[path] ?? coldFrames[path]!;
        final walls = <double>[];
        for (var r = 0; r < _concurrentReps; r++) {
          final sw = Stopwatch()..start();
          final datas = await Future.wait([for (var i = 0; i < k; i++) _decodeAndOwn(bytes)]);
          sw.stop();
          walls.add(sw.elapsedMicroseconds / 1000.0);
          for (final d in datas) {
            _disposeFrames(d);
          }
        }
        final med = _median(walls);
        final fps = k * n / (med / 1000);
        print(
          '  ${_stats('K=$k ${short(path)}', walls, 'ms')} '
          'frames=$n fps-med=${fps.toStringAsFixed(1)}',
        );
      }
    }
    print('after-concurrent ${_loadLine()}');

    // Fallback: pure-Dart compositor path, animated WebP only. Interleaved
    // across fixtures so a load spike hits every fixture equally.
    final animatedPaths = [
      for (final path in _fixtures)
        if (webpIsAnimated(bytesByFixture[path]!)) path,
    ];
    for (final path in _fixtures) {
      if (!animatedPaths.contains(path)) {
        print('  ${short(path)} fallback=n/a (not animated WebP)');
      }
    }
    final fallbackWalls = <String, List<double>>{for (final p in animatedPaths) p: []};
    final fallbackFrames = <String, int>{};
    for (final path in animatedPaths) {
      _disposeFrames(await _fallbackDecode(bytesByFixture[path]!));
    }
    for (var r = 0; r < 3; r++) {
      for (final path in animatedPaths) {
        final sw = Stopwatch()..start();
        final data = await _fallbackDecode(bytesByFixture[path]!);
        sw.stop();
        fallbackWalls[path]!.add(sw.elapsedMicroseconds / 1000.0);
        fallbackFrames[path] = data.frames.length;
        _disposeFrames(data);
      }
    }
    for (final path in animatedPaths) {
      final walls = fallbackWalls[path]!;
      final n = fallbackFrames[path]!;
      final med = _median(walls);
      final engineMed = _median(samples[path]!);
      print(
        '  ${_stats('${short(path)} fallback', walls, 'ms')} frames=$n '
        'per-frame-med=${(med / n).toStringAsFixed(2)}ms '
        'vs-engine=${(med / engineMed).toStringAsFixed(1)}x',
      );
    }

    // Memory: retain N animated emote decodes, then dispose.
    final retainPath = 'test/fixtures/7tv_kiss_2x.webp';
    final retainBytes = bytesByFixture[retainPath]!;
    final rssBefore = ProcessInfo.currentRss;
    final held = <EmoteFrameData>[];
    var pixelBytes = 0;
    for (var i = 0; i < _retainN; i++) {
      final data = await _decodeAndOwn(retainBytes);
      for (final f in data.frames) {
        pixelBytes += f.width * f.height * 4;
      }
      held.add(data);
    }
    final rssHeld = ProcessInfo.currentRss;
    final perEmote = pixelBytes ~/ _retainN;
    print(
      'memory retain N=$_retainN x ${short(retainPath)} '
      'frames-each=${held.first.frames.length} '
      'frame-px=${held.first.frames.first.width}x${held.first.frames.first.height}',
    );
    print(
      '  decoded-frame bytes total=${(pixelBytes / 1048576).toStringAsFixed(2)}MiB '
      'per-emote=${(perEmote / 1024).toStringAsFixed(1)}KiB',
    );
    print(
      '  rss before=${(rssBefore / 1048576).toStringAsFixed(1)}MiB '
      'held=${(rssHeld / 1048576).toStringAsFixed(1)}MiB '
      'delta=${((rssHeld - rssBefore) / 1048576).toStringAsFixed(2)}MiB',
    );
    for (final d in held) {
      _disposeFrames(d);
    }
    held.clear();
    await Future<void>.delayed(Duration.zero);
    print('  rss after-dispose=${(ProcessInfo.currentRss / 1048576).toStringAsFixed(1)}MiB');
    print('after ${_loadLine()}');

    // Noise floor: largest MAD across warm sections bounds a real delta.
    var floor = 0.0;
    for (final p in _fixtures) {
      final s = samples[p]!;
      floor = floor > _mad(s, _median(s)) ? floor : _mad(s, _median(s));
    }
    print(
      'noise floor: max warm MAD=${floor.toStringAsFixed(2)}ms; '
      'treat deltas inside this as flat.',
    );
    print('--- end emote decode bench ---');

    expect(coldFrames.values.every((n) => n > 0), isTrue);
  });
  test('fixture byte accounting', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final gif = File('test/fixtures/7tv_kiss_2x.gif').readAsBytesSync();
    final kiss = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    final boink = File('test/fixtures/7tv_boink_2x.webp').readAsBytesSync();
    final uneven = File('test/fixtures/7tv_uneven_2x.webp').readAsBytesSync();
    final transparent = File('test/fixtures/7tv_transparent_2x.webp').readAsBytesSync();
    for (final e in [
      ('gif', gif),
      ('kiss', kiss),
      ('boink', boink),
      ('uneven', uneven),
      ('transparent', transparent),
    ]) {
      final bytes = e.$2;
      late final int w, h, frames;
      if (sniffEmoteFormat(bytes) == EmoteFormat.webp) {
        final m = parseWebpAnim(bytes);
        w = m.canvasW;
        h = m.canvasH;
        frames = m.frames.length;
      } else {
        final codec = await ui.instantiateImageCodec(bytes);
        final f = await codec.getNextFrame();
        w = f.image.width;
        h = f.image.height;
        frames = codec.frameCount;
        f.image.dispose();
        codec.dispose();
      }
      print(
        'P1 ${e.$1}: ${w}x$h x$frames '
        'cycle=${(frames * w * h * 4 / 1024).toStringAsFixed(1)}KiB '
        'frame=${(w * h * 4 / 1024).toStringAsFixed(1)}KiB',
      );
      expect(frames, greaterThan(0));
    }
    print('P1 tiers: default 20e/480f cut>120 | 4-6GB 10e/240f cut>60 | <4GB 8e/160f cut>40');
    for (final e in [('kiss', kiss), ('boink', boink), ('uneven', uneven), ('transparent', transparent)]) {
      final m = parseWebpAnim(e.$2);
      var full = 0, noblend = 0, both = 0;
      for (final f in m.frames) {
        final isFull = f.x == 0 && f.y == 0 && f.w == m.canvasW && f.h == m.canvasH;
        if (isFull) full++;
        if (f.noBlend) noblend++;
        if (isFull && f.noBlend) both++;
      }
      print('P2 ${e.$1}: frames=${m.frames.length} fullCanvas=$full noBlend=$noblend both=$both');
      expect(m.frames.length, greaterThan(0));
    }
  });

  test('composite cost', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final kiss = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    final m = parseWebpAnim(kiss);
    final f = m.frames[1];
    final codec = await ui.instantiateImageCodec(buildStandaloneFrameWebp(f));
    final hi = await codec.getNextFrame();
    final compositor = WebpEngineCompositor(m.canvasW, m.canvasH);
    final walls = <double>[];
    final held = <ui.Image>[];
    for (var r = 0; r < 30; r++) {
      final s = Stopwatch()..start();
      final out = await compositor.composite(m.frames[0], f, hi.image);
      s.stop();
      walls.add(s.elapsedMicroseconds.toDouble());
      held.add(out);
    }
    for (final o in held) {
      o.dispose();
    }
    hi.image.dispose();
    codec.dispose();
    compositor.resetStream();
    print('P2 composite 64px per-call ${_statsUs(walls)}');
    // Per-decode saving if full-canvas noBlend frames skip compositing.
    print('P2 saving kiss≈27x, boink≈1x, uneven≈0x per fallback decode');
  });
}
