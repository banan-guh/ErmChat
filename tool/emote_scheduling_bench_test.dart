// Emote scheduling bench: contention, playback CPU, and plan-item probes.
//
// Run: flutter test --no-pub -r expanded tool/emote_scheduling_bench_test.dart
//
// Measures the shared-tick pump, not the decode: burst-vs-staggered first
// frames under the in-flight cap, array playback CPU per policy setting,
// streaming-vs-array wall, and the three PLAN microbenches. Engine awaits
// run inside runAsync so the widget fake clock cannot wedge them; every
// wait loop polls with early exit (15ms real per 70ms fake tick keeps the
// engine grid near real-time parity) instead of hanging; every capture loop
// is bounded with a loud STALLED print instead of hanging; skipped sections
// print why.

// ignore_for_file: invalid_use_of_visible_for_testing_member, avoid_print

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/services/cache_db.dart';
import 'package:ermchat/services/emote_images.dart';
import 'package:ermchat/services/emote_usage_registry.dart';
import 'package:ermchat/util/webp_anim.dart';
import 'package:ermchat/widgets/emote_decode.dart';
import 'package:ermchat/widgets/emote_url_provider.dart';
import 'package:ermchat/widgets/inline_emote_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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

String _statsUs(List<double> xs) {
  final med = _median(xs);
  final mad = _mad(xs, med);
  final s = List.of(xs)..sort();
  return 'med=${med.toStringAsFixed(1)}us mad=${mad.toStringAsFixed(1)} '
      'min=${s.first.toStringAsFixed(1)} max=${s.last.toStringAsFixed(1)} n=${xs.length}';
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

void _schedulingBench() {
  testWidgets('scheduling and plan bench', (tester) async {
    PathProviderPlatform.instance = _BenchPathProvider();
    sqfliteFfiInit();
    CacheDb.I.overrideForTesting(databaseFactoryFfi, inMemoryDatabasePath);
    final images = EmoteImages();
    final kiss = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    final boink = File('test/fixtures/7tv_boink_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugResetCapture();
    EmoteUrlProvider.loadBackoff.clear();
    EmoteUrlProvider.applyGifsEnabled(true);
    EmoteUrlProvider.frameRate = 60;
    EmoteUrlProvider.debugFetchOverride = null;
    EmoteUrlProvider.debugWebpEngineFailAfter = -1;

    final trackedStreams = <ImageStream>[];
    final trackedListeners = <ImageStreamListener>[];
    void attach(String url) {
      final s = EmoteUrlProvider(url, images: images).resolve(ImageConfiguration.empty);
      final l = ImageStreamListener((_, _) {});
      s.addListener(l);
      trackedStreams.add(s);
      trackedListeners.add(l);
    }

    Future<void> pumpCapture(List<String> urls, {int max = 150, String tag = ''}) async {
      await tester.pump();
      var lastProgress = -1, stalled = 0;
      for (var i = 0; i < max && !urls.every(EmoteUrlProvider.isFullyCaptured); i++) {
        await tester.pump(const Duration(milliseconds: 70));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
        final n = urls.where(EmoteUrlProvider.isFullyCaptured).length;
        var progress = 0;
        for (final u in urls) {
          progress += EmoteUrlProvider.capturedFrameCount(u);
        }
        if (progress != lastProgress) {
          stalled = 0;
        } else if (i > 25) {
          stalled++;
        }
        lastProgress = progress;
        if ((tag.isNotEmpty && i % 50 == 49) || stalled >= 40) {
          final blocked = urls.where(EmoteUrlProvider.loadBackoff.isBlocked).length;
          final (inFlight, waiters) = EmoteUrlProvider.debugDecodeSlots;
          print(
            '$tag iter=$i captured=$n/${urls.length} frames=$progress '
            'blocked=$blocked stalled=$stalled inFlight=$inFlight waiters=$waiters ${_loadLine()}',
          );
          if (blocked > 0 || stalled >= 40) {
            print('$tag STALLED holders=${EmoteUrlProvider.debugDecodingUrls}');
            for (final u in urls) {
              if (!EmoteUrlProvider.isFullyCaptured(u)) {
                print(
                  '$tag stuck $u capturedCount=${EmoteUrlProvider.capturedFrameCount(u)} '
                  'hasFrames=${EmoteUrlProvider.hasFrames(u)} currentFrame=${EmoteUrlProvider.currentFrame(u)} '
                  'stream=${EmoteUrlProvider.debugStreamState(u)}',
                );
              }
            }
            break;
          }
        }
      }
    }

    print('--- scheduling and plan bench ---');
    print('before ${_loadLine()}');

    // P3: burst vs staggered first-decode contention (cap 3, measured only).
    EmoteUrlProvider.debugFetchOverride = (_) async => kiss;
    Future<(List<int>, double)> burstAttach(
      List<String> urls, {
      int staggerEvery = 0,
      int max = 150,
      String tag = '',
    }) async {
      final firstAt = <String, int>{};
      final s = Stopwatch()..start();
      for (var i = 0; i < urls.length; i++) {
        attach(urls[i]);
        if (staggerEvery > 0) {
          for (var k = 0; k < staggerEvery; k++) {
            await tester.pump(const Duration(milliseconds: 70));
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
          }
        }
      }
      await tester.pump();
      var lastCount = -1, stalled = 0;
      for (var i = 0; i < max && firstAt.length < urls.length; i++) {
        await tester.pump(const Duration(milliseconds: 70));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
        final el = s.elapsedMilliseconds;
        for (final u in urls) {
          if (!firstAt.containsKey(u) && EmoteUrlProvider.hasFrames(u)) firstAt[u] = el;
        }
        if (firstAt.length != lastCount) {
          stalled = 0;
        } else if (i > 25) {
          stalled++;
        }
        lastCount = firstAt.length;
        if ((tag.isNotEmpty && i % 50 == 49) || stalled >= 40) {
          final blocked = urls.where(EmoteUrlProvider.loadBackoff.isBlocked).length;
          final (inFlight, waiters) = EmoteUrlProvider.debugDecodeSlots;
          print(
            '$tag iter=$i firstFrames=${firstAt.length}/${urls.length} blocked=$blocked stalled=$stalled '
            'inFlight=$inFlight waiters=$waiters ${_loadLine()}',
          );
          if (blocked > 0 || stalled >= 40) {
            print('$tag STALLED holders=${EmoteUrlProvider.debugDecodingUrls}');
            for (final u in urls) {
              if (!firstAt.containsKey(u)) {
                print('$tag stuck $u stream=${EmoteUrlProvider.debugStreamState(u)}');
              }
            }
            break;
          }
        }
      }
      s.stop();
      final lat = [for (final u in urls) (firstAt[u] ?? -1).toDouble()]..sort();
      return (lat.map((e) => e.toInt()).toList(), s.elapsedMilliseconds.toDouble());
    }

    const burstN = 8;
    final burst = [for (var i = 0; i < burstN; i++) 'https://sched.test/burst$i.webp'];
    for (final u in burst) {
      EmoteUrlProvider.markChatUse(u);
    }
    final (burstLat, burstWall) = await burstAttach(burst, max: 150, tag: 'P3-burst');
    for (var i = 0; i < trackedStreams.length; i++) {
      try {
        trackedStreams[i].removeListener(trackedListeners[i]);
      } on Object {
        /* already detached */
      }
    }
    for (final u in burst) {
      EmoteUrlProvider.releaseUrl(u);
    }
    trackedStreams.clear();
    trackedListeners.clear();
    final stag = [for (var i = 0; i < burstN; i++) 'https://sched.test/stag$i.webp'];
    for (final u in stag) {
      EmoteUrlProvider.markChatUse(u);
    }
    final (stagLat, stagWall) = await burstAttach(stag, staggerEvery: 3, max: 150, tag: 'P3-stag');
    print(
      'P3 burst x$burstN: first-frame min/med/max='
      '${burstLat.first}/${_median(burstLat.map((e) => e.toDouble()).toList()).toStringAsFixed(0)}/${burstLat.last}ms '
      'wall=${burstWall.toStringAsFixed(0)}ms',
    );
    print(
      'P3 staggered x$burstN: first-frame min/med/max='
      '${stagLat.first}/${_median(stagLat.map((e) => e.toDouble()).toList()).toStringAsFixed(0)}/${stagLat.last}ms '
      'wall=${stagWall.toStringAsFixed(0)}ms',
    );
    for (var i = 0; i < trackedStreams.length; i++) {
      try {
        trackedStreams[i].removeListener(trackedListeners[i]);
      } on Object {
        /* already detached */
      }
    }
    for (final u in stag) {
      EmoteUrlProvider.releaseUrl(u);
    }
    trackedStreams.clear();
    trackedListeners.clear();

    // P4: array playback CPU per simulated second at each policy setting.
    final arr = [for (var i = 0; i < 6; i++) 'https://sched.test/arr$i.webp'];
    for (final u in arr) {
      EmoteUrlProvider.markChatUse(u);
    }
    for (final u in arr) {
      attach(u);
    }
    await pumpCapture(arr, tag: 'P4-arr');
    final arrOk = arr.every(EmoteUrlProvider.isFullyCaptured);
    Future<(double, int)> simSecond(int pumps) async {
      final before = [for (final u in arr) EmoteUrlProvider.currentFrame(u)];
      final s = Stopwatch()..start();
      for (var i = 0; i < pumps; i++) {
        await tester.pump(const Duration(milliseconds: 70));
      }
      s.stop();
      var advanced = 0;
      for (var i = 0; i < arr.length; i++) {
        advanced += (EmoteUrlProvider.currentFrame(arr[i]) - before[i]) % 47;
      }
      return (s.elapsedMicroseconds / 1000.0 / (pumps * 0.07), advanced);
    }

    if (arrOk) {
      for (final fps in [60, 30, 0]) {
        EmoteUrlProvider.frameRate = fps;
        final (perSimS, advanced) = await simSecond(60);
        print('P4 array x6 fps=$fps: ${perSimS.toStringAsFixed(2)}ms/sim-s advanced=$advanced frames');
      }
      EmoteUrlProvider.frameRate = 60;
      EmoteUrlProvider.applyGifsEnabled(false);
      final (frozenMs, frozenAdv) = await simSecond(60);
      print('P4 array x6 gifs-off: ${frozenMs.toStringAsFixed(2)}ms/sim-s advanced=$frozenAdv frames');
      EmoteUrlProvider.applyGifsEnabled(true);
    } else {
      print('P4 SKIP array-kiss: arr stalled uncaptured (see P4-arr STALLED above)');
      EmoteUrlProvider.frameRate = 60;
      EmoteUrlProvider.applyGifsEnabled(true);
    }

    // P5: streaming (boink, never captures) vs array wall, same pump pattern.
    final str = [for (var i = 0; i < 4; i++) 'https://sched.test/stream$i.webp'];
    EmoteUrlProvider.debugFetchOverride = (_) async => boink;
    for (final u in str) {
      attach(u);
    }
    await tester.pump();
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 70));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
      if (str.every((u) => EmoteUrlProvider.currentFrame(u) > 5)) break;
    }
    var s = Stopwatch()..start();
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 70));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    }
    s.stop();
    final streamMs = s.elapsedMicroseconds / 1000.0;
    // Detach the streams before trimming so arr4 does not fight them for slots.
    final strBase = trackedStreams.length - str.length;
    for (var i = strBase; i < trackedStreams.length; i++) {
      try {
        trackedStreams[i].removeListener(trackedListeners[i]);
      } on Object {
        /* already detached */
      }
    }
    for (final u in str) {
      EmoteUrlProvider.releaseUrl(u);
    }
    EmoteUrlProvider.debugFetchOverride = (_) async => kiss;
    final arr4 = [for (var i = 0; i < 4; i++) 'https://sched.test/arr4_$i.webp'];
    for (final u in arr4) {
      EmoteUrlProvider.markChatUse(u);
    }
    for (final u in arr4) {
      attach(u);
    }
    await pumpCapture(arr4, tag: 'P4-arr4');
    final arr4ok = arr4.every(EmoteUrlProvider.isFullyCaptured);
    if (arr4ok) {
      s = Stopwatch()..start();
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 70));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
      }
      s.stop();
      print(
        'P5 streaming-boink x4: ${streamMs.toStringAsFixed(1)}ms/30pumps vs '
        'array-kiss x4: ${(s.elapsedMicroseconds / 1000.0).toStringAsFixed(1)}ms/30pumps',
      );
    } else {
      print('P5 SKIP array-kiss: arr4 stalled uncaptured (see P4-arr4 STALLED above)');
    }

    // P6: runOnTick registration churn, direct calls.
    {
      final walls = <double>[];
      for (var r = 0; r < 200; r++) {
        final t = Stopwatch()..start();
        final h = EmoteUrlProvider.runOnTick(16000, () {});
        h.cancel();
        t.stop();
        walls.add(t.elapsedMicroseconds.toDouble());
      }
      print('P6 runOnTick register+cancel ${_statsUs(walls)}');
    }

    // P7: PLAN microbenches. Suggestions are memoized upstream (once per
    // lookup); usage flush encodes tiny rows; catalog save is off-isolate.
    for (final size in [500, 2000]) {
      final emotes = [
        for (var i = size - 1; i >= 0; i--)
          Emote(
            id: 'id$i',
            code: 'emote_${i.toString().padLeft(5, '0')}',
            meta: const BttvMeta(),
            scales: const <EmoteScale, String>{},
          ),
      ];
      final walls = <double>[];
      for (var r = 0; r < 20; r++) {
        final t = Stopwatch()..start();
        final sorted = emotes.toList()..sort((a, b) => a.code.compareTo(b.code));
        t.stop();
        if (sorted.length != size) print('unreachable');
        walls.add(t.elapsedMicroseconds.toDouble());
      }
      print('P7 suggestions sort N=$size ${_statsUs(walls)}');
    }
    {
      final now = DateTime.now();
      for (final d in [10, 100, 1000]) {
        final recs = [
          for (var i = 0; i < d; i++)
            EmoteUsageRecord(lastUsedAt: now, bucketBase: 1000, buckets: List.filled(24, i % 3)),
        ];
        final walls = <double>[];
        for (var r = 0; r < 20; r++) {
          final t = Stopwatch()..start();
          final rows = [for (var i = 0; i < d; i++) recs[i].toRow('https://x.test/$i')];
          final enc = jsonEncode([for (var i = 0; i < d; i++) 'id$i']);
          t.stop();
          if (rows.isEmpty && enc.isEmpty) print('unreachable');
          walls.add(t.elapsedMicroseconds.toDouble());
        }
        print('P7 usage rows D=$d + recent json ${_statsUs(walls)}');
      }
      final isoWalls = <double>[];
      for (var r = 0; r < 10; r++) {
        print('P7 isolate spawn $r/10 ${_loadLine()}');
        final t = Stopwatch()..start();
        await Isolate.run(() => 1);
        t.stop();
        isoWalls.add(t.elapsedMicroseconds.toDouble());
      }
      print('P7 Isolate.run spawn roundtrip ${_statsUs(isoWalls)}');
    }

    // P8: per-frame stall-guard cost, old TimeoutException timer vs shared queue.
    {
      final oldWalls = <double>[];
      final newWalls = <double>[];
      for (var r = 0; r < 200; r++) {
        var t = Stopwatch()..start();
        await Future.value(1).timeout(const Duration(seconds: 3));
        t.stop();
        oldWalls.add(t.elapsedMicroseconds.toDouble());
        t = Stopwatch()..start();
        await awaitFrameWithDecodeBudget(Future.value(1), onLate: (_) {}, budget: const Duration(seconds: 3));
        t.stop();
        newWalls.add(t.elapsedMicroseconds.toDouble());
      }
      print('P8 stall guard per-frame old-timeout ${_statsUs(oldWalls)}');
      print('P8 stall guard per-frame shared-queue ${_statsUs(newWalls)}');
    }

    print('P7 cleanup start ${_loadLine()}');
    for (var i = 0; i < trackedStreams.length; i++) {
      try {
        trackedStreams[i].removeListener(trackedListeners[i]);
      } on Object {
        /* already detached */
      }
    }
    print('P7 listeners detached live=${EmoteUrlProvider.liveCount}');
    for (final u in [...arr, ...arr4, ...str]) {
      EmoteUrlProvider.releaseUrl(u);
    }
    EmoteUrlProvider.debugFetchOverride = null;
    EmoteUrlProvider.debugResetCapture();
    EmoteUrlProvider.loadBackoff.clear();
    EmoteUrlProvider.frameRate = 60;
    EmoteUrlProvider.applyGifsEnabled(true);
    PaintingBinding.instance.imageCache.clearLiveImages();
    PaintingBinding.instance.imageCache.clear();
    print('after ${_loadLine()}');
    print('--- end scheduling and plan bench ---');
  });
}

void _dirtyRowsBench() {
  testWidgets('dirty rows distribution', (tester) async {
    PathProviderPlatform.instance = _BenchPathProvider();
    sqfliteFfiInit();
    CacheDb.I.overrideForTesting(databaseFactoryFfi, inMemoryDatabasePath);
    final images = EmoteImages();
    final kiss = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    final uneven = File('test/fixtures/7tv_uneven_2x.webp').readAsBytesSync();
    final byUrl = <String, Uint8List>{};
    final urls = <String>[];
    for (var i = 0; i < 5; i++) {
      byUrl['https://dirty.test/kiss$i.webp'] = kiss;
      byUrl['https://dirty.test/uneven$i.webp'] = uneven;
      urls.add('https://dirty.test/kiss$i.webp');
      urls.add('https://dirty.test/uneven$i.webp');
    }
    EmoteUrlProvider.debugResetCapture();
    EmoteUrlProvider.loadBackoff.clear();
    EmoteUrlProvider.applyGifsEnabled(true);
    EmoteUrlProvider.frameRate = 60;
    EmoteUrlProvider.debugFetchOverride = (url) async => byUrl[url] ?? kiss;
    EmoteUrlProvider.debugWebpEngineFailAfter = -1;

    print('--- dirty rows distribution ---');
    // Typical cadences from the captured fixtures.
    for (final name in ['kiss', 'uneven']) {
      final m = parseWebpAnim(name == 'kiss' ? kiss : uneven);
      final durs = [for (final f in m.frames) f.durationMs];
      print('D cadence $name: frames=${m.frames.length} durationsMs=$durs');
    }

    final streams = <ImageStream>[];
    final listeners = <ImageStreamListener>[];
    for (final u in urls) {
      EmoteUrlProvider.markChatUse(u);
      final s = EmoteUrlProvider(u, images: images).resolve(ImageConfiguration.empty);
      final l = ImageStreamListener((_, _) {});
      s.addListener(l);
      streams.add(s);
      listeners.add(l);
    }
    // Bounded capture: fail loudly instead of hanging.
    var captured = 0;
    await tester.pump();
    for (var i = 0; i < 150 && captured < urls.length; i++) {
      await tester.pump(const Duration(milliseconds: 70));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
      captured = urls.where(EmoteUrlProvider.isFullyCaptured).length;
    }
    print('D captured=$captured/${urls.length} live=${EmoteUrlProvider.liveCount}');
    expect(captured, urls.length);

    // One engine frame per pump; count rows whose frame index changed.
    const pumps = 600;
    final hist = List.filled(urls.length + 1, 0);
    var before = [for (final u in urls) EmoteUrlProvider.currentFrame(u)];
    for (var p = 0; p < pumps; p++) {
      await tester.pump(const Duration(milliseconds: 16));
      var dirty = 0;
      for (var i = 0; i < urls.length; i++) {
        final now = EmoteUrlProvider.currentFrame(urls[i]);
        if (now != before[i]) dirty++;
        before[i] = now;
      }
      hist[dirty]++;
    }
    var total = 0;
    for (var k = 0; k < hist.length; k++) {
      total += k * hist[k];
    }
    final mean = total / pumps;
    var le2 = 0;
    for (var k = 0; k <= 2 && k < hist.length; k++) {
      le2 += hist[k];
    }
    print(
      'D histogram dirty-rows-per-frame (n=$pumps): ${hist.asMap().entries.map((e) => '${e.key}:${e.value}').join(' ')}',
    );
    print('D mean=${mean.toStringAsFixed(2)} rows/frame pctLe2=${(le2 * 100 / pumps).toStringAsFixed(1)}%');

    for (var i = 0; i < streams.length; i++) {
      try {
        streams[i].removeListener(listeners[i]);
      } on Object {
        /* already detached */
      }
    }
    for (final u in urls) {
      EmoteUrlProvider.releaseUrl(u);
    }
    EmoteUrlProvider.debugFetchOverride = null;
    EmoteUrlProvider.debugResetCapture();
    EmoteUrlProvider.loadBackoff.clear();
    EmoteUrlProvider.frameRate = 60;
    EmoteUrlProvider.applyGifsEnabled(true);
    PaintingBinding.instance.imageCache.clearLiveImages();
    PaintingBinding.instance.imageCache.clear();
    print('--- end dirty rows distribution ---');
  });
}

void _boundaryBench() {
  testWidgets('boundary isolation and layer pricing', (tester) async {
    PathProviderPlatform.instance = _BenchPathProvider();
    sqfliteFfiInit();
    CacheDb.I.overrideForTesting(databaseFactoryFfi, inMemoryDatabasePath);
    final images = EmoteImages();
    final kiss = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugResetCapture();
    EmoteUrlProvider.loadBackoff.clear();
    EmoteUrlProvider.applyGifsEnabled(true);
    EmoteUrlProvider.frameRate = 60;
    EmoteUrlProvider.debugFetchOverride = (_) async => kiss;
    EmoteUrlProvider.debugWebpEngineFailAfter = -1;

    print('--- boundary isolation and layer pricing ---');
    const url = 'https://bound.test/emote.webp';
    EmoteUrlProvider.markChatUse(url);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Row(
            key: const Key('probe-row'),
            children: [
              const Text('hello'),
              InlineEmoteView(url: url, width: 32, height: 32, images: images),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    for (var i = 0; i < 150 && !EmoteUrlProvider.isFullyCaptured(url); i++) {
      await tester.pump(const Duration(milliseconds: 70));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    }
    expect(EmoteUrlProvider.isFullyCaptured(url), isTrue);

    // Isolation: when the emote advances, the text and row must stay clean.
    // RenderInlineEmote is its own repaint boundary, so markNeedsPaint stops
    // at the emote layer and the row never re-rasters for an emote frame.
    final para = tester.element(find.text('hello')).renderObject as RenderParagraph;
    final row = tester.element(find.byKey(const Key('probe-row'))).renderObject as RenderFlex;
    await tester.pump(const Duration(milliseconds: 16));
    var advances = 0, isolated = 0, checked = 0;
    var last = EmoteUrlProvider.currentFrame(url);
    for (var i = 0; i < 300 && advances < 20; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      final now = EmoteUrlProvider.currentFrame(url);
      if (now != last) {
        advances++;
        checked++;
        if (!para.debugNeedsPaint && !row.debugNeedsPaint) isolated++;
      }
      last = now;
    }
    print('B isolation: advances=$advances cleanParents=$isolated/$checked');
    expect(advances, greaterThan(0));
    expect(isolated, checked);

    // Pricing (arithmetic, stated sizes): per-emote layers are emote-sized,
    // per-row layers would be row-sized with no minimum-rounding relief.
    const frameKB = 64 * 64 * 4 / 1024;
    const rowKB = 1080 * 150 * 4 / 1024;
    print(
      'B pricing per-emote status-quo: 10 playing x ${frameKB.toStringAsFixed(1)}KiB = '
      '${(10 * frameKB).toStringAsFixed(1)}KiB (${(10 * 64).toStringAsFixed(1)}KiB with 64KB-min rounding)',
    );
    print(
      'B pricing per-row add-on: 30 rows x ${rowKB.toStringAsFixed(1)}KiB = '
      '${(30 * rowKB / 1024).toStringAsFixed(1)}MiB, never re-uploaded unless a row child dirties',
    );
    print(
      'B static layers (unconditional boundary today): S statics x '
      '${frameKB.toStringAsFixed(1)}KiB each, created once, never re-uploaded',
    );

    await tester.pumpWidget(Container());
    await tester.pump();
    for (final u in [url]) {
      EmoteUrlProvider.releaseUrl(u);
    }
    EmoteUrlProvider.debugFetchOverride = null;
    EmoteUrlProvider.debugResetCapture();
    EmoteUrlProvider.loadBackoff.clear();
    EmoteUrlProvider.frameRate = 60;
    EmoteUrlProvider.applyGifsEnabled(true);
    PaintingBinding.instance.imageCache.clearLiveImages();
    PaintingBinding.instance.imageCache.clear();
    print('--- end boundary isolation and layer pricing ---');
  });
}

void main() {
  _schedulingBench();
  _dirtyRowsBench();
  _boundaryBench();
}
