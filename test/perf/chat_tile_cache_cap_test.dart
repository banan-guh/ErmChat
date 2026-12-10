// Tile cache stays bounded under a long insert churn and keeps the newest row.
import 'package:flutter_test/flutter_test.dart';

import 'perf_harness.dart';

void main() {
  testWidgets('chat tile cache stays capped and keeps the newest row', (tester) async {
    await withPerfRig(tester, (rig, recorder) async {
      rig.seed(40);
      await rig.pump(tester);

      for (var i = 0; i < 340; i++) {
        rig.addNewest(1);
        await recorder.pump(tester, const Duration(milliseconds: 16));
        expect(rig.messages.length, 41 + i, reason: 'each frame adds exactly one message');
      }

      final newestId = rig.messages.first.messageId;
      expect(newestId, 'perf-379', reason: 'the last added message is the newest row');
      expect(
        rig.cache.length,
        lessThanOrEqualTo(300),
        reason: 'the per-channel tile cache must stay within the ChatView bound',
      );
      expect(
        rig.cache.containsKey(newestId),
        isTrue,
        reason: 'the newest visible row must not be evicted from the cache',
      );

      final newestTile = rig.cache[newestId];
      rig.messageNotifier.value++;
      await recorder.pump(tester, const Duration(milliseconds: 16));
      expect(
        identical(rig.cache[newestId], newestTile),
        isTrue,
        reason: 'a notifier bump must not replace the newest cached tile',
      );

      for (final dropped in const ['perf-39', 'perf-40']) {
        expect(rig.cache.containsKey(dropped), isFalse, reason: 'older churned rows must leave the capped cache');
      }

      // ignore: avoid_print
      print(recorder.summary('chat tile cache cap under churn'));
    });
  });
}
