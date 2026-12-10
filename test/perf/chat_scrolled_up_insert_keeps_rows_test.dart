// Incoming messages while scrolled up must not rebuild visible rows or move
// the reader. Structural identity and offset carry the assertion.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'perf_harness.dart';

void main() {
  testWidgets('new rows keep their neighbours and offset while scrolled up', (tester) async {
    await withPerfRig(tester, (rig, recorder) async {
      rig.seed(300);
      await rig.pump(tester);

      expect(rig.controller.hasClients, isTrue, reason: 'pump attaches the scroll controller');
      // A real drag clears the list's follow flag; a programmatic jump does not.
      await tester.drag(find.byType(Scrollable).first, const Offset(0, 400));
      await recorder.pump(tester, const Duration(milliseconds: 16));
      await recorder.pump(tester, const Duration(milliseconds: 16));
      expect(rig.controller.offset, greaterThan(0), reason: 'the drag must scroll away from the newest row');
      rig.atBottom.value = false;

      final offsetBefore = rig.controller.offset;
      final cacheBefore = Map<String?, Widget>.of(rig.cache);

      rig.addNewest(3);
      for (var i = 0; i < 3; i++) {
        await recorder.pump(tester, const Duration(milliseconds: 16));
      }

      expect(
        (rig.controller.offset - offsetBefore).abs(),
        lessThanOrEqualTo(300),
        reason: 'only the height of the three new rows may move the offset while the anchor is held',
      );

      var changed = 0;
      for (final entry in cacheBefore.entries) {
        final after = rig.cache[entry.key];
        if (after == null) {
          changed++;
          continue;
        }
        if (!identical(after, entry.value)) changed++;
        expect(
          after,
          same(entry.value),
          reason: 'cached row ${entry.key} must keep its widget while the reader is scrolled up',
        );
      }
      expect(changed, lessThanOrEqualTo(3), reason: 'only the three new rows may disturb the cached set');

      expect(rig.atBottom.value, isFalse, reason: 'new rows must not snap the reader back to the bottom');

      // ignore: avoid_print
      print(recorder.summary('scrolled-up insert of 3 rows'));
    });
  });
}
