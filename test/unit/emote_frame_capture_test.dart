import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/services/emote_images.dart';
import 'package:ermchat/widgets/emote_url_provider.dart';
import 'package:ermchat/widgets/inline_emote_view.dart';
import 'package:ermchat/widgets/row_gate.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

// Decoded-frame capture + array playback timing for EmoteUrlProvider.
//
// The engine streams animated WebP frames one at a time on the real event
// loop, so every cycle below alternates a fake-async pump (fires the frame
// timer) with one short real wait (lets the landed engine decode run). Each
// loop polls a debug condition after the wait and stops at once, so no wait
// ever sleeps a fixed slice.

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late EmoteImages images;

  setUp(() {
    images = EmoteImages();
    EmoteUrlProvider.debugFetchOverride = null;
    EmoteUrlProvider.debugCodecOpenOverride = null;
    EmoteUrlProvider.debugResetCapture();
    EmoteUrlProvider.applyGifsEnabled(true);
    // Drive the stream schedule grid from the fake clock so pumped time and
    // grid time stay in step instead of banking lead that stalls later ticks.
    EmoteUrlProvider.debugGridNowUs = () => clock.now().microsecondsSinceEpoch;
  });

  tearDown(() {
    EmoteUrlProvider.debugFetchOverride = null;
    EmoteUrlProvider.debugCodecOpenOverride = null;
    EmoteUrlProvider.debugResetCapture();
    EmoteUrlProvider.debugResetGridClock();
    EmoteUrlProvider.applyGifsEnabled(true);
    PaintingBinding.instance.imageCache.clearLiveImages();
    PaintingBinding.instance.imageCache.clear();
  });

  /// Lets one pending engine decode land. Engine work never runs on the
  /// fake clock, so each pump step pairs with one short real wait. Loops
  /// below poll a debug condition after each wait and stop at once.
  Future<void> landDecode(WidgetTester tester, [int ms = 2]) =>
      tester.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));

  /// Lets the codec open settle after the first pump. The first open in the
  /// process is cold and needs real time; later ones land at once. Bounded
  /// and adaptive, so a broken fetch still fails fast in the main loop.
  Future<void> waitForOpen(WidgetTester tester, String url) async {
    for (var i = 0; i < 500 && EmoteUrlProvider.debugStreamState(url)?.hasCodec != true; i++) {
      await tester.pump(const Duration(milliseconds: 10));
      await landDecode(tester, 5);
    }
  }

  /// Resolves [url], attaches a listener, and runs the decode loop. Callers can
  /// mark the URL first to make its frames capture-eligible. The returned
  /// listener must be detached before the test body ends: a running playback
  /// loop leaves a pending frame timer that fails the binding's invariant.
  Future<(ImageStream, ImageStreamListener)> startStreamUntilCaptured(
    WidgetTester tester,
    String url, {
    int maxIterations = 200,
  }) async {
    EmoteUrlProvider.markChatUse(url);
    final stream = EmoteUrlProvider(url, images: images).resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener((_, _) {});
    stream.addListener(listener);

    await tester.pump();
    await waitForOpen(tester, url);
    // Break the moment the array handoff happens, before the next pump runs
    // the array clock, so the transition frame is observable.
    for (var i = 0; i < maxIterations && !EmoteUrlProvider.isFullyCaptured(url); i++) {
      await tester.pump(const Duration(milliseconds: 70));
      await landDecode(tester);
    }
    return (stream, listener);
  }

  /// Resolves [url], attaches a listener, and runs the decode loop. Callers can
  /// mark the URL first to make its frames capture-eligible. The returned
  /// listener must be detached before the test body ends: a running playback
  /// loop leaves a pending frame timer that fails the binding's invariant.
  Future<(ImageStream, ImageStreamListener)> startStream(
    WidgetTester tester,
    String url, {
    required int iterations,
    bool mark = false,
  }) async {
    if (mark) EmoteUrlProvider.markChatUse(url);
    final stream = EmoteUrlProvider(url, images: images).resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener((_, _) {});
    stream.addListener(listener);

    // Pump fires the fake timer, then one short real wait lets the engine
    // decode land. The grid runs on the fake clock in tests, so each tick
    // stays due without banking lead that stalls later frames.
    await tester.pump();
    await waitForOpen(tester, url);
    for (var i = 0; i < iterations; i++) {
      await tester.pump(const Duration(milliseconds: 70));
      await landDecode(tester);
    }
    return (stream, listener);
  }

  testWidgets('capture is gated to chat-surfaced urls within budget', (tester) async {
    final webp = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (url) async => webp;

    const unmarked = 'https://capture.test/unmarked.webp';
    final (unmarkedStream, unmarkedListener) = await startStream(tester, unmarked, iterations: 40);
    expect(EmoteUrlProvider.capturedFrameCount(unmarked), 0);
    expect(EmoteUrlProvider.isFullyCaptured(unmarked), isFalse);
    unmarkedStream.removeListener(unmarkedListener);

    const marked = 'https://capture.test/marked.webp';
    // Stop short of a full 47-frame cycle so the in-progress count is visible
    // (a completed capture transfers its frames into the array and resets it).
    // About one frame lands per iteration, so 20 stops well short of 47.
    final (markedStream, markedListener) = await startStream(tester, marked, iterations: 20, mark: true);
    expect(EmoteUrlProvider.capturedFrameCount(marked), greaterThan(0));
    expect(EmoteUrlProvider.isFullyCaptured(marked), isFalse);
    markedStream.removeListener(markedListener);

    // A 252-frame cycle over the frame budget streams instead: the floor
    // keeps kiss-class cycles capturable on every tier, so the long-cycle
    // case needs a genuinely long emote.
    final cap = EmoteUrlProvider.maxCapturedFrames;
    EmoteUrlProvider.maxCapturedFrames = 100;
    addTearDown(() => EmoteUrlProvider.maxCapturedFrames = cap);
    const long = 'https://capture.test/long.webp';
    EmoteUrlProvider.debugFetchOverride = (url) async =>
        url == long ? File('test/fixtures/7tv_boink_2x.webp').readAsBytesSync() : webp;
    final (longStream, longListener) = await startStream(tester, long, iterations: 20, mark: true);
    expect(EmoteUrlProvider.capturedFrameCount(long), 0, reason: 'a long cycle would hold a texture per frame');
    longStream.removeListener(longListener);
  });

  testWidgets('a chat-surfaced emote captures a full cycle and switches to array playback', (tester) async {
    final webp = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (url) async => webp;

    const url = 'https://capture.test/full.webp';
    final (stream, listener) = await startStreamUntilCaptured(tester, url);

    expect(EmoteUrlProvider.isFullyCaptured(url), isTrue);
    // The captured frames moved into the materialized array.
    expect(EmoteUrlProvider.capturedFrameCount(url), 0);
    expect(EmoteUrlProvider.hasFrames(url), isTrue);
    // Handoff continuity: the last streamed frame (index 46) is still the
    // displayed one, not the next frame (regression: off-by-one skipped it).
    expect(EmoteUrlProvider.currentFrame(url), 46);
    stream.removeListener(listener);
  });

  testWidgets('a decode dropped mid-stream keeps frames on their durations', (tester) async {
    // 4 frames at 800/100/200/100 ms: a frame paired with its neighbour's
    // duration holds visibly wrong, and it persisted until restart.
    final webp = File('test/fixtures/7tv_uneven_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (url) async => webp;
    final reference = (await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(webp);
      final out = <ByteData>[];
      for (var i = 0; i < codec.frameCount; i++) {
        final frame = await codec.getNextFrame();
        out.add((await frame.image.toByteData())!);
        frame.image.dispose();
      }
      codec.dispose();
      return out;
    }))!;

    const url = 'https://capture.test/uneven.webp';
    EmoteUrlProvider.markChatUse(url);
    final stream = EmoteUrlProvider(url, images: images).resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener((_, _) {});
    stream.addListener(listener);
    await tester.pump();
    // Pausing right after a tick lands while its decode is in flight, so the
    // decoded frame is dropped.
    for (var i = 0; i < 200 && !EmoteUrlProvider.isFullyCaptured(url); i++) {
      await tester.pump(const Duration(milliseconds: 70));
      final pause = i < 12 && i % 3 == 1;
      if (pause) EmoteUrlProvider.applyGifsEnabled(false);
      await landDecode(tester);
      if (!pause) continue;
      // The decode's continuation lands on the next pump, still paused.
      await tester.pump();
      EmoteUrlProvider.applyGifsEnabled(true);
    }
    expect(EmoteUrlProvider.isFullyCaptured(url), isTrue);

    final frames = EmoteUrlProvider.debugFrames(url)!;
    expect(frames.durations, const [
      Duration(milliseconds: 800),
      Duration(milliseconds: 100),
      Duration(milliseconds: 200),
      Duration(milliseconds: 100),
    ]);
    for (var i = 0; i < reference.length; i++) {
      final bytes = (await tester.runAsync(() => frames.frames[i].toByteData()))!;
      expect(bytes.buffer.asUint8List(), reference[i].buffer.asUint8List(), reason: 'slot $i holds another frame');
    }
    stream.removeListener(listener);
  });

  testWidgets('array playback keeps wall-clock phase across a gap', (tester) async {
    final webp = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (url) async => webp;

    const url = 'https://capture.test/phase.webp';
    final (stream, listener) = await startStream(tester, url, iterations: 150, mark: true);
    expect(EmoteUrlProvider.isFullyCaptured(url), isTrue);

    final before = EmoteUrlProvider.currentFrame(url);
    // A real-time gap delivers no frames, then one late pump. Array playback
    // indexes by pump timestamps, not wall time, so the gap alone holds the
    // position and the late pump jumps several frames instead of one.
    await landDecode(tester);
    expect(EmoteUrlProvider.currentFrame(url), before, reason: 'a real-time gap with no pump advanced the cycle');
    await tester.pump(const Duration(milliseconds: 500));
    final after = EmoteUrlProvider.currentFrame(url);
    expect((after - before + 47) % 47, greaterThanOrEqualTo(2));
    stream.removeListener(listener);
  });

  testWidgets('array playback stays frozen while animations are off', (tester) async {
    final webp = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (url) async => webp;

    const url = 'https://capture.test/frozen.webp';
    final (stream, listener) = await startStreamUntilCaptured(tester, url);
    expect(EmoteUrlProvider.isFullyCaptured(url), isTrue);

    final frozenAt = EmoteUrlProvider.currentFrame(url);
    EmoteUrlProvider.applyGifsEnabled(false);
    // Reattaching must not restart playback while the setting is off.
    stream.removeListener(listener);
    stream.addListener(listener);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await landDecode(tester);
    }
    expect(EmoteUrlProvider.currentFrame(url), frozenAt);

    // Toggling back on resumes from the frozen position.
    EmoteUrlProvider.applyGifsEnabled(true);
    var resumed = false;
    for (var i = 0; i < 10 && !resumed; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await landDecode(tester);
      resumed = EmoteUrlProvider.currentFrame(url) != frozenAt;
    }
    expect(resumed, isTrue);
    stream.removeListener(listener);
  });

  testWidgets('capture trim drops frames but keeps the stream warm', (tester) async {
    final webp = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (url) async => webp;

    const url = 'https://capture.test/trimmed.webp';
    final (stream, listener) = await startStreamUntilCaptured(tester, url);
    expect(EmoteUrlProvider.isFullyCaptured(url), isTrue);
    stream.removeListener(listener);
    final builds = EmoteUrlProvider.debugCompleterBuilds;

    // Push the idle emote out of the capture LRU.
    for (var i = 0; i < EmoteUrlProvider.maxCapturedEmotes; i++) {
      EmoteUrlProvider.debugSeedCaptured('https://capture.test/filler$i');
    }
    expect(EmoteUrlProvider.debugCapturedEmotes, isNot(contains(url)));
    expect(EmoteUrlProvider.isFullyCaptured(url), isFalse);
    expect(PaintingBinding.instance.imageCache.containsKey(EmoteUrlProvider(url, images: images)), isTrue);

    // Reattaching streams from the same completer with no new load.
    stream.addListener(listener);
    final start = EmoteUrlProvider.currentFrame(url);
    var advanced = false;
    for (var i = 0; i < 20 && !advanced; i++) {
      await tester.pump(const Duration(milliseconds: 70));
      await landDecode(tester);
      advanced = EmoteUrlProvider.currentFrame(url) != start;
    }
    expect(advanced, isTrue);
    expect(EmoteUrlProvider.debugCompleterBuilds, builds);
    stream.removeListener(listener);
  });

  testWidgets('a replaced completer leaves the live one in the capture LRU', (tester) async {
    // Bytes never arrive, so nothing decodes or schedules frames.
    EmoteUrlProvider.debugFetchOverride = (url) => Completer<Uint8List>().future;
    const url = 'https://capture.test/replaced.webp';
    final cache = PaintingBinding.instance.imageCache;
    final provider = EmoteUrlProvider(url, images: images);
    final listener = ImageStreamListener((_, _) {});

    // A paused completer survives the cache on another holder's handle.
    final old = provider.resolve(ImageConfiguration.empty);
    old.addListener(listener);
    final handle = old.completer!.keepAlive();
    old.removeListener(listener);
    cache.evict(provider);
    // The cache drops its handle after a frame.
    SchedulerBinding.instance.scheduleFrame();
    await tester.pump();

    final fresh = provider.resolve(ImageConfiguration.empty);
    fresh.addListener(listener);
    expect(fresh.completer, isNot(same(old.completer)));
    EmoteUrlProvider.debugSeedCaptured(url);

    handle.dispose();
    expect(
      EmoteUrlProvider.debugCapturedEmotes,
      contains(url),
      reason: 'frames the live completer holds must stay on the budget',
    );
    fresh.removeListener(listener);
  });

  testWidgets('a far row trims decoded frames past the retain margin', (tester) async {
    // Full scroll-away cycle at widget level: visible capture, TickerMode
    // pause off-viewport, trim past the margin, warm resume on return.
    final webp = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (url) async => webp;

    const url = 'https://capture.test/trimmed-row.webp';
    final gates = <RowGateState>{};
    Widget build(bool enabled) => MaterialApp(
      home: Scaffold(
        body: TickerMode(
          enabled: enabled,
          child: RowGate(
            gates: gates,
            child: InlineEmoteView(url: url, width: 32, height: 32, images: images),
          ),
        ),
      ),
    );
    Future<void> pumpUntilCaptured() async {
      await tester.pump();
      for (var i = 0; i < 250 && !EmoteUrlProvider.isFullyCaptured(url); i++) {
        await tester.pump(const Duration(milliseconds: 70));
        await landDecode(tester);
      }
    }

    await tester.pumpWidget(build(true));
    await pumpUntilCaptured();
    expect(EmoteUrlProvider.isFullyCaptured(url), isTrue);
    final fullBytes = EmoteUrlProvider.debugRetainedBytes(url).framesBytes;
    expect(fullBytes, greaterThan(0));

    // Off viewport: the view pauses and keeps the completer alive, frames stay.
    await tester.pumpWidget(build(false));
    await tester.pump();
    expect(EmoteUrlProvider.debugRetainedBytes(url).framesBytes, fullBytes);

    // Past the retain margin: the row's trim drops the decoded cycle.
    tester.state<RowGateState>(find.byType(RowGate)).retained.value = false;
    await tester.pump();
    final trimmed = EmoteUrlProvider.debugRetainedBytes(url);
    expect(trimmed.framesBytes, 0);
    expect(trimmed.capturedBytes, 0);

    // Back in view: the open codec resumes warm and re-captures the cycle.
    tester.state<RowGateState>(find.byType(RowGate)).retained.value = true;
    await tester.pumpWidget(build(true));
    await pumpUntilCaptured();
    expect(EmoteUrlProvider.isFullyCaptured(url), isTrue);
    expect(EmoteUrlProvider.debugRetainedBytes(url).framesBytes, fullBytes);

    // Unmount so no playback loop outlives the test.
    await tester.pumpWidget(Container());
    await tester.pump();
  });

  testWidgets('an unretained row parks playback and decodes nothing', (tester) async {
    // A far row kept its listener, so trimmed emotes fell back to streaming
    // and decoded every frame with nothing on screen.
    final webp = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (url) async => webp;

    const url = 'https://capture.test/parked.webp';
    final gates = <RowGateState>{};
    Widget build() => MaterialApp(
      home: Scaffold(
        body: RowGate(
          gates: gates,
          child: InlineEmoteView(url: url, width: 32, height: 32, images: images),
        ),
      ),
    );

    await tester.pumpWidget(build());
    await tester.pump();
    for (var i = 0; i < 250 && (EmoteUrlProvider.debugStreamState(url)?.emitted ?? 0) == 0; i++) {
      await tester.pump(const Duration(milliseconds: 70));
      await landDecode(tester);
    }
    expect(
      EmoteUrlProvider.debugStreamState(url)!.emitted,
      greaterThan(0),
      reason: 'playback never started before the park',
    );

    // Past the margin: the listener drops and the trim frees the cycle, so
    // the completer parks instead of streaming invisible frames.
    tester.state<RowGateState>(find.byType(RowGate)).retained.value = false;
    await tester.pump();
    await landDecode(tester);
    await tester.pump();
    expect(EmoteUrlProvider.debugRetainedBytes(url).framesBytes, 0, reason: 'the trim skipped a listened completer');
    final parked = EmoteUrlProvider.debugStreamState(url)!.emitted;
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 70));
      await landDecode(tester);
    }
    expect(
      EmoteUrlProvider.debugStreamState(url)!.emitted,
      parked,
      reason: 'an unretained row kept decoding frames nobody rendered',
    );

    // Back inside the margin: playback resumes warm.
    tester.state<RowGateState>(find.byType(RowGate)).retained.value = true;
    await tester.pump();
    var resumed = false;
    for (var i = 0; i < 20 && !resumed; i++) {
      await tester.pump(const Duration(milliseconds: 70));
      await landDecode(tester);
      resumed = EmoteUrlProvider.debugStreamState(url)!.emitted > parked;
    }
    expect(resumed, isTrue, reason: 'the parked stream never resumed');
    await tester.pumpWidget(Container());
    await tester.pump();
  });

  testWidgets('a stale capture handoff starts the array clock', (tester) async {
    // A decode slower than the frame window makes the pass stale. The
    // handoff then happens mid-decode; it must clear the decoding flag or the
    // first array frame is never scheduled and the emote freezes for good.
    final webp = File('test/fixtures/7tv_transparent_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (_) async => webp;
    // Report four frames so the cycle finishes in four decodes; the fixture
    // has 47 and every one is a real transparent frame.
    EmoteUrlProvider.debugCodecOpenOverride = (bytes) async =>
        _SlowCodec(await ui.instantiateImageCodec(bytes), const Duration(milliseconds: 120), frameCount: 4);

    const url = 'https://capture.test/stale-handoff.webp';
    EmoteUrlProvider.markChatUse(url);
    final stream = EmoteUrlProvider(url, images: images).resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener((_, _) {});
    stream.addListener(listener);
    await tester.pump();

    for (var i = 0; i < 14 && !EmoteUrlProvider.isFullyCaptured(url); i++) {
      await tester.pump(const Duration(milliseconds: 130));
      await landDecode(tester);
      await tester.pump();
    }
    expect(EmoteUrlProvider.isFullyCaptured(url), isTrue);
    expect(
      EmoteUrlProvider.debugStreamState(url)!.decoding,
      isFalse,
      reason: 'the stale pass left the handoff looking like an in-flight decode',
    );

    final start = EmoteUrlProvider.currentFrame(url);
    var advanced = false;
    for (var i = 0; i < 10 && !advanced; i++) {
      await tester.pump(const Duration(milliseconds: 60));
      await landDecode(tester);
      await tester.pump();
      advanced = EmoteUrlProvider.currentFrame(url) != start;
    }
    expect(advanced, isTrue, reason: 'the captured cycle never started');
    stream.removeListener(listener);
  });

  testWidgets('a rejected frame retries instead of stopping the loop', (tester) async {
    final webp = File('test/fixtures/7tv_transparent_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (_) async => webp;
    var calls = 0;
    EmoteUrlProvider.debugCodecOpenOverride = (bytes) async =>
        _FlakyCodec(await ui.instantiateImageCodec(bytes), () => calls++ == 0);

    // Unmarked: no capture, so the loop keeps streaming after the retry.
    const url = 'https://capture.test/flaky-frame.webp';
    final stream = EmoteUrlProvider(url, images: images).resolve(ImageConfiguration.empty);
    // Chat swallows failed frames; the loop must recover on its own.
    final listener = ImageStreamListener((_, _) {}, onError: (_, _) {});
    stream.addListener(listener);
    await tester.pump();
    // Let the codec open, then flush one frame so the first attempt rejects.
    // The retry waits on the fake clock, so these short pumps never fire it
    // before the assertion below.
    for (var i = 0; i < 100 && EmoteUrlProvider.debugStreamState(url)?.hasCodec != true; i++) {
      await tester.pump(const Duration(milliseconds: 10));
      await landDecode(tester);
    }
    await tester.pump();
    await landDecode(tester);
    expect(EmoteUrlProvider.debugStreamState(url)!.emitted, 0);

    for (var i = 0; i < 8 && EmoteUrlProvider.debugStreamState(url)!.emitted == 0; i++) {
      await tester.pump(const Duration(milliseconds: 300));
      await landDecode(tester);
      await tester.pump();
    }
    expect(
      EmoteUrlProvider.debugStreamState(url)!.emitted,
      greaterThan(0),
      reason: 'one rejected frame stopped playback for good',
    );
    stream.removeListener(listener);
  });

  testWidgets('a stalled codec reopens and resumes', (tester) async {
    // A decode that never returns burns its watchdog, three retries, and then
    // one codec reopen. The reopened codec must emit again.
    final webp = File('test/fixtures/7tv_transparent_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (_) async => webp;
    var opens = 0;
    EmoteUrlProvider.debugCodecOpenOverride = (bytes) async {
      opens++;
      final inner = await ui.instantiateImageCodec(bytes);
      return opens == 1 ? _StuckCodec() : inner;
    };

    const url = 'https://capture.test/reopen.webp';
    final stream = EmoteUrlProvider(url, images: images).resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener((_, _) {}, onError: (_, _) {});
    stream.addListener(listener);
    await tester.pump();

    // Four 1s timeouts: retries 1..3, then the reopen.
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 1100));
      await tester.pump(const Duration(milliseconds: 300));
    }
    for (var i = 0; i < 10 && (EmoteUrlProvider.debugStreamState(url)?.emitted ?? 0) == 0; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await landDecode(tester);
      await tester.pump();
    }
    expect(opens, greaterThanOrEqualTo(2), reason: 'the stalled codec was never reopened');
    expect(
      EmoteUrlProvider.debugStreamState(url)!.emitted,
      greaterThan(0),
      reason: 'the reopened stream stayed frozen',
    );
    stream.removeListener(listener);
  });

  testWidgets('a stream that stalls again after a reopen reopens again', (tester) async {
    // The first stall burns its retries and one reopen. The reopened codec
    // emits a frame, then stalls. A permanent freeze here would leave the
    // emote stuck until the app restarts.
    final webp = File('test/fixtures/7tv_transparent_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (_) async => webp;
    var opens = 0;
    EmoteUrlProvider.debugCodecOpenOverride = (bytes) async {
      opens++;
      if (opens == 1) return _StuckCodec();
      final inner = await ui.instantiateImageCodec(bytes);
      if (opens == 2) return _OneThenStallCodec(inner);
      return inner;
    };

    const url = 'https://capture.test/reopen-twice.webp';
    final stream = EmoteUrlProvider(url, images: images).resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener((_, _) {}, onError: (_, _) {});
    stream.addListener(listener);
    await tester.pump();

    // First stall: timeout, retries, then the one reopen.
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 1100));
      await tester.pump(const Duration(milliseconds: 300));
    }
    // The reopened codec emits one frame, then stalls. Let the second stall
    // exhaust its retries and the stall watchdog pass, stopping as soon as
    // the reopened stream emits so no stalled decode is left in flight.
    for (var i = 0; i < 30 && (opens < 3 || (EmoteUrlProvider.debugStreamState(url)?.emitted ?? 0) == 0); i++) {
      await tester.pump(const Duration(milliseconds: 600));
      await landDecode(tester);
      await tester.pump();
    }

    expect(opens, greaterThanOrEqualTo(3), reason: 'a second stall after one reopen froze for good');
    expect(
      EmoteUrlProvider.debugStreamState(url)?.emitted ?? 0,
      greaterThan(0),
      reason: 'the second reopen never emitted',
    );
    stream.removeListener(listener);
  });

  testWidgets('a decode abandoned by dispose frees its slot', (tester) async {
    // A row can be disposed while its next frame is decoding. Cancelling the
    // watchdog then leaves the engine future pending forever, so the slot
    // must be handed back or three rows stall every emote's tick.
    final gif = File('test/fixtures/7tv_kiss_2x.gif').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (_) async => gif;
    EmoteUrlProvider.debugCodecOpenOverride = (_) async => _StuckCodec();

    const url = 'https://capture.test/stuck-decode.gif';
    final provider = EmoteUrlProvider(url, images: images);
    final completer = provider.loadImage(provider, (_, {getTargetSize}) => throw UnimplementedError());
    final listener = ImageStreamListener((_, _) {}, onError: (_, _) {});
    completer.addListener(listener);
    await tester.pump();
    await tester.pump();
    expect(EmoteUrlProvider.debugDecodeSlots, (1, 0));

    completer.removeListener(listener);
    completer.maybeDispose();
    await tester.pump();
    expect(EmoteUrlProvider.debugDecodeSlots, (
      0,
      0,
    ), reason: 'the abandoned decode kept its slot, so three of them stop the tick');
    expect(EmoteUrlProvider.debugDecodingUrls, isEmpty);
  });

  testWidgets('a reopen while a decode is in flight frees its slot', (tester) async {
    // Reopening a stuck codec cancels its decode watchdog. The abandoned
    // decode must hand its slot back, or three of them stall every waiting
    // emote and they stay loading until the app restarts.
    final gif = File('test/fixtures/7tv_kiss_2x.gif').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (_) async => gif;
    var opens = 0;
    EmoteUrlProvider.debugCodecOpenOverride = (_) {
      opens++;
      return opens == 1 ? Future<ui.Codec>.value(_StuckCodec()) : Completer<ui.Codec>().future;
    };

    const url = 'https://capture.test/reopen-slot.gif';
    final provider = EmoteUrlProvider(url, images: images);
    final completer = provider.loadImage(provider, (_, {getTargetSize}) => throw UnimplementedError());
    final listener = ImageStreamListener((_, _) {}, onError: (_, _) {});
    completer.addListener(listener);
    await tester.pump();
    await tester.pump();
    expect(EmoteUrlProvider.debugDecodeSlots, (1, 0));

    EmoteUrlProvider.debugReopen(url);
    await tester.pump();
    expect(EmoteUrlProvider.debugDecodeSlots, (0, 0), reason: 'the reopen abandoned a decode without freeing its slot');

    completer.removeListener(listener);
    completer.maybeDispose();
  });

  testWidgets('a full decode pool logs the stuck emote and its holders', (tester) async {
    // An emote that never emitted a frame is invisible to the stall watchdog.
    // A full pool with one waiting must still leave a diagnostic naming the
    // slot count, the waiter count and the codecs holding the slots.
    final gif = File('test/fixtures/7tv_kiss_2x.gif').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (_) async => gif;
    EmoteUrlProvider.debugCodecOpenOverride = (_) async => _StuckCodec();
    EmoteUrlProvider.debugNoFrameLog = null;
    EmoteUrlProvider.debugPoolLog = null;

    final completers = <ImageStreamCompleter>[];
    final listeners = <ImageStreamListener>[];
    for (var i = 0; i < 4; i++) {
      final provider = EmoteUrlProvider('https://capture.test/pool-$i.gif', images: images);
      final completer = provider.loadImage(provider, (_, {getTargetSize}) => throw UnimplementedError());
      final listener = ImageStreamListener((_, _) {}, onError: (_, _) {});
      completer.addListener(listener);
      completers.add(completer);
      listeners.add(listener);
    }
    for (var i = 0; i < 10 && EmoteUrlProvider.debugDecodeSlots != (3, 1); i++) {
      await tester.pump();
    }
    expect(EmoteUrlProvider.debugDecodeSlots, (3, 1), reason: 'three decodes hold the pool and one waits');

    final nowUs = EmoteUrlProvider.debugActiveUs;
    EmoteUrlProvider.debugCheckStalls(nowUs + 6000000);
    EmoteUrlProvider.debugCheckStalls(nowUs + 11000000);

    expect(EmoteUrlProvider.debugNoFrameLog, contains('noframe'));
    expect(EmoteUrlProvider.debugNoFrameLog, contains('inflight=3'));
    expect(EmoteUrlProvider.debugNoFrameLog, contains('waiters=1'));
    expect(EmoteUrlProvider.debugPoolLog, contains('pool stuck'));
    expect(EmoteUrlProvider.debugPoolLog, contains('inflight=3'));
    expect(EmoteUrlProvider.debugPoolLog, contains('waiters=1'));
    expect(EmoteUrlProvider.debugPoolLog, contains('holders='));

    for (var i = 0; i < completers.length; i++) {
      completers[i].removeListener(listeners[i]);
      completers[i].maybeDispose();
    }
    await tester.pump();
  });

  testWidgets('animated twitch emotes route through the custom loop', (tester) async {
    // Animated Twitch emotes engine-streamed every frame off the capture
    // budget, a silent cost no counter named. Exact catalog metadata puts
    // them on the custom loop like any other provider.
    Emote emote(EmoteMeta meta, {required bool animated}) =>
        Emote(id: '1', code: 'Kappa', meta: meta, isAnimated: animated);
    final animatedTwitch = emote(const TwitchMeta(kind: TwitchEmoteKind.standard), animated: true);
    expect(
      emoteUsesCustomLoop(animatedTwitch, animateGifs: true),
      isTrue,
      reason: 'animated twitch emotes decode every frame forever on the stock path',
    );
    expect(emoteUsesCustomLoop(animatedTwitch, animateGifs: false), isTrue);

    // A tag-fallback twitch emote reads as static and stays stock: its
    // URL may serve a gif the message tag never announced.
    final fallbackTwitch = emote(const TwitchMeta(kind: TwitchEmoteKind.standard), animated: false);
    expect(
      emoteUsesCustomLoop(fallbackTwitch, animateGifs: true),
      isFalse,
      reason: 'fallback emotes read as static and must keep the stock path',
    );

    final animatedBttv = emote(const BttvMeta(), animated: true);
    expect(emoteUsesCustomLoop(animatedBttv, animateGifs: true), isTrue);
  });
}

/// Real codec whose frame never lands, like a stalled engine decode.
class _StuckCodec implements ui.Codec {
  @override
  int get frameCount => 2;

  @override
  int get repetitionCount => -1;

  @override
  Future<ui.FrameInfo> getNextFrame() => Completer<ui.FrameInfo>().future;

  @override
  void dispose() {}
}

/// Real codec that emits one frame, then never returns another.
class _OneThenStallCodec implements ui.Codec {
  _OneThenStallCodec(this._inner);

  final ui.Codec _inner;
  int _calls = 0;

  @override
  int get frameCount => _inner.frameCount;

  @override
  int get repetitionCount => _inner.repetitionCount;

  @override
  Future<ui.FrameInfo> getNextFrame() {
    if (_calls++ == 0) return _inner.getNextFrame();
    return Completer<ui.FrameInfo>().future;
  }

  @override
  void dispose() => _inner.dispose();
}

/// Real codec whose frames land late, so the stream grid falls behind.
class _SlowCodec implements ui.Codec {
  _SlowCodec(this._inner, this._delay, {required this.frameCount});

  final ui.Codec _inner;
  final Duration _delay;

  @override
  final int frameCount;

  @override
  int get repetitionCount => -1;

  @override
  Future<ui.FrameInfo> getNextFrame() async {
    await Future<void>.delayed(_delay);
    return _inner.getNextFrame();
  }

  @override
  void dispose() => _inner.dispose();
}

/// Real codec that rejects the frames [failWhen] selects.
class _FlakyCodec implements ui.Codec {
  _FlakyCodec(this._inner, this.failWhen);

  final ui.Codec _inner;
  final bool Function() failWhen;

  @override
  int get frameCount => _inner.frameCount;

  @override
  int get repetitionCount => _inner.repetitionCount;

  @override
  Future<ui.FrameInfo> getNextFrame() async {
    if (failWhen()) throw StateError('engine rejected the frame');
    return _inner.getNextFrame();
  }

  @override
  void dispose() => _inner.dispose();
}
