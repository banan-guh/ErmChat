import 'dart:async';

import 'package:flutter/material.dart';

import '../util/perf_probe.dart';

/// On-screen perf readout, visible while [PerfProbe.enabled].
class PerfOverlay extends StatefulWidget {
  const PerfOverlay({super.key});

  @override
  State<PerfOverlay> createState() => _PerfOverlayState();
}

class _PerfOverlayState extends State<PerfOverlay> {
  Timer? _timer;
  bool _visible = false;
  int _frames = 0;
  int _buildUs = 0;
  int _rasterUs = 0;
  int _fires = 0;
  int _creates = 0;
  int _msgs = 0;
  String _line = '';
  String _extra = '';

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  static int _delta(int now, int prev) => now >= prev ? now - prev : now;

  void _tick() {
    if (!PerfProbe.enabled) {
      if (_visible && mounted) setState(() => _visible = false);
      return;
    }
    final s = PerfProbe.snapshot();
    final frames = _delta(s.frames, _frames);
    final buildUs = _delta(s.buildUs, _buildUs);
    final rasterUs = _delta(s.rasterUs, _rasterUs);
    final fires = _delta(s.timerFires, _fires);
    final creates = _delta(s.timerCreates, _creates);
    final msgs = _delta(s.messages, _msgs);
    _frames = s.frames;
    _buildUs = s.buildUs;
    _rasterUs = s.rasterUs;
    _fires = s.timerFires;
    _creates = s.timerCreates;
    _msgs = s.messages;
    final build = frames == 0 ? 0.0 : buildUs / frames / 1000;
    final raster = frames == 0 ? 0.0 : rasterUs / frames / 1000;
    final gauges = s.gauges.entries.map((e) => '${e.key}=${e.value}').join(' ');
    final sites = s.sites.map((e) => '${e.key}x${e.value * s.sampleEvery}').join(' ');
    if (!mounted) return;
    setState(() {
      _visible = true;
      _line = '$frames fps  build ${build.toStringAsFixed(1)}ms  raster ${raster.toStringAsFixed(1)}ms';
      _extra = [
        'msg $msgs/s  timers $fires/s  created $creates/s',
        if (gauges.isNotEmpty) gauges,
        if (sites.isNotEmpty) 'top $sites',
      ].join('\n');
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible) return const SizedBox.shrink();
    return IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.72), borderRadius: BorderRadius.circular(6)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: DefaultTextStyle(
            style: const TextStyle(color: Colors.white, fontFamily: 'monospace', fontSize: 10, height: 1.35),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [Text(_line), Text(_extra)],
            ),
          ),
        ),
      ),
    );
  }
}
