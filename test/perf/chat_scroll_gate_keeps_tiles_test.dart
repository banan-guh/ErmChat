// Scrolling re-runs row-gate visibility sync every frame. The sync must flip
// notifiers in place instead of rebuilding rows already in the tile cache.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'perf_harness.dart';

void main() {
  testWidgets('row-gate visibility sync keeps cached tiles while scrolling', (tester) async {
    await withPerfRig(tester, (rig, recorder) async {
      rig.seed(300);
      await rig.pump(tester);

      final old = Map<String?, Widget>.of(rig.cache);
      expect(old, isNotEmpty, reason: 'seeding must populate the tile cache');

      for (var i = 0; i < 30; i++) {
        if (rig.controller.hasClients) {
          rig.controller.jumpTo(rig.controller.offset + 40);
        }
        await recorder.pump(tester, const Duration(milliseconds: 16));
      }

      final current = rig.cache;
      final shared = old.keys.where(current.containsKey).toList();
      expect(shared.length, greaterThanOrEqualTo(8), reason: 'scrolling 30 frames must keep the cached rows alive');
      for (final id in shared) {
        expect(identical(old[id], current[id]), isTrue, reason: 'gate sync must flip notifiers, not rebuild rows');
      }

      // ignore: avoid_print
      print('${recorder.summary('scroll 30 frames')} shared=${shared.length}');
      recorder.expectGenerousBudget(reason: 'scrolling 30 frames over a 300 row chat');
    });
  });
}
