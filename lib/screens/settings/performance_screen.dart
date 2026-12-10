import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../util/device_info.dart';
import '../../util/log.dart';
import '../../util/perf_probe.dart';
import '../../util/settings.dart';
import '../../widgets/app_snack.dart';
import 'app_log_screen.dart';
import 'prefs_tiles.dart';
import 'settings_page.dart';

/// Self-serve device performance meter: device facts, a live one second
/// readout, start and stop, and a copyable summary that also lands in the
/// App log. Reached from Dev settings.
class PerformanceScreen extends StatefulWidget {
  const PerformanceScreen({super.key});

  @override
  State<PerformanceScreen> createState() => _PerformanceScreenState();
}

class _PerformanceScreenState extends State<PerformanceScreen> {
  DeviceInfo? _device;
  Timer? _ticker;
  PerfSnapshot? _last;
  DateTime _prevAt = DateTime.now();
  int _prevFrames = 0;
  double _fps = 0;

  @override
  void initState() {
    super.initState();
    PerfProbe.enabledState.addListener(_onRunningChanged);
    _last = PerfProbe.snapshot();
    _prevFrames = _last!.frames;
    _loadDevice();
    if (PerfProbe.enabled) _startTicker();
  }

  @override
  void dispose() {
    PerfProbe.enabledState.removeListener(_onRunningChanged);
    _ticker?.cancel();
    super.dispose();
  }

  Future<void> _loadDevice() async {
    final views = WidgetsBinding.instance.platformDispatcher.views;
    final hz = views.isEmpty ? 60.0 : views.first.display.refreshRate;
    final info = await DeviceInfo.load(refreshRate: hz > 1 ? hz : 60);
    if (mounted) setState(() => _device = info);
  }

  void _onRunningChanged() {
    if (!mounted) return;
    if (PerfProbe.enabled) {
      _prevAt = DateTime.now();
      _prevFrames = 0;
      _startTicker();
    } else {
      _stopTicker();
    }
    setState(() {});
  }

  void _startTicker() {
    if (_ticker != null) return;
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && PerfProbe.enabled) _tick();
    });
  }

  void _stopTicker() {
    _ticker?.cancel();
    _ticker = null;
    _last = PerfProbe.snapshot();
    _prevFrames = _last!.frames;
  }

  void _tick() {
    if (!mounted) return;
    if (!PerfProbe.enabled) {
      _stopTicker();
      setState(() {});
      return;
    }
    final s = PerfProbe.snapshot();
    final now = DateTime.now();
    final dtUs = now.difference(_prevAt).inMicroseconds;
    // The probe clears its window every 10 seconds; a smaller count is a
    // fresh window, not a negative delta.
    final frames = s.frames >= _prevFrames ? s.frames - _prevFrames : s.frames;
    _fps = dtUs > 0 ? frames * 1000000 / dtUs : 0;
    _prevAt = now;
    _prevFrames = s.frames;
    setState(() => _last = s);
  }

  void _start() {
    final device = _device;
    if (device != null) logDebug('[perf] device ${device.summary}', persist: true);
    PerfProbe.startCapture();
    _prevAt = DateTime.now();
    _prevFrames = 0;
  }

  void _copy() {
    Clipboard.setData(ClipboardData(text: _copyText()));
    AppSnack.show(context, 'Performance summary copied');
  }

  String _copyText() {
    final s = PerfProbe.snapshot();
    final status = PerfProbe.enabled ? 'Running ${_duration(PerfProbe.captureElapsed)}' : 'Stopped';
    return 'ErmChat performance\n'
        '${_device?.summary ?? 'Device info unavailable'}\n'
        'Status: $status\n\n'
        '${_readout(s)}';
  }

  static String _ms(int us) => (us / 1000).toStringAsFixed(1);

  static String _seconds(int us) => (us / 1000000).toStringAsFixed(1);

  static String _duration(Duration d) {
    if (d.inMinutes > 0) return '${d.inMinutes}m ${d.inSeconds % 60}s';
    return '${d.inSeconds}s';
  }

  String _readout(PerfSnapshot s) {
    final hist = [
      for (var i = 0; i < s.histogram.length; i++) '${PerfProbe.histogramLabels[i]} ${s.histogram[i]}',
    ].join('   ');
    final gauges = s.gauges.entries.map((e) => '${e.key} ${e.value}').join(', ');
    final sites = s.sites.map((e) => '${e.key} x${e.value * s.sampleEvery}').join(', ');
    final boot = s.bootMarks.map((e) => '${e.key} ${e.value}ms').join(', ');
    final worst = s.worstUs == 0 ? 'none yet' : '${_ms(s.worstUs)} ms at ${_seconds(s.worstAtUs)}s';
    return [
      'FPS ${_fps.toStringAsFixed(1)} (last second)',
      'Frames ${s.frames} in ${_seconds(s.elapsedUs)}s, ${s.totalFrames} since start',
      'UI build avg ${_ms(s.build.avgUs)}, slowest 5% ${_ms(s.build.p95Us)}, worst ${_ms(s.build.maxUs)} ms',
      'GPU draw avg ${_ms(s.raster.avgUs)}, slowest 5% ${_ms(s.raster.p95Us)}, worst ${_ms(s.raster.maxUs)} ms',
      'Frame total avg ${_ms(s.span.avgUs)}, slowest 5% ${_ms(s.span.p95Us)}, worst ${_ms(s.span.maxUs)} ms',
      'Slow frames ${s.overBudget} over ${_ms(PerfProbe.budgetUs)} ms',
      'Worst frame $worst',
      'Frame times $hist ms',
      'Timers ${s.timerFires} fired, ${s.timerCreates} created; messages ${s.messages}',
      if (gauges.isNotEmpty) 'Live counts $gauges',
      if (sites.isNotEmpty) 'Timer call sites $sites',
      if (boot.isNotEmpty) 'Startup $boot',
    ].join('\n');
  }

  static const _mono = TextStyle(fontFamily: 'monospace', fontSize: 12, height: 1.45);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final s = _last ?? PerfProbe.snapshot();
    final running = PerfProbe.enabled;
    final total = s.histogram.fold<int>(0, (a, b) => a + b);
    return SettingsPage(
      title: const Text('Performance'),
      actions: [IconButton(icon: const Icon(Icons.copy), tooltip: 'Copy summary', onPressed: _copy)],
      body: ListView(
        children: [
          const SettingsPageIntro(
            'Measures this device while you use chat. Everything stays on the phone and is saved to App log.',
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: DecoratedBox(
              decoration: BoxDecoration(color: scheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(8)),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: SelectableText(_device?.summary ?? 'Reading device info...', style: theme.textTheme.bodyMedium),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: running ? PerfProbe.stopCapture : _start,
                  icon: Icon(running ? Icons.stop : Icons.play_arrow),
                  label: Text(running ? 'Stop measuring' : 'Start measuring'),
                ),
                OutlinedButton.icon(onPressed: _copy, icon: const Icon(Icons.copy), label: const Text('Copy summary')),
              ],
            ),
          ),
          const SettingsSectionHeader('Live readout'),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              running
                  ? 'Measuring for ${_duration(PerfProbe.captureElapsed)}. Updates every second.'
                  : 'Stopped. Start a new measurement any time.',
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: DecoratedBox(
              decoration: BoxDecoration(color: scheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(8)),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: SelectableText(_readout(s), style: _mono),
              ),
            ),
          ),
          const SettingsSectionHeader('Frame times, current 10 seconds'),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Column(
              children: [
                for (var i = 0; i < s.histogram.length; i++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      children: [
                        Expanded(
                          flex: 2,
                          child: Text('${PerfProbe.histogramLabels[i]} ms', overflow: TextOverflow.ellipsis),
                        ),
                        Expanded(
                          flex: 5,
                          child: LinearProgressIndicator(
                            value: total == 0 ? 0 : s.histogram[i] / total,
                            backgroundColor: scheme.surfaceContainerHighest,
                          ),
                        ),
                        SizedBox(width: 56, child: Text('${s.histogram[i]}', textAlign: TextAlign.end)),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          const Divider(),
          PrefsSwitchTile(
            secondary: const Icon(Icons.layers_outlined),
            title: 'Show on-screen overlay',
            subtitle: 'Draws the readout over chat while measuring',
            pref: Settings.devPerfOverlay,
          ),
          ListTile(
            leading: const Icon(Icons.receipt_long),
            title: const Text('App log'),
            subtitle: const Text('Saved summaries, newest first'),
            onTap: () {
              Navigator.push(context, MaterialPageRoute(builder: (_) => const AppLogScreen()));
            },
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              'Summaries are saved to App log every 10 seconds and when you stop. Nothing is written while stopped.',
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}
