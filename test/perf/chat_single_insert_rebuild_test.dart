// Guards the live-list fast path: one new message must reuse the cached
// tiles instead of rebuilding the whole list.
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'perf_harness.dart';

void main() {
  testWidgets('single insert reuses cached tiles', (tester) async {
    await withPerfRig(tester, (rig, recorder) async {
      rig.seed(200);
      await rig.pump(tester);
      expect(rig.cache, isNotEmpty, reason: 'the tile cache must hold the seeded rows before the insert');

      final Map<String?, Widget> before = {for (final e in rig.cache.entries) e.key: e.value};
      final added = rig.addNewest(1);
      await recorder.pump(tester);

      expect(
        rig.cache.length,
        greaterThanOrEqualTo(before.length),
        reason: 'one live message must not clear the tile cache',
      );
      final newKeys = rig.cache.keys.where((k) => !before.containsKey(k)).toList();
      expect(newKeys, hasLength(1), reason: 'one live message must add exactly one cached tile');
      expect(
        newKeys.single,
        added.single.messageId,
        reason: 'the only new cached tile must be the arriving message, not a rebuilt row',
      );
      for (final key in before.keys) {
        expect(
          rig.cache.containsKey(key),
          isTrue,
          reason: 'one live message must not evict the still-visible cached tile $key',
        );
        expect(
          identical(rig.cache[key], before[key]),
          isTrue,
          reason: 'one live message must reuse the cached tile $key instead of rebuilding it',
        );
      }
      final changed = before.keys
          .where((k) => rig.cache.containsKey(k) && !identical(rig.cache[k], before[k]))
          .toList();
      expect(
        changed.length,
        lessThanOrEqualTo(2),
        reason: 'one live message rebuilds one tile; more than 2 changed tiles means the list rebuilt: $changed',
      );

      // ignore: avoid_print
      print(recorder.summary('single insert'));
      recorder.expectGenerousBudget(reason: 'a single insert over 200 cached rows');
    });
  });
}
