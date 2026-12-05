// Shared-pump vs per-emote callback bench for animated emote playback.
//
// Run: flutter test -r expanded tool/emote_pump_bench_test.dart
//
// Steady state array playback (a captured cycle replayed by `_onAppFrame`)
// is the hot path: once an emote streams one full cycle it replays from
// memory, so a busy chat pays this scheduling on every frame. Streaming
// decodes and the setImage/clone fan-out are identical under both designs,
// so they are excluded on purpose. This measures only the scheduling and
// phase math fan-out: frame callbacks per frame, shared tick timers alive
// per frame, and CPU wall time per simulated second of 60fps playback.
//
// Method:
// * Part A uses the REAL EmoteUrlProvider.runOnTick inside fakeAsync and
//   counts shared tick timers and callback fan-out per frame.
// * Part B times a MODEL of the exact per-emote `_onAppFrame` integer ops
//   (elapsed gap, frame-offset scan, frame-end scan, align, register and
//   cancel one shared tick handle) versus one pump callback running the
//   same math for all emotes. Anything marked MODEL cannot run without
//   decoded images; the timer registration inside it is the real call.
// * Paused playback schedules nothing by construction (`_stopPlayback`
//   cancels timers and frame callbacks), so it is reported structurally.
import 'dart:async';

import 'package:ermchat/widgets/emote_url_provider.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

const _ns = [10, 30, 60, 100];
const _framesPerSecond = 60;
const _gapUs = 1000000 ~/ _framesPerSecond;

/// One modeled emote cycle. Durations mirror small animated emotes: a few
/// to a couple dozen frames of tens to hundreds of ms each.
class _ModelEmote {
  _ModelEmote(this.dursUs, int staggerUs)
    : totalUs = dursUs.fold(0, (a, b) => a + b),
      posUs = 0 {
    posUs = staggerUs % totalUs;
  }

  final List<int> dursUs;
  final int totalUs;
  int posUs;
  int frameIndex = 0;
}

List<_ModelEmote> _modelEmotes(int n) {
  const cycles = [
    [90000, 90000, 90000, 90000, 90000, 90000],
    [
      100000,
      100000,
      100000,
      100000,
      100000,
      100000,
      100000,
      100000,
      100000,
      100000,
    ],
    [
      65000,
      65000,
      65000,
      65000,
      65000,
      65000,
      65000,
      65000,
      65000,
      65000,
      65000,
      65000,
      65000,
      65000,
      65000,
      65000,
    ],
    [200000, 200000, 200000, 200000],
  ];
  return List.generate(
    n,
    (i) => _ModelEmote(List.of(cycles[i % cycles.length]), i * 41731),
  );
}

/// MODEL of `_onAppFrame` phase math plus the wait it hands to `runOnTick`.
/// Same integer ops as `_frameForOffset` / `_frameEndUs` (zero durations
/// guard to one vsync, remaining guard to 16ms). Returns the tick wait.
int _phaseWait(_ModelEmote e) {
  final pos = (e.posUs + _gapUs) % e.totalUs;
  e.posUs = pos;
  var acc = 0;
  var idx = e.dursUs.length - 1;
  for (var i = 0; i < e.dursUs.length; i++) {
    final d = e.dursUs[i];
    acc += d > 0 ? d : 16000;
    if (pos < acc) {
      idx = i;
      break;
    }
  }
  if (idx != e.frameIndex) e.frameIndex = idx;
  acc = 0;
  for (var i = 0; i <= e.frameIndex; i++) {
    final d = e.dursUs[i];
    acc += d > 0 ? d : 16000;
  }
  var wait = acc - pos;
  if (wait <= 0) wait = 16000;
  return wait;
}

void main() {
  test('fan-out per frame: N per-emote ticks vs one pump tick', () {
    EmoteUrlProvider.frameRate = 60;
    addTearDown(() => EmoteUrlProvider.frameRate = 60);
    for (final n in _ns) {
      final emotes = _modelEmotes(n);
      final dues = <int>{};
      final waits = <int>[];
      var currentTimers = 0;
      fakeAsync((async) {
        // Same frozen fake clock the registrations below observe.
        final nowUs = DateTime.now().microsecondsSinceEpoch;
        for (final e in emotes) {
          final wait = _phaseWait(e);
          waits.add(wait);
          // ignore: invalid_use_of_visible_for_testing_member, bench models the shared tick grid
          dues.add(nowUs + EmoteUrlProvider.alignWaitUs(wait, nowUs: nowUs));
        }
        var fired = 0;
        for (final wait in waits) {
          EmoteUrlProvider.runOnTick(wait, () => fired++);
        }
        currentTimers = async.pendingTimers.length;
        async.elapse(const Duration(seconds: 1));
        expect(fired, n, reason: 'N=$n every per-emote tick fires');
      });
      var pumpTimers = 0;
      fakeAsync((async) {
        var fired = 0;
        EmoteUrlProvider.runOnTick(_gapUs, () => fired++);
        pumpTimers = async.pendingTimers.length;
        async.elapse(const Duration(seconds: 1));
        expect(fired, 1, reason: 'N=$n the single pump tick fires');
      });
      // ignore: avoid_print, bench output is the deliverable
      print(
        'N=$n current: frameCallbacks=$n tickCallbacks=$n '
        'timers=$currentTimers (predicted ${dues.length}) | '
        'pump: frameCallbacks=1 tickCallbacks=1 timers=$pumpTimers | '
        'paused: callbacks=0 timers=0',
      );
      expect(
        currentTimers,
        dues.length,
        reason: 'N=$n bucket sharing follows aligned dues',
      );
      expect(pumpTimers, 1);
    }
  });

  testWidgets('wall time per simulated second of 60fps playback', (
    tester,
  ) async {
    EmoteUrlProvider.frameRate = 60;
    addTearDown(() => EmoteUrlProvider.frameRate = 60);
    const reps = {10: 500, 30: 250, 60: 120, 100: 80};
    await tester.runAsync(() async {
      for (final n in _ns) {
        final frames = _framesPerSecond * reps[n]!;
        final currentEmotes = _modelEmotes(n);
        final pumpEmotes = _modelEmotes(n);
        // Reused across frames so only per-frame work is timed.
        final handles = <Timer>[];
        int currentSink = 0;
        var sw = Stopwatch()..start();
        for (var f = 0; f < frames; f++) {
          for (final e in currentEmotes) {
            // MODEL of one frame callback dispatch per emote: a fresh
            // closure per emote per frame, like scheduleFrameCallback plus
            // the tick closure each emote registers from `_onAppFrame`.
            var waited = 0;
            // ignore: prefer_function_declarations_over_variables, the per-frame closure alloc is the measured cost
            final cb = () {
              final wait = _phaseWait(e);
              handles.add(EmoteUrlProvider.runOnTick(wait, () {}));
              waited = wait;
            };
            cb();
            currentSink = (currentSink + waited) & 0x3fffffff;
          }
          // Handles outlive the frame in production and fire on the tick;
          // cancelling here retires the same objects without a fake clock.
          for (final h in handles) {
            h.cancel();
          }
          handles.clear();
        }
        sw.stop();
        final currentUs = sw.elapsedMicroseconds;

        int pumpSink = 0;
        sw = Stopwatch()..start();
        for (var f = 0; f < frames; f++) {
          // MODEL of one pump callback advancing every emote on one tick.
          var frameAcc = 0;
          // ignore: prefer_function_declarations_over_variables, the single pump closure alloc is the measured cost
          final pumpCb = () {
            for (final e in pumpEmotes) {
              frameAcc = (frameAcc + _phaseWait(e)) & 0x3fffffff;
            }
            handles.add(EmoteUrlProvider.runOnTick(_gapUs, () {}));
          };
          pumpCb();
          for (final h in handles) {
            h.cancel();
          }
          handles.clear();
          pumpSink = (pumpSink + frameAcc) & 0x3fffffff;
        }
        sw.stop();
        final pumpUs = sw.elapsedMicroseconds;

        final simSeconds = frames / _framesPerSecond;
        final currentPerSimS = currentUs / simSeconds;
        final pumpPerSimS = pumpUs / simSeconds;
        // ignore: avoid_print, bench output is the deliverable
        print(
          'N=$n current: ${(currentPerSimS / 1000).toStringAsFixed(2)}ms CPU '
          'per simulated second '
          '(${(currentPerSimS / _framesPerSecond).toStringAsFixed(2)}us/frame) | '
          'pump: ${(pumpPerSimS / 1000).toStringAsFixed(2)}ms per sim second '
          '(${(pumpPerSimS / _framesPerSecond).toStringAsFixed(2)}us/frame) | '
          'saved: ${((currentPerSimS - pumpPerSimS) / 1000).toStringAsFixed(2)}ms/sim-s '
          'sinks=$currentSink/$pumpSink',
        );
        expect(currentSink, pumpSink, reason: 'N=$n same math both sides');
      }
    });
  });
}
