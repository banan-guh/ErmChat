// Emote decode cost bench: engine decode vs pure-Dart compositor fallback.
//
// Run: flutter test -r expanded tool/emote_decode_bench_test.dart
//
// Uses the REAL fixtures in test/fixtures through the REAL production
// path (decodeEmoteBytes). The fallback section drives the same public
// pieces the private fallback uses (parseWebpAnim,
// buildStandaloneFrameWebp, WebpEngineCompositor) frame by frame.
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
//
// Residency harness (second test below): decoded-frame byte accounting
// through the REAL provider/completer path. Split per holder: live
// `_frames`, in-progress `_captured` clones, imageCache entries, plus the
// crash-seed flag. Bytes are width*height*4 per image: one texture each.

// ignore_for_file: invalid_use_of_visible_for_testing_member, avoid_print

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ermchat/services/cache_db.dart';
import 'package:ermchat/services/emote_images.dart';
import 'package:ermchat/util/webp_anim.dart';
import 'package:ermchat/widgets/emote_decode.dart';
import 'package:ermchat/widgets/emote_url_provider.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _fixtures = [
  'test/fixtures/7tv_kiss_2x.gif',
  'test/fixtures/7tv_kiss_2x.webp',
  'test/fixtures/7tv_boink_2x.webp',
  'test/fixtures/7tv_uneven_2x.webp',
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
  _residencyHarness();
}

void _residencyHarness() {
  testWidgets('residency harness', (tester) async {
    // tool/ has no flutter_test_config: mirror its fakes here (disk cache
    // and its DB never leave temp on this PC; bytes come from the override).
    PathProviderPlatform.instance = _BenchPathProvider();
    sqfliteFfiInit();
    CacheDb.I.overrideForTesting(databaseFactoryFfi, inMemoryDatabasePath);
    final images = EmoteImages();
    final kiss = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    final kissMeta = parseWebpAnim(kiss);
    final canvasBytes = kissMeta.canvasW * kissMeta.canvasH * 4;
    EmoteUrlProvider.debugResetCapture();
    EmoteUrlProvider.loadBackoff.clear();
    EmoteUrlProvider.applyGifsEnabled(true);
    EmoteUrlProvider.debugFetchOverride = (_) async => kiss;
    EmoteUrlProvider.debugWebpEngineFailAfter = -1;

    String cacheLine(String tag) {
      final c = PaintingBinding.instance.imageCache;
      return '$tag cache(size=${c.currentSize} bytes=${c.currentSizeBytes} live=${c.liveImageCount})';
    }

    Future<void> pumpUntil(
      bool Function() done, {
      int max = 300,
      String tag = '',
      List<String> watch = const [],
    }) async {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
      for (var i = 0; i < max && !done(); i++) {
        await tester.pump(const Duration(milliseconds: 70));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 35)));
        if (tag.isNotEmpty && watch.isNotEmpty && i % 50 == 49) {
          final n = watch.where(EmoteUrlProvider.isFullyCaptured).length;
          print('$tag iter=$i captured=$n/${watch.length} ${_loadLine()}');
        }
      }
    }

    int retainedSum(List<String> urls) {
      var total = 0;
      for (final u in urls) {
        final r = EmoteUrlProvider.debugRetainedBytes(u);
        total += r.framesBytes + r.capturedBytes + (r.hasSeed ? canvasBytes : 0);
      }
      return total;
    }

    final allStreams = <ImageStream>[];
    final allListeners = <ImageStreamListener>[];
    void attach(String url) {
      final s = EmoteUrlProvider(url, images: images).resolve(ImageConfiguration.empty);
      final l = ImageStreamListener((_, _) {});
      s.addListener(l);
      allStreams.add(s);
      allListeners.add(l);
    }

    print('--- residency harness ---');
    print(
      'canvas ${kissMeta.canvasW}x${kissMeta.canvasH} '
      'frame=${(canvasBytes / 1024).toStringAsFixed(1)}KiB cycle=${kissMeta.frames.length}f',
    );
    print('before ${cacheLine('imageCache')} ${_loadLine()}');

    // R1: N fully captured chat emotes through the real completer path.
    const n = 8;
    final keep = [for (var i = 0; i < n; i++) 'https://res.test/keep$i.webp'];
    for (final u in keep) {
      EmoteUrlProvider.markChatUse(u);
      attach(u);
    }
    await pumpUntil(() => keep.every(EmoteUrlProvider.isFullyCaptured));
    expect(keep.every(EmoteUrlProvider.isFullyCaptured), isTrue);
    var framesBytes = 0;
    var capturedBytes = 0;
    var seeds = 0;
    for (final u in keep) {
      final r = EmoteUrlProvider.debugRetainedBytes(u);
      framesBytes += r.framesBytes;
      capturedBytes += r.capturedBytes;
      if (r.hasSeed) seeds++;
    }
    expect(framesBytes, n * kissMeta.frames.length * canvasBytes);
    expect(capturedBytes, 0);
    print(
      'R1 captured x$n: frames=${(framesBytes / 1024).toStringAsFixed(1)}KiB '
      'captured=${capturedBytes}B seeds=$seeds '
      'per-emote=${(framesBytes / n / 1024).toStringAsFixed(1)}KiB',
    );
    print(
      'R1 ${cacheLine('imageCache')} liveCompleters=${EmoteUrlProvider.liveCount} '
      'array=${EmoteUrlProvider.arrayCount} stream=${EmoteUrlProvider.streamingCount}',
    );

    // R1b: one emote caught mid-capture, the overlap window.
    const partial = 'https://res.test/partial.webp';
    EmoteUrlProvider.markChatUse(partial);
    final pIndex = allStreams.length;
    attach(partial);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pump();
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 70));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 35)));
    }
    final pr = EmoteUrlProvider.debugRetainedBytes(partial);
    final pCaptured = EmoteUrlProvider.capturedFrameCount(partial);
    print(
      'R1b mid-capture: framesBytes=${pr.framesBytes} capturedBytes=${pr.capturedBytes} '
      'capturedCount=$pCaptured hasSeed=${pr.hasSeed} '
      'hasFrames=${EmoteUrlProvider.hasFrames(partial)}',
    );
    print(
      'R1b overlap objects/emote: capturedClones=$pCaptured '
      'seed=${pr.hasSeed ? 1 : 0} cache-current=1',
    );
    allStreams[pIndex].removeListener(allListeners[pIndex]);
    // R2: scroll-away lifetime. 20 resolve, then detach 15.
    const m = 20;
    final urls = [for (var i = 0; i < m; i++) 'https://res.test/scroll$i.webp'];
    for (final u in urls) {
      EmoteUrlProvider.markChatUse(u);
      attach(u);
    }
    await pumpUntil(() => urls.every(EmoteUrlProvider.isFullyCaptured), max: 500, tag: 'R2', watch: urls);
    final missing = [
      for (final u in urls)
        if (!EmoteUrlProvider.isFullyCaptured(u)) u,
    ];
    if (missing.isNotEmpty) {
      for (final u in missing) {
        final r = EmoteUrlProvider.debugRetainedBytes(u);
        print(
          'R2 missing $u capturedCount=${EmoteUrlProvider.capturedFrameCount(u)} '
          'framesBytes=${r.framesBytes} hasSeed=${r.hasSeed} '
          'hasFrames=${EmoteUrlProvider.hasFrames(u)} currentFrame=${EmoteUrlProvider.currentFrame(u)} '
          'backedOff=${EmoteUrlProvider.loadBackoff.isBlocked(u)}',
        );
      }
    }
    expect(urls.every(EmoteUrlProvider.isFullyCaptured), isTrue);
    final scrollStreams = allStreams.sublist(allStreams.length - m);
    final scrollListeners = allListeners.sublist(allListeners.length - m);
    for (var i = 5; i < m; i++) {
      scrollStreams[i].removeListener(scrollListeners[i]);
    }
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    }
    final kept = urls.sublist(0, 5);
    final away = urls.sublist(5);
    print(
      'R2 after scroll-away: live=${EmoteUrlProvider.liveCount} '
      'array=${EmoteUrlProvider.arrayCount} stream=${EmoteUrlProvider.streamingCount} '
      'capturedUrls=${EmoteUrlProvider.debugCapturedEmotes.length}',
    );
    print('R2 ${cacheLine('imageCache')}');
    print('R2 kept5=${retainedSum(kept)}B away15=${retainedSum(away)}B');

    // Per-URL scroll-away trim: one releaseUrl per far row, as retained=false
    // fires. Visible rows must keep every byte.
    final keptBefore = retainedSum(kept);
    for (final u in away) {
      EmoteUrlProvider.releaseUrl(u);
    }
    // Visible urls are skipped even when asked.
    EmoteUrlProvider.releaseUrl(kept.first);
    EmoteUrlProvider.releaseUrl('https://res.test/missing.webp');
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    final keptAfter = retainedSum(kept);
    final awayAfter = retainedSum(away);
    print('R2 after per-url trim: kept5=${keptAfter}B away15=${awayAfter}B live=${EmoteUrlProvider.liveCount}');
    expect(keptAfter, keptBefore);
    expect(awayAfter, 0);

    // Warm resume: re-listening a trimmed url re-captures from its open codec.
    attach(away.first);
    await pumpUntil(() => EmoteUrlProvider.isFullyCaptured(away.first));
    expect(EmoteUrlProvider.isFullyCaptured(away.first), isTrue);
    final resumed = EmoteUrlProvider.debugRetainedBytes(away.first);
    expect(resumed.framesBytes, kissMeta.frames.length * canvasBytes);
    expect(resumed.capturedBytes, 0);
    print('R2 resume: ${away.first} framesBytes=${resumed.framesBytes}B (warm, no refetch)');
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    // What backgrounding frees today (existing API, policy reference point).
    EmoteUrlProvider.releaseDecodedFrames();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    print(
      'R2 after release: kept5=${retainedSum(kept)}B away15=${retainedSum(away)}B '
      'live=${EmoteUrlProvider.liveCount} ${cacheLine('imageCache')}',
    );

    // Cleanup: detach everything, evict the cache, confirm disposal.
    for (var i = 0; i < allStreams.length; i++) {
      try {
        allStreams[i].removeListener(allListeners[i]);
      } on Object {
        // Already detached (the scrolled-away set).
      }
    }
    PaintingBinding.instance.imageCache.clearLiveImages();
    PaintingBinding.instance.imageCache.clear();
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    print('R2 after evict: live=${EmoteUrlProvider.liveCount} ${cacheLine('imageCache')}');

    // Singular evict per key: does the completer dispose (unlike clear)?
    for (final u in [...keep, partial, ...urls]) {
      PaintingBinding.instance.imageCache.evict(EmoteUrlProvider(u, images: images));
    }
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    print('R2 after singular evict: live=${EmoteUrlProvider.liveCount} ${cacheLine('imageCache')}');
    EmoteUrlProvider.debugFetchOverride = null;
    EmoteUrlProvider.debugResetCapture();
    EmoteUrlProvider.loadBackoff.clear();
    EmoteUrlProvider.applyGifsEnabled(true);
    print('after ${_loadLine()}');
    print('--- end residency harness ---');
  });
}

/// Temp-dir path provider for the bench: tool/ has no flutter_test_config,
/// and EmoteImages builds its disk cache on first use.
class _BenchPathProvider extends PathProviderPlatform {
  late final String tempDir = Directory.systemTemp.createTempSync('ermchat_bench_').path;

  @override
  Future<String?> getTemporaryPath() async => tempDir;

  @override
  Future<String?> getApplicationSupportPath() async => tempDir;
}
