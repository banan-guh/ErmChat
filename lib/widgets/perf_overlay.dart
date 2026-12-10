import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../util/perf_probe.dart';

/// On-screen perf readout, visible while a capture runs. Owns a 1s timer
/// only while [PerfProbe.enabledState] is true; mounted only when the Dev
/// settings overlay toggle is on.
class PerfOverlay extends StatefulWidget {
  const PerfOverlay({super.key});

  @override
  State<PerfOverlay> createState() => _PerfOverlayState();
}

class _PerfOverlayState extends State<PerfOverlay> {
  Timer? _timer;
  bool _visible = false;
  int _frames = 0;
  int _fires = 0;
  int _creates = 0;
  int _budget = 0;
  int _msgs = 0;
  String _line = '';
  String _extra = '';

  @override
  void initState() {
    super.initState();
    PerfProbe.enabledState.addListener(_sync);
    _sync();
  }

  @override
  void dispose() {
    PerfProbe.enabledState.removeListener(_sync);
    _timer?.cancel();
    super.dispose();
  }

  void _sync() {
    if (!PerfProbe.enabled) {
      _timer?.cancel();
      _timer = null;
      if (_visible && mounted) setState(() => _visible = false);
      return;
    }
    if (_timer == null) {
      _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && PerfProbe.enabled) _tick();
      });
    }
  }

  static int _delta(int now, int prev) => now >= prev ? now - prev : now;

  static String _ms(int us) => (us / 1000).toStringAsFixed(1);

  void _tick() {
    if (!PerfProbe.enabled) {
      _sync();
      return;
    }
    final s = PerfProbe.snapshot();
    final frames = _delta(s.frames, _frames);
    final fires = _delta(s.timerFires, _fires);
    final creates = _delta(s.timerCreates, _creates);
    final jank = _delta(s.overBudget, _budget);
    final msgs = _delta(s.messages, _msgs);
    _frames = s.frames;
    _fires = s.timerFires;
    _creates = s.timerCreates;
    _budget = s.overBudget;
    _msgs = s.messages;
    final gauges = s.gauges.entries.map((e) => '${e.key}=${e.value}').join(' ');
    final sites = s.sites.map((e) => '${e.key}x${e.value * s.sampleEvery}').join(' ');
    if (!mounted) return;
    setState(() {
      _visible = true;
      _line =
          '$frames fps  build ${_ms(s.build.avgUs)}/${_ms(s.build.p95Us)}ms  '
          'raster ${_ms(s.raster.avgUs)}/${_ms(s.raster.p95Us)}ms  '
          'span ${_ms(s.span.avgUs)}/${_ms(s.span.p95Us)}ms';
      _extra = [
        'jank $jank/s  msg $msgs/s  timers $fires/s  created $creates/s',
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
