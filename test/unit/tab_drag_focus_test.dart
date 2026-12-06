import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ermchat/widgets/tab_drag_focus.dart';

void main() {
  group('TabDragFocus', () {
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
