import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';

import 'log.dart';
import 'memory_map.dart';

/// On-demand work counters. Start a capture from Dev settings > Performance
/// (or the `ermchat/dev` adb portal on Android); it logs a compact `[perf]`
/// line per [window] and a final summary, and keeps them in [AppLog] even in
/// a release build with debug logging off.
class PerfProbe {
  PerfProbe._();

  static bool enabled = false;

  /// Fires when [enabled] changes, so the overlay can own its timer only
  /// while a capture runs.
  static final ValueNotifier<bool> enabledState = ValueNotifier(false);

  static const Duration window = Duration(seconds: 10);

  /// One timer creation in this many records its call site.
  static const int _sampleEvery = 64;

  /// Boot clock, started the first time this class is touched. In `main`
  /// that is before the binding and the first widget, so marks are close to
  /// process start without a platform call.
  static final Stopwatch _boot = Stopwatch()..start();
  static final List<MapEntry<String, int>> _bootMarks = [];

  /// Frame budget, recomputed from the display refresh rate at capture start.
  static int _budgetUs = 16667;

  static final Stopwatch _capture = Stopwatch();
  static int _lastFlushUs = 0;
  static int _totalFrames = 0;

  static int _frames = 0;
  static int _buildUs = 0;
  static int _rasterUs = 0;
  static int _timerFires = 0;
  static int _timerCreates = 0;
  static int _overBudget = 0;
  static int messages = 0;
  static int _lastCpuMs = 0;
  static bool _started = false;
  static Timer? _periodic;
  static Timer? _stop;
  static final List<int> _buildSamples = [];
  static final List<int> _rasterSamples = [];
  static final List<int> _spanSamples = [];
  static final List<int> _histogram = [0, 0, 0, 0, 0];
  static int _windowWorstUs = 0;
  static int _windowWorstAtUs = 0;
  static int _worstUs = 0;
  static int _worstAtUs = 0;
  static final Map<String, int> _sites = {};
  static final Map<String, int Function()> _gauges = {};
  static final List<Map<String, int>> _counters = [];

  /// Buckets by total frame span, in ms: <8, 8-16, 16-33, 33-50, >=50.
  static const List<String> histogramLabels = ['<8', '8-16', '16-33', '33-50', '50+'];

  /// Starts a capture. Without [duration] it runs until [stopCapture].
  static void startCapture({Duration? duration}) {
    _startedOnce();
    _periodic?.cancel();
    _stop?.cancel();
    _reset();
    _capture
      ..reset()
      ..start();
    _lastFlushUs = 0;
    _totalFrames = 0;
    _worstUs = 0;
    _worstAtUs = 0;
    enabled = true;
    enabledState.value = true;
    _budgetUs = _readBudgetUs();
    _lastCpuMs = _readCpuMs() ?? 0;
    final span = duration == null ? 'until stopped' : '${duration.inSeconds}s';
    logDebug('[perf] capture $span start budget=${_ms(_budgetUs)}ms${_bootLine()}', persist: true);
    _periodic = Timer.periodic(window, (_) => _flush('tick'));
    _stop = duration == null ? null : Timer(duration, stopCapture);
  }

  static int _readBudgetUs() {
    final views = SchedulerBinding.instance.platformDispatcher.views;
    final hz = views.isEmpty ? 60.0 : views.first.display.refreshRate;
    return (1000000 / (hz > 1 ? hz : 60)).round();
  }

  /// Ends the capture now, logging the final partial window and totals.
  static void stopCapture() {
    if (!enabled) return;
    // Keep the final window in the snapshot, so the screen still shows the
    // numbers after Stop. A new start resets them.
    _flush('end', reset: false);
    enabled = false;
    enabledState.value = false;
    _periodic?.cancel();
    _stop?.cancel();
    _periodic = null;
    _stop = null;
    _capture.stop();
    final elapsedUs = _capture.elapsedMicroseconds;
    final fps = elapsedUs > 0 ? _totalFrames * 1000000 / elapsedUs : 0.0;
    logDebug(
      '[perf] stopped ${fps.toStringAsFixed(1)}fps frames=$_totalFrames '
      'in ${_secs(elapsedUs)}s peak=${_ms(_worstUs)}ms@${_secs(_worstAtUs)}s${_bootLine()}',
      persist: true,
    );
    // Split the memory the outside world calls "Unknown" by mapping owner.
    unawaited(MemoryMap.dump());
  }

  /// Installs the frame-timing callback without starting a capture.
  static void init() => _startedOnce();

  /// Time since the capture started, for the live screen.
  static Duration get captureElapsed => _capture.elapsed;

  /// Frame budget in microseconds, from the display refresh rate.
  static int get budgetUs => _budgetUs;

  /// Records [name] at this many ms since the boot clock started. Repeated
  /// names keep the first mark.
  static void markBoot(String name) {
    if (_bootMarks.any((e) => e.key == name)) return;
    _bootMarks.add(MapEntry(name, _boot.elapsedMilliseconds));
  }

  static String _bootLine() {
    if (_bootMarks.isEmpty) return '';
    return ' boot ${_bootMarks.map((e) => '${e.key}=${e.value}ms').join(' ')}';
  }

  static void _startedOnce() {
    if (_started) return;
    _started = true;
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
    // Image cache state, so a capture shows the emote footprint in bytes.
    gauge('imgBytes', () => PaintingBinding.instance.imageCache.currentSizeBytes);
    gauge('imgEntries', () => PaintingBinding.instance.imageCache.currentSize);
    // Whole-process resident memory: Dart heap, native and decoded pixels.
    gauge('rss', () => ProcessInfo.currentRss);
  }

  /// Adds a counter map logged and cleared every window.
  static void counters(Map<String, int> map) {
    if (!_counters.contains(map)) _counters.add(map);
  }

  /// Adds a value sampled into every log line.
  static void gauge(String name, int Function() read) => _gauges[name] = read;

  /// Zone that counts timer creations and fires. Installed always so a
  /// runtime toggle can start counting, gated by [enabled].
  static ZoneSpecification get zoneSpec => ZoneSpecification(
    createTimer: (self, parent, zone, duration, f) {
      if (enabled) _noteCreate();
      return parent.createTimer(zone, duration, () {
        if (enabled) _timerFires++;
        f();
      });
    },
    createPeriodicTimer: (self, parent, zone, period, f) {
      if (enabled) _noteCreate();
      return parent.createPeriodicTimer(zone, period, (t) {
        if (enabled) _timerFires++;
        f(t);
      });
    },
  );

  static void _noteCreate() {
    _timerCreates++;
    if ((_timerCreates - 1) % _sampleEvery != 0) return;
    final site = _callSite(StackTrace.current);
    _sites[site] = (_sites[site] ?? 0) + 1;
  }

  /// First app frame outside this file and the async runtime.
  static String _callSite(StackTrace stack) {
    for (final line in stack.toString().split('\n')) {
      if (!line.contains('package:ermchat/')) continue;
      if (line.contains('perf_probe.dart')) continue;
      final start = line.indexOf('package:ermchat/');
      final end = line.indexOf(')', start);
      final at = line.substring(start + 16, end < 0 ? line.length : end);
      final name = line.substring(0, start).trim();
      final fn = name.replaceFirst(RegExp(r'^#\d+\s+'), '').split(' (').first;
      return '$fn@$at';
    }
    return '<external>';
  }

  static int _bucket(int spanUs) {
    if (spanUs < 8000) return 0;
    if (spanUs < 16000) return 1;
    if (spanUs < 33000) return 2;
    if (spanUs < 50000) return 3;
    return 4;
  }

  static void _onTimings(List<FrameTiming> timings) {
    if (!enabled) return;
    for (final t in timings) {
      final build = t.buildDuration.inMicroseconds;
      final raster = t.rasterDuration.inMicroseconds;
      final span = t.totalSpan.inMicroseconds;
      _frames++;
      _totalFrames++;
      _buildUs += build;
      _rasterUs += raster;
      // Pipeline jank is totalSpan, not build+raster; they overlap.
      if (span > _budgetUs) _overBudget++;
      _buildSamples.add(build);
      _rasterSamples.add(raster);
      _spanSamples.add(span);
      _histogram[_bucket(span)]++;
      if (span > _windowWorstUs) {
        _windowWorstUs = span;
        _windowWorstAtUs = _capture.elapsedMicroseconds;
      }
      if (span > _worstUs) {
        _worstUs = span;
        _worstAtUs = _windowWorstAtUs;
      }
    }
  }

  static PerfStats _stats(List<int> samples) {
    if (samples.isEmpty) return const PerfStats(avgUs: 0, p95Us: 0, maxUs: 0);
    final sorted = [...samples]..sort();
    final sum = sorted.fold<int>(0, (a, b) => a + b);
    final p95 = sorted[((sorted.length - 1) * 0.95).round()];
    return PerfStats(avgUs: sum ~/ sorted.length, p95Us: p95, maxUs: sorted.last);
  }

  static void _flush(String tag, {bool reset = true}) {
    if (!enabled) return;
    final nowUs = _capture.elapsedMicroseconds;
    final elapsedUs = nowUs - _lastFlushUs;
    final fps = elapsedUs > 0 ? _frames * 1000000 / elapsedUs : 0.0;
    final top = _sites.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    final sites = top.take(6).map((e) => '${e.key}x${e.value * _sampleEvery}').join(' ');
    final build = _stats(_buildSamples);
    final raster = _stats(_rasterSamples);
    final span = _stats(_spanSamples);
    final cpuNow = _readCpuMs();
    final cpuMs = cpuNow == null ? 0 : (cpuNow - _lastCpuMs).clamp(0, 1 << 30);
    if (cpuNow != null) _lastCpuMs = cpuNow;
    final cpuPct = elapsedUs > 0 ? cpuMs * 100000 / elapsedUs : 0;
    final cpu = cpuNow == null ? 'n/a' : '${cpuMs}ms(${cpuPct.toStringAsFixed(0)}%)';
    final rssMb = ProcessInfo.currentRss ~/ (1024 * 1024);
    final hist = [for (var i = 0; i < _histogram.length; i++) '${histogramLabels[i]}:${_histogram[i]}'].join('/');
    final worst = _windowWorstUs == 0 ? '-' : '${_ms(_windowWorstUs)}ms@${_secs(_windowWorstAtUs)}s';
    logDebug(
      '[perf] $tag ${fps.toStringAsFixed(1)}fps f=$_frames ${_secs(elapsedUs)}s '
      'build ${_ms(build.avgUs)}/${_ms(build.p95Us)}/${_ms(build.maxUs)}ms '
      'raster ${_ms(raster.avgUs)}/${_ms(raster.p95Us)}/${_ms(raster.maxUs)}ms '
      'span ${_ms(span.avgUs)}/${_ms(span.p95Us)}/${_ms(span.maxUs)}ms '
      'jank=$_overBudget budget=${_ms(_budgetUs)}ms '
      'hist=$hist worst=$worst peak=${_ms(_worstUs)}ms@${_secs(_worstAtUs)}s '
      'cpu=$cpu rss=${rssMb}MB '
      'timers=$_timerFires created=$_timerCreates msgs=$messages '
      '${_gauges.entries.map((e) => '${e.key}=${e.value()}').join(' ')} '
      '${_counters.map((m) => m.toString()).join(' ')} '
      'sites: $sites${_bootLine()}',
      persist: true,
    );
    if (reset) {
      _lastFlushUs = nowUs;
      _reset();
    }
  }

  static void _reset() {
    for (final m in _counters) {
      m.clear();
    }
    _frames = _buildUs = _rasterUs = 0;
    _timerFires = _timerCreates = messages = _overBudget = 0;
    _buildSamples.clear();
    _rasterSamples.clear();
    _spanSamples.clear();
    for (var i = 0; i < _histogram.length; i++) {
      _histogram[i] = 0;
    }
    _windowWorstUs = 0;
    _windowWorstAtUs = 0;
    _sites.clear();
  }

  /// Process CPU time in ms from /proc/self/stat (CLK_TCK is 100 on Linux
  /// and Android); null where the file is unavailable (iOS).
  static int? _readCpuMs() {
    try {
      final raw = File('/proc/self/stat').readAsStringSync();
      final fields = raw.substring(raw.lastIndexOf(')') + 2).split(' ');
      final ticks = int.parse(fields[11]) + int.parse(fields[12]);
      return ticks * 10;
    } catch (_) {
      return null;
    }
  }

  static String _ms(int us) => (us / 1000).toStringAsFixed(1);

  static String _secs(int us) => (us / 1000000).toStringAsFixed(1);

  /// Bucket index for a total span, exposed for the boundary test.
  @visibleForTesting
  static int histogramBucket(int spanUs) => _bucket(spanUs);

  /// Counts one synthetic frame, for tests that cannot inject FrameTiming.
  @visibleForTesting
  static void recordSpanForTest(int spanUs, {int atUs = 0}) {
    _frames++;
    _totalFrames++;
    _histogram[_bucket(spanUs)]++;
    if (spanUs > _windowWorstUs) {
      _windowWorstUs = spanUs;
      _windowWorstAtUs = atUs;
    }
    if (spanUs > _worstUs) {
      _worstUs = spanUs;
      _worstAtUs = atUs;
    }
  }

  /// Clears capture state and timers between tests.
  @visibleForTesting
  static void resetForTest() {
    _periodic?.cancel();
    _stop?.cancel();
    _periodic = null;
    _stop = null;
    enabled = false;
    enabledState.value = false;
    _capture
      ..stop()
      ..reset();
    _reset();
    _totalFrames = 0;
    _worstUs = 0;
    _worstAtUs = 0;
    _lastFlushUs = 0;
    _bootMarks.clear();
  }

  static int get _windowElapsedUs => _capture.elapsedMicroseconds - _lastFlushUs;

  static double get _windowFps {
    final us = _windowElapsedUs;
    return us > 0 ? _frames * 1000000 / us : 0;
  }

  /// Totals since the last window flush, for the overlay and the screen.
  static PerfSnapshot snapshot() => PerfSnapshot(
    frames: _frames,
    buildUs: _buildUs,
    rasterUs: _rasterUs,
    timerFires: _timerFires,
    timerCreates: _timerCreates,
    overBudget: _overBudget,
    messages: messages,
    build: _stats(_buildSamples),
    raster: _stats(_rasterSamples),
    span: _stats(_spanSamples),
    gauges: {for (final e in _gauges.entries) e.key: e.value()},
    sites: (_sites.entries.toList()..sort((a, b) => b.value.compareTo(a.value))).take(4).toList(),
    sampleEvery: _sampleEvery,
    histogram: List<int>.unmodifiable(_histogram),
    totalFrames: _totalFrames,
    totalElapsedUs: _capture.elapsedMicroseconds,
    worstUs: _worstUs,
    worstAtUs: _worstAtUs,
    elapsedUs: _windowElapsedUs,
    fps: _windowFps,
    bootMarks: List<MapEntry<String, int>>.unmodifiable(_bootMarks),
  );
}

class PerfStats {
  const PerfStats({required this.avgUs, required this.p95Us, required this.maxUs});

  final int avgUs;
  final int p95Us;
  final int maxUs;
}

class PerfSnapshot {
  const PerfSnapshot({
    required this.frames,
    required this.buildUs,
    required this.rasterUs,
    required this.timerFires,
    required this.timerCreates,
    required this.overBudget,
    required this.messages,
    required this.build,
    required this.raster,
    required this.span,
    required this.gauges,
    required this.sites,
    required this.sampleEvery,
    required this.histogram,
    required this.totalFrames,
    required this.totalElapsedUs,
    required this.worstUs,
    required this.worstAtUs,
    required this.elapsedUs,
    required this.fps,
    required this.bootMarks,
  });

  final int frames;
  final int buildUs;
  final int rasterUs;
  final int timerFires;
  final int timerCreates;
  final int overBudget;
  final int messages;
  final PerfStats build;
  final PerfStats raster;
  final PerfStats span;
  final Map<String, int> gauges;
  final List<MapEntry<String, int>> sites;
  final int sampleEvery;
  final List<int> histogram;
  final int totalFrames;
  final int totalElapsedUs;
  final int worstUs;
  final int worstAtUs;
  final int elapsedUs;
  final double fps;
  final List<MapEntry<String, int>> bootMarks;
}
