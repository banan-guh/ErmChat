import 'package:ermchat/widgets/emote_frame_rate.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('idle paint freeze flips on the idle edge and resumes on touch', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Listener(child: SizedBox.expand())));
    final freezes = <bool>[];
    final policy = EmoteFrameRatePolicy(
      idleAfter: const Duration(seconds: 1),
      readSaver: () async => false,
      apply: (_) {},
      freezePaints: freezes.add,
    );
    policy.freezePaintsWhileIdle = true;
    policy.start();
    addTearDown(policy.dispose);

    await tester.pump(const Duration(seconds: 2));
    expect(policy.paintsFrozen, isTrue, reason: 'a still screen must stop repainting painted emotes');
    expect(freezes.last, isTrue, reason: 'the idle edge must report frozen paints once');

    await tester.tapAt(const Offset(10, 10));
    await tester.pump();
    expect(policy.paintsFrozen, isFalse, reason: 'the first pointer down must resume paints');
    expect(freezes.sublist(freezes.length - 2), [true, false], reason: 'resume must follow the freeze edge');

    await tester.pump(const Duration(seconds: 2));
    expect(policy.paintsFrozen, isTrue, reason: 'stillness must freeze paints again');
    expect(freezes.length, lessThanOrEqualTo(3), reason: 'idle edges must not churn per frame');
  });
}
