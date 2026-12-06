import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ermchat/widgets/tab_drag_focus.dart';

void main() {
  group('TabDragFocus', () {
    testWidgets('drag crossing 50% reports live, settle clears', (
      tester,
    ) async {
      final tab = TabController(length: 3, vsync: const TestVSync());
      addTearDown(tab.dispose);
      final focused = <int>[];
      final drag = TabDragFocus(tab: () => tab, onFocusChanged: focused.add);
      addTearDown(drag.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: NotificationListener<ScrollNotification>(
              onNotification: drag.onNotification,
              child: TabBarView(
                controller: tab,
                children: const [Text('p0'), Text('p1'), Text('p2')],
              ),
            ),
          ),
        ),
      );
      expect(drag.effectiveIndex, 0);

      // Quarter page: no crossing yet.
      final center = tester.getCenter(find.text('p0'));
      final gesture = await tester.startGesture(center);
      await gesture.moveTo(center + const Offset(-200, 0));
      await tester.pump();
      expect(focused, isEmpty);
      expect(drag.effectiveIndex, 0);

      // Past halfway: live focus flips.
      await gesture.moveTo(center + const Offset(-450, 0));
      await tester.pump();
      expect(focused, [1]);
      expect(drag.effectiveIndex, 1);

      // Release: settles on page 1, drag focus clears. Mid-flight the
      // focus must not revert to the stale controller index, and
      // snap-phase controller ticks must not clobber it either.
      await gesture.up();
      await tester.pump();
      expect(drag.effectiveIndex, 1);
      drag.syncFromController();
      expect(focused, [1]);
      expect(drag.effectiveIndex, 1);
      await tester.pumpAndSettle();
      expect(drag.dragFocus.value, isNull);
      expect(tab.index, 1);

      // Settle sync dedupes the already-reported index.
      drag.syncFromController();
      expect(focused, [1]);

      // Programmatic jump never flyover-commits.
      tab.animateTo(2);
      await tester.pumpAndSettle();
      expect(focused, [1]);
      drag.syncFromController();
      expect(focused, [1, 2]);
    });

    testWidgets('exact-rest lift and mid-drag reset do not strand', (
      tester,
    ) async {
      await tester.pumpWidget(const SizedBox());
      final context = tester.element(find.byType(SizedBox));
      PageMetrics metrics(double page) => PageMetrics(
        minScrollExtent: 0,
        maxScrollExtent: 1600,
        pixels: page * 800,
        viewportDimension: 800,
        axisDirection: AxisDirection.right,
        viewportFraction: 1,
        devicePixelRatio: 1,
      );
      ScrollNotification dragStart() => ScrollStartNotification(
        metrics: metrics(0),
        context: context,
        dragDetails: DragStartDetails(),
      );
      ScrollNotification dragUpdate(double page) => ScrollUpdateNotification(
        metrics: metrics(page),
        context: context,
        dragDetails: DragUpdateDetails(globalPosition: Offset.zero),
      );
      ScrollNotification dragEnd(double page) => ScrollEndNotification(
        metrics: metrics(page),
        context: context,
        dragDetails: DragEndDetails(),
      );

      // Exact-rest lift: out past 50%, back to pixel-exact rest, lift with
      // no velocity. No ballistic follows, so settle syncs must survive.
      {
        final tab = TabController(length: 3, vsync: const TestVSync());
        addTearDown(tab.dispose);
        final focused = <int>[];
        final drag = TabDragFocus(tab: () => tab, onFocusChanged: focused.add);
        addTearDown(drag.dispose);
        expect(drag.onNotification(dragStart()), isFalse);
        expect(drag.onNotification(dragUpdate(1)), isFalse);
        expect(drag.onNotification(dragUpdate(0)), isFalse);
        expect(focused, [1, 0]);
        expect(drag.onNotification(dragEnd(0)), isFalse);
        expect(drag.effectiveIndex, 0);
        tab.index = 2;
        drag.syncFromController();
        expect(focused, [1, 0, 2]);
      }

      // Mid-drag reset keeps the live seed: the snap-back still reports.
      {
        final tab = TabController(length: 3, vsync: const TestVSync());
        addTearDown(tab.dispose);
        final focused = <int>[];
        final drag = TabDragFocus(tab: () => tab, onFocusChanged: focused.add);
        addTearDown(drag.dispose);
        expect(drag.onNotification(dragStart()), isFalse);
        expect(drag.onNotification(dragUpdate(1)), isFalse);
        expect(focused, [1]);
        drag.reset();
        expect(drag.onNotification(dragUpdate(0)), isFalse);
        expect(focused, [1, 0]);
        expect(drag.onNotification(dragEnd(0)), isFalse);
        expect(drag.effectiveIndex, 0);
      }
    });
  });
}
