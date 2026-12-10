// Device-free perf harness: frame timing capture, fixed-rate chat driving,
// and the tiny stats the perf tests share.
//
// Engine frame timings only arrive on a real or profile run. Widget tests get
// no `FrameTiming`s from the binding, so the recorder also keeps the wall time
// of each `tester.pump`; tests assert counts first and print timings for
// humans. Budgets are deliberately generous: a CI box under load must not
// trip them, only a real regression should.

import 'dart:math' as math;

import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/services/third_party_badge_service.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/widgets/chat_view.dart';
import 'package:ermchat/widgets/message_builder.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Frame budget used by the harness: 60 Hz plus headroom for CI jitter.
const int kGenerousFrameUs = 250000;

class UsStats {
  const UsStats({
    required this.count,
    required this.meanUs,
    required this.p50Us,
    required this.p95Us,
    required this.maxUs,
  });

  factory UsStats.of(Iterable<int> values) {
    final sorted = values.toList()..sort();
    if (sorted.isEmpty) return const UsStats(count: 0, meanUs: 0, p50Us: 0, p95Us: 0, maxUs: 0);
    final sum = sorted.fold<int>(0, (a, b) => a + b);
    int pick(double q) => sorted[((sorted.length - 1) * q).round()];
    return UsStats(
      count: sorted.length,
      meanUs: sum ~/ sorted.length,
      p50Us: pick(0.5),
      p95Us: pick(0.95),
      maxUs: sorted.last,
    );
  }

  final int count;
  final int meanUs;
  final int p50Us;
  final int p95Us;
  final int maxUs;

  bool get isEmpty => count == 0;

  String get ms => 'p50=${_ms(p50Us)} p95=${_ms(p95Us)} max=${_ms(maxUs)} n=$count';

  static String _ms(int us) => (us / 1000).toStringAsFixed(1);
}

/// Collects engine frame timings and per-pump wall time for one scenario.
class FrameRecorder {
  FrameRecorder();

  final List<int> buildUs = [];
  final List<int> rasterUs = [];
  final List<int> spanUs = [];
  final List<int> pumpUs = [];
  bool _installed = false;

  /// Whether real engine timings arrived. False in plain widget tests.
  bool get hasEngineTimings => buildUs.isNotEmpty;

  void install() {
    if (_installed) return;
    _installed = true;
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
  }

  void dispose() {
    if (!_installed) return;
    _installed = false;
    SchedulerBinding.instance.removeTimingsCallback(_onTimings);
  }

  void _onTimings(List<FrameTiming> timings) {
    for (final t in timings) {
      buildUs.add(t.buildDuration.inMicroseconds);
      rasterUs.add(t.rasterDuration.inMicroseconds);
      spanUs.add(t.totalSpan.inMicroseconds);
    }
  }

  /// One frame: wall time around [WidgetTester.pump].
  Future<void> pump(WidgetTester tester, [Duration? duration]) async {
    final watch = Stopwatch()..start();
    await tester.pump(duration);
    pumpUs.add(watch.elapsedMicroseconds);
  }

  UsStats get build => UsStats.of(buildUs);
  UsStats get raster => UsStats.of(rasterUs);
  UsStats get span => UsStats.of(spanUs);
  UsStats get pumpWall => UsStats.of(pumpUs);

  String summary(String label) =>
      '$label build[${build.ms}] raster[${raster.ms}] '
      'span[${span.ms}] pump[${pumpWall.ms}]';

  /// Fails only on a real regression. The pump budget is intentionally loose:
  /// debug builds on shared CI run far slower than profile builds, and the
  /// structural assertions in each test carry the precision.
  void expectGenerousBudget({String? reason, int pumpP95Us = 500000}) {
    if (pumpUs.isNotEmpty) {
      expect(
        pumpWall.p95Us,
        lessThanOrEqualTo(pumpP95Us),
        reason: reason ?? 'a frame should not take half a second in a widget test',
      );
    }
    if (hasEngineTimings) {
      expect(build.p95Us, lessThanOrEqualTo(kGenerousFrameUs), reason: 'build p95 over the generous budget');
      expect(raster.p95Us, lessThanOrEqualTo(kGenerousFrameUs), reason: 'raster p95 over the generous budget');
    }
  }
}

/// Deterministic live message with a stable id, timestamp and text.
TwitchMessage perfMessage(int i, {String channel = 'perf', DateTime? at}) => TwitchMessage(
  login: 'user${i % 40}',
  text: 'message $i with a handful of words to shape the row',
  channel: channel,
  messageId: 'perf-$i',
  userId: 'u${i % 40}',
  timestamp: at ?? DateTime.utc(2026, 1, 1).add(Duration(seconds: i)),
);

/// A live [ChatView] with its real tile cache, notifiers and scroll controller.
class ChatRig {
  ChatRig() : emoteManager = EmoteManager() {
    builder = MessageBuilder(
      emoteSource: emoteManager,
      badgeService: TwitchBadgeService(),
      thirdPartyBadgeService: ThirdPartyBadgeService(),
      onShowEmoteSheet: (_) {},
    );
  }

  final EmoteManager emoteManager;
  late final MessageBuilder builder;
  final List<TwitchMessage> messages = [];
  final ValueNotifier<int> messageNotifier = ValueNotifier(0);
  final ValueNotifier<bool> atBottom = ValueNotifier(true);
  final ScrollController controller = ScrollController();
  final Map<String, Map<String?, Widget>> tileCache = {};
  int _next = 0;

  static const Size surface = Size(400, 800);

  /// Seeds [count] oldest-first messages.
  void seed(int count) {
    for (var i = 0; i < count; i++) {
      messages.add(perfMessage(_next++));
    }
    messageNotifier.value++;
  }

  /// Adds [count] newest messages, exactly as the live pipeline does.
  List<TwitchMessage> addNewest(int count) {
    final added = <TwitchMessage>[];
    for (var i = 0; i < count; i++) {
      final msg = perfMessage(_next++);
      messages.insert(0, msg);
      added.add(msg);
    }
    messageNotifier.value++;
    return added;
  }

  Widget app({String channel = 'perf'}) => MaterialApp(
    home: Scaffold(
      body: ChatView(
        channel: channel,
        messages: messages,
        tileCache: tileCache,
        atBottomNotifier: atBottom,
        messageNotifier: messageNotifier,
        scrollController: controller,
        messageBuilder: builder,
        onShowUserProfile: (_, _, _, {displayName}) {},
      ),
    ),
  );

  /// Mounts or updates the rig. The same widget type keeps the list state.
  Future<void> pump(WidgetTester tester, {String channel = 'perf'}) async {
    await tester.pumpWidget(app(channel: channel));
    await tester.pump();
  }

  Map<String?, Widget> get cache => tileCache['perf'] ?? const {};

  /// Drives [frames] frames at a fixed fake rate, adding [perFrame] messages
  /// at the start of each frame and advancing the fake clock by [frame].
  Future<void> drive(
    WidgetTester tester,
    FrameRecorder recorder, {
    required int frames,
    int perFrame = 1,
    Duration frame = const Duration(milliseconds: 16),
  }) async {
    for (var i = 0; i < frames; i++) {
      if (perFrame > 0) addNewest(perFrame);
      await recorder.pump(tester, frame);
    }
  }

  void dispose() {
    emoteManager.dispose();
    messageNotifier.dispose();
    atBottom.dispose();
    controller.dispose();
  }
}

/// Runs [body] with a fixed surface and frame recorder, then tears both down.
Future<void> withPerfRig(WidgetTester tester, Future<void> Function(ChatRig rig, FrameRecorder recorder) body) async {
  tester.view.physicalSize = const Size(1200, 2400);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);
  final rig = ChatRig();
  final recorder = FrameRecorder()..install();
  addTearDown(() {
    recorder.dispose();
    rig.dispose();
  });
  await body(rig, recorder);
}

/// Median absolute deviation is handy when a test prints distributions.
int madUs(Iterable<int> values) {
  final sorted = values.toList()..sort();
  if (sorted.isEmpty) return 0;
  final median = sorted[(sorted.length - 1) ~/ 2];
  final dev = sorted.map((v) => (v - median).abs()).toList()..sort();
  return math.max(0, dev[(dev.length - 1) ~/ 2]);
}
