import 'package:ermchat/widgets/emote_frame_rate.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('adaptive rate applies only on rate changes', (tester) async {
    final applied = <int>[];
    await tester.pumpWidget(const MaterialApp(home: Listener(child: SizedBox.expand())));
    final policy = EmoteFrameRatePolicy(
      idleAfter: const Duration(seconds: 1),
      readSaver: () async => false,
      apply: applied.add,
      freezePaints: (_) {},
    );
    policy.adaptive = true;
    policy.start();
    addTearDown(policy.dispose);
    await tester.pump();

    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(applied, contains(kActiveEmoteFps));
    expect(applied.length, lessThanOrEqualTo(2), reason: 'rate changes must be edge-triggered');

    await tester.pump(const Duration(seconds: 2));
    expect(applied.last, kIdleEmoteFps);
    expect(applied.where((fps) => fps == kIdleEmoteFps).length, 1, reason: 'idle rate applies once on entering idle');

    await tester.tapAt(const Offset(400, 400));
    await tester.pump();
    expect(applied.last, kActiveEmoteFps);
    expect(applied.length, lessThanOrEqualTo(4), reason: 'rate changes must be edge-triggered');
  });
}
