import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

/// Work counters for battery tuning. Toggle at runtime from Dev settings;
/// logs one `[perf]` line per [window] and feeds the on-screen overlay.
class PerfProbe {
  PerfProbe._();

  static bool enabled = false;
  static const Duration window = Duration(seconds: 10);

  /// One timer creation in this many records its call site.
  static const int _sampleEvery = 64;

  static int _frames = 0;
  static int _buildUs = 0;
  static int _rasterUs = 0;
  static int _timerFires = 0;
  static int _timerCreates = 0;
  static int messages = 0;
  static bool _started = false;
  static final Map<String, int> _sites = {};
  static final Map<String, int Function()> _gauges = {};
  static final List<Map<String, int>> _counters = [];

  static void setEnabled(bool value) {
    enabled = value;
    if (value) start();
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

  static void start() {
    if (_started) return;
    _started = true;
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
    Timer.periodic(window, (_) => _flush());
  }

  static void _onTimings(List<FrameTiming> timings) {
    if (!enabled) return;
    for (final t in timings) {
      _frames++;
      _buildUs += t.buildDuration.inMicroseconds;
      _rasterUs += t.rasterDuration.inMicroseconds;
    }
  }

  static void _flush() {
    if (!enabled) return;
    final top = _sites.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    final sites = top.take(6).map((e) => '${e.key}x${e.value * _sampleEvery}').join(' ');
    debugPrint(
      '[perf] frames=$_frames build=${_buildUs ~/ 1000}ms '
      'raster=${_rasterUs ~/ 1000}ms timers=$_timerFires '
      'created=$_timerCreates msgs=$messages '
      '${_gauges.entries.map((e) => '${e.key}=${e.value()}').join(' ')} '
      '${_counters.map((m) => m.toString()).join(' ')} '
      'sites: $sites',
    );
    for (final m in _counters) {
      m.clear();
    }
    _frames = _buildUs = _rasterUs = 0;
    _timerFires = _timerCreates = messages = 0;
    _sites.clear();
  }

  /// Cumulative totals since the last window flush, for the overlay.
  static PerfSnapshot snapshot() => PerfSnapshot(
    frames: _frames,
    buildUs: _buildUs,
    rasterUs: _rasterUs,
    timerFires: _timerFires,
    timerCreates: _timerCreates,
    messages: messages,
    gauges: {for (final e in _gauges.entries) e.key: e.value()},
    sites: (_sites.entries.toList()..sort((a, b) => b.value.compareTo(a.value))).take(4).toList(),
    sampleEvery: _sampleEvery,
  );
}

class PerfSnapshot {
  const PerfSnapshot({
    required this.frames,
    required this.buildUs,
    required this.rasterUs,
    required this.timerFires,
    required this.timerCreates,
    required this.messages,
    required this.gauges,
    required this.sites,
    required this.sampleEvery,
  });

  final int frames;
  final int buildUs;
  final int rasterUs;
  final int timerFires;
  final int timerCreates;
  final int messages;
  final Map<String, int> gauges;
  final List<MapEntry<String, int>> sites;
  final int sampleEvery;
}
