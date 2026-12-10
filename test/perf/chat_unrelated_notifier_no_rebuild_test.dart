// Scroll chrome flips must not rebuild chat rows or replace cached tiles.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'perf_harness.dart';

void main() {
  testWidgets('unrelated scroll notifier keeps cached tiles identical', (tester) async {
    await withPerfRig(tester, (rig, recorder) async {
      rig.seed(120);
      await rig.pump(tester);

      final before = Map<String?, Widget>.of(rig.cache);
      final count = rig.messages.length;

      rig.atBottom.value = false;
      await recorder.pump(tester, const Duration(milliseconds: 16));
      rig.atBottom.value = true;
      await recorder.pump(tester, const Duration(milliseconds: 16));

      await rig.drive(tester, recorder, frames: 10, perFrame: 0);

      final after = rig.cache;
      expect(after.length, before.length, reason: 'scroll chrome state must not invalidate the row cache');
      for (final key in before.keys) {
        expect(
          identical(after[key], before[key]),
          isTrue,
          reason: 'scroll chrome state must not invalidate the row cache',
        );
      }
      expect(rig.messages.length, count, reason: 'scroll chrome state must not invalidate the row cache');

      // ignore: avoid_print
      print(recorder.summary('scroll notifier no rebuild'));
    });
  });
}
