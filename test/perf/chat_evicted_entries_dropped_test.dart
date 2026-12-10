import 'package:flutter_test/flutter_test.dart';

import 'perf_harness.dart';

void main() {
  testWidgets('evicted rows leave the tile cache', (tester) async {
    await withPerfRig(tester, (rig, recorder) async {
      rig.seed(120);
      await rig.pump(tester);

      final snapshot = Set.of(rig.cache.keys);
      expect(snapshot, isNotEmpty, reason: 'the live list must populate its tile cache before eviction');
      final snapshotLen = rig.cache.length;

      final removed = rig.messages.sublist(rig.messages.length - 60).toList();
      final removedIds = removed.map((m) => m.messageId).toSet();
      rig.messages.removeRange(rig.messages.length - 60, rig.messages.length);
      rig.messageNotifier.value++;
      await rig.pump(tester);

      for (final id in removedIds) {
        expect(
          rig.cache.containsKey(id),
          isFalse,
          reason: 'evicted tile $id must leave the cache or its widget and image state leaks',
        );
      }
      final liveIds = rig.messages.map((m) => m.messageId).toSet();
      for (final id in rig.cache.keys) {
        expect(liveIds.contains(id), isTrue, reason: 'cached tile $id is not a live message after eviction');
      }
      expect(rig.cache.length, lessThanOrEqualTo(snapshotLen), reason: 'evicting rows must only shrink the tile cache');

      rig.addNewest(10);
      await rig.pump(tester);

      for (final id in removedIds) {
        expect(
          rig.cache.containsKey(id),
          isFalse,
          reason: 'evicted tile $id must stay out of the cache when new rows arrive',
        );
      }

      // ignore: avoid_print
      print(recorder.summary('evicted entries dropped'));
    });
  });
}
