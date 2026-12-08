// Emote residency bench: decoded-frame byte accounting through the REAL
// provider/completer path. Split per holder: live `_frames`, in-progress
// `_captured` clones, imageCache entries, plus the crash-seed flag. Bytes
// are width*height*4 per image: one texture each.
//
// Run: flutter test --no-pub -r expanded tool/emote_residency_bench_test.dart

// ignore_for_file: invalid_use_of_visible_for_testing_member, avoid_print

import 'dart:io';

import 'package:ermchat/services/cache_db.dart';
import 'package:ermchat/services/emote_images.dart';
import 'package:ermchat/util/webp_anim.dart';
import 'package:ermchat/widgets/emote_url_provider.dart';
import 'package:flutter/painting.dart';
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

/// Temp-dir path provider for the bench: tool/ has no flutter_test_config,
/// and EmoteImages builds its disk cache on first use.
class _BenchPathProvider extends PathProviderPlatform {
  late final String tempDir = Directory.systemTemp.createTempSync('ermchat_bench_').path;

  @override
  Future<String?> getTemporaryPath() async => tempDir;

  @override
  Future<String?> getApplicationSupportPath() async => tempDir;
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

    // Polls the engine at 2ms real per 70ms fake tick with early exit: the
    // engine needs real async to land frames, but fixed sleeps only burn wall.
    Future<void> pumpUntil(
      bool Function() done, {
      int max = 150,
      String tag = '',
      List<String> watch = const [],
    }) async {
      await tester.pump();
      var lastProgress = -1, stalled = 0;
      for (var i = 0; i < max && !done(); i++) {
        await tester.pump(const Duration(milliseconds: 70));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
        var progress = 0;
        for (final u in watch) {
          progress += EmoteUrlProvider.capturedFrameCount(u);
        }
        if (progress != lastProgress) {
          stalled = 0;
        } else if (i > 25) {
          stalled++;
        }
        lastProgress = progress;
        if (tag.isNotEmpty && watch.isNotEmpty && (i % 50 == 49 || stalled == 40)) {
          final n = watch.where(EmoteUrlProvider.isFullyCaptured).length;
          print('$tag iter=$i captured=$n/${watch.length} frames=$progress stalled=$stalled ${_loadLine()}');
          if (stalled >= 40) {
            print('$tag STALLED (no frame progress): engine watchdog cascade suspected under load');
            break;
          }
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
    await pumpUntil(() => keep.every(EmoteUrlProvider.isFullyCaptured), max: 200, tag: 'R1', watch: keep);
    // Fail-fast gate: a stalled R1 is itself the finding (product stall, not
    // missing data). Never proceed to trim numbers on wedged captures.
    if (!keep.every(EmoteUrlProvider.isFullyCaptured)) {
      final (inFlight, waiters) = EmoteUrlProvider.debugDecodeSlots;
      print('R1 GATE FAILED inFlight=$inFlight waiters=$waiters holders=${EmoteUrlProvider.debugDecodingUrls}');
      for (final u in keep) {
        if (!EmoteUrlProvider.isFullyCaptured(u)) {
          print('$u stream=${EmoteUrlProvider.debugStreamState(u)}');
        }
      }
      fail('R1 capture gate failed: isFullyCaptured false after budget');
    }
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
    await tester.pump();
    for (var i = 0; i < 30 && EmoteUrlProvider.capturedFrameCount(partial) < 3; i++) {
      await tester.pump(const Duration(milliseconds: 70));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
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
    await pumpUntil(() => urls.every(EmoteUrlProvider.isFullyCaptured), max: 1200, tag: 'R2', watch: urls);
    final missing = [
      for (final u in urls)
        if (!EmoteUrlProvider.isFullyCaptured(u)) u,
    ];
    if (missing.isNotEmpty) {
      final (inFlight, waiters) = EmoteUrlProvider.debugDecodeSlots;
      print('R2 MISSING inFlight=$inFlight waiters=$waiters holders=${EmoteUrlProvider.debugDecodingUrls}');
      for (final u in missing) {
        final r = EmoteUrlProvider.debugRetainedBytes(u);
        print(
          'R2 missing $u capturedCount=${EmoteUrlProvider.capturedFrameCount(u)} '
          'framesBytes=${r.framesBytes} hasSeed=${r.hasSeed} '
          'hasFrames=${EmoteUrlProvider.hasFrames(u)} currentFrame=${EmoteUrlProvider.currentFrame(u)} '
          'stream=${EmoteUrlProvider.debugStreamState(u)} '
          'backedOff=${EmoteUrlProvider.loadBackoff.isBlocked(u)}',
        );
      }
    }
    // A missing emote with a full clone set looped past a whole cycle
    // without handing off: that is the wedge signature, and it fails.
    // Partial ones are pacing, not failure; the floor below keeps the
    // run honest instead of blessing a total stall.
    final wedged = [
      for (final u in missing)
        if (EmoteUrlProvider.capturedFrameCount(u) >= kissMeta.frames.length) u,
    ];
    expect(wedged, isEmpty, reason: 'capture ran full cycles without handing off');
    expect(
      urls.where(EmoteUrlProvider.isFullyCaptured).length,
      greaterThanOrEqualTo(m ~/ 2),
      reason: 'capture stalled across the board',
    );
    final scrollStreams = allStreams.sublist(allStreams.length - m);
    final scrollListeners = allListeners.sublist(allListeners.length - m);
    for (var i = 5; i < m; i++) {
      scrollStreams[i].removeListener(scrollListeners[i]);
    }
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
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
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    final keptAfter = retainedSum(kept);
    final awayAfter = retainedSum(away);
    print('R2 after per-url trim: kept5=${keptAfter}B away15=${awayAfter}B live=${EmoteUrlProvider.liveCount}');
    expect(keptAfter, keptBefore);
    expect(awayAfter, 0);

    // Warm resume: re-listening a trimmed url re-captures from its open codec.
    // Evict the image-cache entry first: without eviction the live frame
    // resolves straight from cache (instant resume, no re-capture needed),
    // which is the common scroll-back path. Eviction forces the true resume
    // path: re-decode from the still-open codec.
    await PaintingBinding.instance.imageCache.evict(EmoteUrlProvider(away.first, images: images));
    attach(away.first);
    await pumpUntil(
      () => EmoteUrlProvider.isFullyCaptured(away.first),
      max: 600,
      tag: 'R2-resume',
      watch: [away.first],
    );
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
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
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
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    print('R2 after evict: live=${EmoteUrlProvider.liveCount} ${cacheLine('imageCache')}');

    // Singular evict per key: does the completer dispose (unlike clear)?
    for (final u in [...keep, partial, ...urls]) {
      PaintingBinding.instance.imageCache.evict(EmoteUrlProvider(u, images: images));
    }
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    print('R2 after singular evict: live=${EmoteUrlProvider.liveCount} ${cacheLine('imageCache')}');
    EmoteUrlProvider.debugFetchOverride = null;
    EmoteUrlProvider.debugResetCapture();
    EmoteUrlProvider.loadBackoff.clear();
    EmoteUrlProvider.applyGifsEnabled(true);
    print('after ${_loadLine()}');
    print('--- end residency harness ---');
  });
}

void main() {
  _residencyHarness();
}
