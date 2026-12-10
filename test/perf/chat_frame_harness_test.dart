// Smoke test for the perf harness itself: drives the live chat list at a
// fixed fake 60 msg/s and prints the frame distributions CI will record.
import 'package:flutter_test/flutter_test.dart';

import 'perf_harness.dart';

void main() {
  testWidgets('chat list drives at a fixed fake rate within a generous budget', (tester) async {
    await withPerfRig(tester, (rig, recorder) async {
      rig.seed(120);
      await rig.pump(tester);

      await rig.drive(tester, recorder, frames: 60, perFrame: 1);

      // ignore: avoid_print
      print(recorder.summary('chat 60fps + 1 msg/frame'));
      expect(rig.messages.length, 180, reason: 'the fixed feed must add exactly one message per frame');
      expect(rig.tileCache['perf'], isNotEmpty, reason: 'the live list must populate its tile cache');
      recorder.expectGenerousBudget(reason: 'driving 60 frames over a 120 row chat');
    });
  });
}
