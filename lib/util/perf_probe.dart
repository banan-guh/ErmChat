import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

/// On-demand work counters. Start a timed capture from adb via the dev
/// portal; it logs one `[perf]` line per [window] and a final summary.
class PerfProbe {
  PerfProbe._();

  static bool enabled = false;
  static const Duration window = Duration(seconds: 10);

  /// One timer creation in this many records its call site.
  static const int _sampleEvery = 64;

  /// Frame budget, recomputed from the display refresh rate at capture start.
  static int _budgetUs = 16667;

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
  static final Map<String, int> _sites = {};
  static final Map<String, int Function()> _gauges = {};
  static final List<Map<String, int>> _counters = [];

  /// Starts a bounded capture. Call again to restart the window.
  static void startCapture({Duration duration = const Duration(seconds: 30)}) {
    _startedOnce();
    _periodic?.cancel();
    _stop?.cancel();
    _reset();
    enabled = true;
    _budgetUs = _readBudgetUs();
    _lastCpuMs = _readCpuMs() ?? 0;
    debugPrint('[perf] capture ${duration.inSeconds}s start budget=${_ms(_budgetUs)}ms');
    _periodic = Timer.periodic(window, (_) => _flush('tick'));
    _stop = Timer(duration, () => stopCapture());
  }

  static int _readBudgetUs() {
    final views = SchedulerBinding.instance.platformDispatcher.views;
    final hz = views.isEmpty ? 60.0 : views.first.display.refreshRate;
    return (1000000 / (hz > 1 ? hz : 60)).round();
  }

  /// Ends the capture now, logging the final partial window.
  static void stopCapture() {
    if (!enabled) return;
    _flush('end');
    enabled = false;
    _periodic?.cancel();
    _stop?.cancel();
    _periodic = null;
    _stop = null;
    debugPrint('[perf] capture end');
  }

  /// Installs the frame-timing callback without starting a capture.
  static void init() => _startedOnce();

  static void _startedOnce() {
    if (_started) return;
    _started = true;
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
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

  static void _onTimings(List<FrameTiming> timings) {
    if (!enabled) return;
    for (final t in timings) {
      final build = t.buildDuration.inMicroseconds;
      final raster = t.rasterDuration.inMicroseconds;
      _frames++;
      _buildUs += build;
      _rasterUs += raster;
      // Pipeline jank is totalSpan, not build+raster; they overlap.
      if (t.totalSpan.inMicroseconds > _budgetUs) _overBudget++;
      _buildSamples.add(build);
      _rasterSamples.add(raster);
      _spanSamples.add(t.totalSpan.inMicroseconds);
    }
  }

  static PerfStats _stats(List<int> samples) {
    if (samples.isEmpty) return const PerfStats(avgUs: 0, p95Us: 0, maxUs: 0);
    final sorted = [...samples]..sort();
    final sum = sorted.fold<int>(0, (a, b) => a + b);
    final p95 = sorted[((sorted.length - 1) * 0.95).round()];
    return PerfStats(avgUs: sum ~/ sorted.length, p95Us: p95, maxUs: sorted.last);
  }

  static void _flush(String tag) {
    if (!enabled) return;
    final top = _sites.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    final sites = top.take(6).map((e) => '${e.key}x${e.value * _sampleEvery}').join(' ');
    final build = _stats(_buildSamples);
    final raster = _stats(_rasterSamples);
    final span = _stats(_spanSamples);
    final fps = _frames / window.inSeconds;
    final cpuNow = _readCpuMs();
    final cpuMs = cpuNow == null ? 0 : (cpuNow - _lastCpuMs).clamp(0, 1 << 30);
    if (cpuNow != null) _lastCpuMs = cpuNow;
    final cpuPct = cpuMs * 100 / window.inMilliseconds;
    final rssMb = ProcessInfo.currentRss ~/ (1024 * 1024);
    debugPrint(
      '[perf] $tag ${fps.toStringAsFixed(1)}fps f=$_frames '
      'build ${_ms(build.avgUs)}/${_ms(build.p95Us)}/${_ms(build.maxUs)}ms '
      'raster ${_ms(raster.avgUs)}/${_ms(raster.p95Us)}/${_ms(raster.maxUs)}ms '
      'span ${_ms(span.avgUs)}/${_ms(span.p95Us)}/${_ms(span.maxUs)}ms '
      'jank=$_overBudget budget=${_ms(_budgetUs)}ms '
      'cpu=${cpuMs}ms(${cpuPct.toStringAsFixed(0)}%) rss=${rssMb}MB '
      'timers=$_timerFires created=$_timerCreates msgs=$messages '
      '${_gauges.entries.map((e) => '${e.key}=${e.value()}').join(' ')} '
      '${_counters.map((m) => m.toString()).join(' ')} '
      'sites: $sites',
    );
    _reset();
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

  /// Totals since the last window flush, for the overlay.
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
    gauges: {for (final e in _gauges.entries) e.key: e.value()},
    sites: (_sites.entries.toList()..sort((a, b) => b.value.compareTo(a.value))).take(4).toList(),
    sampleEvery: _sampleEvery,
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
    required this.gauges,
    required this.sites,
    required this.sampleEvery,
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
  final Map<String, int> gauges;
  final List<MapEntry<String, int>> sites;
  final int sampleEvery;
}
