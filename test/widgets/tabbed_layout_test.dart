import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ermchat/widgets/tab_drag_focus.dart';
import 'package:ermchat/widgets/tabbed_layout.dart';
import 'package:ermchat/widgets/design_tokens.dart';

// Harness that lets a test trigger a TabbedLayout rebuild via setState while
// keeping the same selection (an "unrelated" rebuild, e.g. a message send), or
// change the selection to simulate a programmatic navigation. The selection is
// held in a ValueNotifier so the widget reads the live value on every rebuild.
// Callbacks also mirror HomeScreen by keeping the notifier in sync with the
// reported index, since the real app updates _selectedChannel from both focus
// and settle callbacks.
Widget _harness(
  ValueNotifier<int> selected, {
  required void Function(StateSetter) captureSetState,
  required ValueChanged<int> onFocusChanged,
  required ValueChanged<int> onSelectedIndexChanged,
  bool focusOnHalfDrag = true,
  bool fastSnap = true,
}) {
  return MaterialApp(
    key: UniqueKey(),
    home: Scaffold(
      body: StatefulBuilder(
        builder: (context, set) {
          captureSetState(set);
          return TabbedLayout(
            key: const Key('tl'),
            tabs: const ['a', 'b', 'c'],
            selectedIndex: selected.value,
            focusOnHalfDrag: focusOnHalfDrag,
            fastSnap: fastSnap,
            onFocusChanged: onFocusChanged,
            onSelectedIndexChanged: onSelectedIndexChanged,
            pageBuilder: (_, i) => Container(
              key: Key('page-$i'),
              child: Center(child: Text(['a', 'b', 'c'][i])),
            ),
          );
        },
      ),
    ),
  );
}

double _pageDx(WidgetTester tester, int i) =>
    tester.getTopLeft(find.byKey(Key('page-$i'))).dx;

// Harness whose tab list (and thus channel count) can change across rebuilds,
// simulating HomeScreen._addChannel appending to _chatStore.channels.
Widget _addChannelHarness(
  ValueNotifier<int> selected,
  ValueNotifier<List<String>> tabs,
) {
  return MaterialApp(
    home: Scaffold(
      body: ValueListenableBuilder<List<String>>(
        valueListenable: tabs,
        builder: (_, tabList, _) => TabbedLayout(
          key: const Key('tl'),
          tabs: tabList,
          selectedIndex: selected.value,
          focusOnHalfDrag: true,
          onFocusChanged: (i) => selected.value = i,
          onSelectedIndexChanged: (i) => selected.value = i,
          pageBuilder: (_, i) => Container(
            key: Key('page-$i'),
            child: Center(child: Text(tabList[i])),
          ),
        ),
      ),
    ),
  );
}

// Harness with the trailing add tab. Channels and the add tab's presence can
// change across rebuilds, like HomeScreen joining a channel or flipping the
// layout density.
Widget _addTabHarness(
  ValueNotifier<int> selected,
  ValueNotifier<List<String>> tabs,
  ValueNotifier<bool> showAddTab, {
  required VoidCallback onAddTab,
  List<int>? reported,
}) {
  return MaterialApp(
    home: Scaffold(
      body: ListenableBuilder(
        listenable: Listenable.merge([tabs, showAddTab]),
        builder: (_, _) => TabbedLayout(
          key: const Key('tl'),
          tabs: tabs.value,
          selectedIndex: selected.value,
          focusOnHalfDrag: true,
          onFocusChanged: (i) => selected.value = i,
          onSelectedIndexChanged: (i) {
            reported?.add(i);
            selected.value = i;
          },
          addTab: showAddTab.value ? const Icon(Icons.add) : null,
          onAddTab: onAddTab,
          pageBuilder: (_, i) => Container(
            key: Key('page-$i'),
            child: Center(child: Text(tabs.value[i])),
          ),
        ),
      ),
    ),
  );
}

TabController _stripController(WidgetTester tester) =>
    tester.widget<TabBar>(find.byType(TabBar)).controller!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TabbedLayout channel switching', () {
    testWidgets('unrelated rebuilds never snap a swipe back', (tester) async {
      for (final fastSnap in [false, true]) {
        final selected = ValueNotifier<int>(0);
        late StateSetter setStateTop;

        await tester.pumpWidget(
          _harness(
            selected,
            captureSetState: (set) => setStateTop = set,
            onFocusChanged: (i) => selected.value = i,
            onSelectedIndexChanged: (i) => selected.value = i,
            fastSnap: fastSnap,
          ),
        );

        // Swipe past halfway so the page is heading to channel b.
        final size = tester.getSize(find.byType(PageView));
        final center = tester.getCenter(find.byType(PageView));
        final gesture = await tester.startGesture(center);
        await gesture.moveBy(const Offset(-1, 0));
        await tester.pump();
        await gesture.moveBy(Offset(-size.width * 0.6, 0));
        await tester.pump();

        // An unrelated rebuild lands mid-swipe (e.g. doSendMessage).
        setStateTop(() {});
        await tester.pump();

        await gesture.up();
        await tester.pumpAndSettle();

        // The page settled on b and was never yanked back to a.
        expect(selected.value, 1, reason: 'fastSnap=$fastSnap');
        expect(_pageDx(tester, 1).abs(), lessThan(2.0));
      }
    });

    testWidgets(
      'Programmatic selection moves the page and ignores unchanged rebuilds',
      (WidgetTester tester) async {
        final selected = ValueNotifier<int>(0);
        late StateSetter setStateTop;
        final selectedReports = <int>[];

        await tester.pumpWidget(
          _harness(
            selected,
            captureSetState: (set) => setStateTop = set,
            onFocusChanged: (i) => selected.value = i,
            onSelectedIndexChanged: (i) {
              selected.value = i;
              selectedReports.add(i);
            },
          ),
        );
        // External navigation to channel c (index 2). The view pager must
        // follow: the page is actually built/moved to index 2.
        setStateTop(() => selected.value = 2);
        await tester.pump();
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('page-2')), findsOneWidget);
        expect(_pageDx(tester, 2).abs(), lessThan(2.0));
        // The landing reports once and the parent's selection guard dedupes
        // it (the parent already committed index 2), so the state is
        // unchanged by the redundant report.
        expect(selectedReports, [2]);

        // Extra unrelated rebuilds must not move the page or re-fire.
        selectedReports.clear();
        setStateTop(() {});
        await tester.pump();
        await tester.pumpAndSettle();

        expect(selectedReports, isEmpty);
        expect(_pageDx(tester, 2).abs(), lessThan(2.0));

        final far = ValueNotifier<int>(0);
        addTearDown(far.dispose);
        final focused = <int>[];
        await tester.pumpWidget(
          MaterialApp(
            key: UniqueKey(),
            home: Scaffold(
              body: ListenableBuilder(
                listenable: far,
                builder: (_, _) => TabbedLayout(
                  tabs: const ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h'],
                  selectedIndex: far.value,
                  focusOnHalfDrag: true,
                  onFocusChanged: focused.add,
                  onSelectedIndexChanged: (i) => far.value = i,
                  pageBuilder: (_, i) => Center(child: Text('page$i')),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // A far jump takes the pre-jump path, which used to report the flyover
        // page as focused while the pager was updating.
        far.value = 6;
        await tester.pumpAndSettle();

        expect(
          focused,
          isEmpty,
          reason: 'programmatic jumps commit on landing, not on flyover focus',
        );
      },
    );
  });

  group('TabbedLayout edge exclusion zone', () {
    // Simulated Android Q+ gesture nav strip, one side or both.
    const edge = 24.0;

    // Pages are full-bleed tappables so a tap at the very edge would land on
    // the page's GestureDetector if (and only if) the edge overlay lets taps
    // fall through. The selection is held in a notifier so we can observe
    // whether a drag at the edge switched the channel.
    Widget edgeHarness(
      ValueNotifier<int> selected,
      ValueNotifier<int> tapCount, {
      required ValueChanged<int> onFocusChanged,
      required ValueChanged<int> onSelectedIndexChanged,
      EdgeInsets systemGestureInsets = EdgeInsets.zero,
    }) {
      return MaterialApp(
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(systemGestureInsets: systemGestureInsets),
            child: Scaffold(
              body: TabbedLayout(
                key: const Key('tl'),
                tabs: const ['a', 'b', 'c'],
                selectedIndex: selected.value,
                focusOnHalfDrag: true,
                onFocusChanged: onFocusChanged,
                onSelectedIndexChanged: onSelectedIndexChanged,
                pageBuilder: (_, i) => GestureDetector(
                  key: Key('page-$i'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => tapCount.value++,
                  child: Container(
                    color: Colors.transparent,
                    child: Center(child: Text(['a', 'b', 'c'][i])),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    testWidgets('Edge zone lets taps through but blocks channel drags', (
      WidgetTester tester,
    ) async {
      final selected = ValueNotifier<int>(0);
      final tapCount = ValueNotifier<int>(0);

      await tester.pumpWidget(
        edgeHarness(
          selected,
          tapCount,
          systemGestureInsets: const EdgeInsets.symmetric(horizontal: edge),
          onFocusChanged: (i) => selected.value = i,
          onSelectedIndexChanged: (i) => selected.value = i,
        ),
      );

      final centerY = tester.getCenter(find.byType(PageView)).dy;
      final edgeX = edge / 2;
      await tester.tapAt(Offset(edgeX, centerY));
      await tester.pump();

      // The edge overlay must not swallow the tap.
      expect(tapCount.value, 1);
      expect(selected.value, 0);

      final size = tester.getSize(find.byType(PageView));
      // Drag leftwards from the right edge: unblocked, this would switch to
      // the next channel (index 1). Blocked, the page stays put.
      final start = Offset(size.width - edgeX, centerY);
      final end = Offset(size.width - edgeX - size.width * 0.8, centerY);

      final gesture = await tester.startGesture(start);
      await gesture.moveBy(end - start);
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      // The channel did not switch; the OS back gesture keeps the edge.
      expect(selected.value, 0);
      expect(_pageDx(tester, 0).abs(), lessThan(2.0));
    });

    testWidgets('a drag from the right edge switches channels without insets', (
      WidgetTester tester,
    ) async {
      final selected = ValueNotifier<int>(0);
      final tapCount = ValueNotifier<int>(0);

      await tester.pumpWidget(
        edgeHarness(
          selected,
          tapCount,
          onFocusChanged: (i) => selected.value = i,
          onSelectedIndexChanged: (i) => selected.value = i,
        ),
      );

      final size = tester.getSize(find.byType(PageView));
      final centerY = tester.getCenter(find.byType(PageView)).dy;
      final start = Offset(size.width - 1, centerY);

      // The page's tap recognizer holds the arena at touchdown, so the pager
      // starts its drag on the first move past the touch slop and drops it.
      final gesture = await tester.startGesture(start);
      await gesture.moveBy(const Offset(-20, 0));
      await tester.pump();
      await gesture.moveBy(Offset(-size.width * 0.8, 0));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      // Nothing reserves the edge, so the page gets the swipe.
      expect(selected.value, 1);
      expect(_pageDx(tester, 1).abs(), lessThan(2.0));
    });
  });

  group('TabbedLayout add channel', () {
    // Regression: adding a channel must land on it AND scroll the tab strip to
    // reveal it, even when the pager is already parked on the target (initialPage
    // honored) so no page-scroll notification fires to drive the strip.
    testWidgets('Adding channels lands on and reveals the new tab', (
      WidgetTester tester,
    ) async {
      {
        final selected = ValueNotifier<int>(0);
        final tabs = ValueNotifier<List<String>>([
          'a',
          'b',
          'c',
          'd',
          'e',
          'f',
          'g',
        ]);
        await tester.pumpWidget(_addChannelHarness(selected, tabs));
        await tester.pumpAndSettle();

        // Add channel h far off the current viewport and select it.
        tabs.value = ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h'];
        selected.value = 7;
        await tester.pump();
        await tester.pumpAndSettle();

        // The pager actually lands on the new channel (not one short).
        expect(_pageDx(tester, 7).abs(), lessThan(2.0));
        final tabH = find.descendant(
          of: find.byType(TabBar),
          matching: find.text('h'),
        );
        expect(tabH, findsOneWidget);
        expect(tabH.hitTestable(), findsOneWidget);
      }
    });
  });

  group('TabbedLayout add tab', () {
    testWidgets('add tab taps, toggles, and joins without moving selection', (
      tester,
    ) async {
      final selected = ValueNotifier<int>(1);
      final tabs = ValueNotifier<List<String>>(['a', 'b', 'c']);
      final showAddTab = ValueNotifier<bool>(true);
      final reported = <int>[];
      var adds = 0;
      await tester.pumpWidget(
        _addTabHarness(
          selected,
          tabs,
          showAddTab,
          onAddTab: () => adds++,
          reported: reported,
        ),
      );
      await tester.pumpAndSettle();
      reported.clear();

      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();
      expect(adds, 1);
      expect(reported, isEmpty);
      expect(selected.value, 1);
      expect(_stripController(tester).index, 1);
      expect(_pageDx(tester, 1).abs(), lessThan(2.0));

      for (final on in [false, true]) {
        showAddTab.value = on;
        await tester.pump();
        await tester.pumpAndSettle();
        expect(find.byIcon(Icons.add), on ? findsOneWidget : findsNothing);
        expect(selected.value, 1);
        expect(_stripController(tester).index, 1);
        expect(_pageDx(tester, 1).abs(), lessThan(2.0));
      }

      // A joined channel lands before the add tab.
      tabs.value = ['a', 'b', 'c', 'd'];
      selected.value = 3;
      await tester.pump();
      await tester.pumpAndSettle();
      expect(_pageDx(tester, 3).abs(), lessThan(2.0));
      expect(_stripController(tester).index, 3);
      final plus = tester.getCenter(find.byIcon(Icons.add)).dx;
      final d = tester
          .getCenter(
            find.descendant(of: find.byType(TabBar), matching: find.text('d')),
          )
          .dx;
      expect(plus, greaterThan(d));

      reported.clear();
      await tester.fling(
        find.byKey(const Key('page-3')),
        const Offset(-400, 0),
        2000,
      );
      await tester.pumpAndSettle();

      expect(reported.where((i) => i > 3), isEmpty);
      expect(selected.value, 3);
      expect(_stripController(tester).index, 3);
      expect(_pageDx(tester, 3).abs(), lessThan(2.0));
    });
  });

  group('TabDragFocus half-drag', () {
    testWidgets('flights, retargets, and far jumps converge', (tester) async {
      Future<(TabController, List<int>, TabDragFocus)> pump() async {
        final tab = TabController(length: 3, vsync: const TestVSync());
        addTearDown(tab.dispose);
        final focused = <int>[];
        final drag = TabDragFocus(tab: () => tab, onFocusChanged: focused.add);
        addTearDown(drag.dispose);
        tab.addListener(() {
          if (!tab.indexIsChanging) drag.syncFromController();
        });
        await tester.pumpWidget(
          MaterialApp(
            key: UniqueKey(),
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
        return (tab, focused, drag);
      }

      for (final scenario in ['live', 'retarget', 'far']) {
        final (tab, focused, drag) = await pump();
        switch (scenario) {
          case 'live':
            // Short drag, hard fling: the drag phase never crosses 50%, so any
            // live report must come from the ballistic flight.
            await tester.fling(find.text('p0'), const Offset(-200, 0), 2500);
            var sawLive = false;
            for (var i = 0; i < 90; i++) {
              await tester.pump(const Duration(milliseconds: 16));
              if (focused.contains(1) && tab.index == 0) sawLive = true;
              if (sawLive && tab.index != 0) break;
            }
            expect(sawLive, isTrue);
            await tester.pumpAndSettle();
            expect(drag.dragFocus.value, isNull);
            expect(focused.last, tab.index);
            expect(drag.effectiveIndex, tab.index);
            expect(tab.index, greaterThan(0));
          case 'retarget':
            // Fling toward 2; once the flight moves the index, retarget to 0
            // mid-flight like a tab tap, then prove nothing stranded.
            await tester.fling(find.text('p0'), const Offset(-200, 0), 2500);
            for (var i = 0; i < 90 && tab.index != 1; i++) {
              await tester.pump(const Duration(milliseconds: 16));
            }
            expect(tab.index, 1);
            tab.animateTo(0);
            await tester.pumpAndSettle();
            expect(tab.index, 0);
            expect(drag.dragFocus.value, isNull);
            expect(focused.last, 0);
            expect(drag.effectiveIndex, 0);

            tab.animateTo(2);
            await tester.pumpAndSettle();
            expect(focused.last, 2);
          case 'far':
            // A far jump reports only its landing, never intermediates.
            tab.animateTo(2);
            await tester.pumpAndSettle();
            expect(focused, [2]);
            tab.animateTo(0);
            await tester.pumpAndSettle();
            focused.clear();

            await tester.fling(find.text('p0'), const Offset(-800, 0), 8000);
            await tester.pumpAndSettle();
            expect(tab.index, 2);
            expect(drag.dragFocus.value, isNull);
            expect(focused.last, 2);
            expect(drag.effectiveIndex, 2);

            tab.animateTo(0);
            await tester.pumpAndSettle();
            expect(focused.last, 0);
        }
      }
    });
  });

  group('TabbedLayout dynamic page window', () {
    testWidgets('a far jump never builds the pages it flies over', (
      tester,
    ) async {
      final selected = ValueNotifier<int>(0);
      final built = <int>{};
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<int>(
              valueListenable: selected,
              builder: (_, index, _) => TabbedLayout(
                key: const Key('tl'),
                tabs: List.generate(8, (i) => 'c$i'),
                selectedIndex: index,
                onSelectedIndexChanged: (i) => selected.value = i,
                pageBuilder: (_, i) {
                  built.add(i);
                  return Center(child: Text('page$i'));
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      built.clear();

      // Jump 0 -> 7. The pre-jump lands near the target, so the flight only
      // builds the pages it actually shows.
      selected.value = 7;
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pumpAndSettle();

      expect(built, contains(7));
      expect(built, isNot(contains(1)));
      expect(built, isNot(contains(2)));
    });

    testWidgets('an offscreen neighbor grows instead of mounting full height', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final selected = ValueNotifier<int>(0);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<int>(
              valueListenable: selected,
              builder: (_, index, _) => TabbedLayout(
                key: const Key('tl'),
                tabs: const ['a', 'b', 'c'],
                selectedIndex: index,
                preloadAdjacentPages: true,
                onSelectedIndexChanged: (i) => selected.value = i,
                pageBuilder: (_, i) => LayoutBuilder(
                  builder: (_, c) => SizedBox(
                    key: ValueKey('page$i'),
                    width: c.maxWidth,
                    height: c.maxHeight,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final full = tester.getSize(find.byType(PageView)).height;
      double heightOf(int i) => tester
          .renderObject<RenderBox>(
            find.byKey(ValueKey('page$i'), skipOffstage: false),
          )
          .size
          .height;
      expect(heightOf(0), moreOrLessEquals(full));
      expect(
        heightOf(1),
        lessThan(full * 0.5),
        reason: 'the neighbor starts at a small layout',
      );

      for (var i = 0; i < 8; i++) {
        await tester.pump();
      }
      expect(heightOf(1), moreOrLessEquals(full));
      expect(heightOf(0), moreOrLessEquals(full));
    });

    testWidgets('an incoming page is full height during a drag', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TabbedLayout(
              key: const Key('tl'),
              tabs: const ['a', 'b', 'c'],
              selectedIndex: 0,
              preloadAdjacentPages: true,
              onSelectedIndexChanged: (_) {},
              pageBuilder: (_, i) => LayoutBuilder(
                builder: (_, c) => SizedBox(
                  key: ValueKey('page$i'),
                  width: c.maxWidth,
                  height: c.maxHeight,
                ),
              ),
            ),
          ),
        ),
      );
      final full = tester.getSize(find.byType(PageView)).height;
      double heightOf(int i) => tester
          .renderObject<RenderBox>(
            find.byKey(ValueKey('page$i'), skipOffstage: false),
          )
          .size
          .height;
      expect(heightOf(1), lessThan(full * 0.5));

      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(PageView)),
      );
      await gesture.moveBy(const Offset(-80, 0));
      await tester.pump();
      await tester.pump();
      final position = tester
          .state<ScrollableState>(
            find.descendant(
              of: find.byType(PageView),
              matching: find.byType(Scrollable),
            ),
          )
          .position;
      expect(position.pixels, greaterThan(0), reason: 'the pager never moved');
      expect(
        heightOf(1),
        moreOrLessEquals(full),
        reason: 'the incoming page mounted at its warmup height mid-drag',
      );
      await gesture.moveBy(const Offset(-80, 0));
      await tester.pump();
      expect(heightOf(1), moreOrLessEquals(full));
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('only the focused page has tickers enabled', (tester) async {
      final selected = ValueNotifier<int>(0);
      Widget page(int i) => Builder(
        builder: (context) => Text(
          'page$i:${TickerMode.valuesOf(context).enabled ? 'on' : 'off'}',
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<int>(
              valueListenable: selected,
              builder: (_, index, _) => TabbedLayout(
                key: const Key('tl'),
                tabs: const ['a', 'b', 'c'],
                selectedIndex: index,
                preloadAdjacentPages: true,
                onSelectedIndexChanged: (i) => selected.value = i,
                pageBuilder: (_, i) => page(i),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('page0:on', skipOffstage: false), findsOneWidget);
      expect(find.text('page1:off', skipOffstage: false), findsOneWidget);

      selected.value = 1;
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.text('page1:on', skipOffstage: false), findsOneWidget);
      expect(find.text('page0:off', skipOffstage: false), findsOneWidget);
    });
  });

  group('TabbedLayout tab tap focus', () {
    testWidgets('tapping a tab commits focus before the flight lands', (
      tester,
    ) async {
      final selected = ValueNotifier<int>(0);
      final reported = <int>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<int>(
              valueListenable: selected,
              builder: (_, index, _) => TabbedLayout(
                key: const Key('tl'),
                tabs: const ['a', 'b', 'c'],
                selectedIndex: index,
                onSelectedIndexChanged: (i) {
                  selected.value = i;
                  reported.add(i);
                },
                pageBuilder: (_, i) => Center(child: Text('page$i')),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.descendant(of: find.byType(TabBar), matching: find.text('c')),
      );
      // One frame into the flight: focus already committed to c.
      await tester.pump();
      expect(reported, [2]);
      expect(selected.value, 2);

      await tester.pumpAndSettle();
      // The landing dedups against the tap commit.
      expect(reported, [2]);
    });
  });

  testWidgets('swiping the cards overlay never reads as a channel swipe', (
    tester,
  ) async {
    final pages = <double?>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NotificationListener<ScrollUpdateNotification>(
            onNotification: (n) {
              if (n.metrics is PageMetrics) {
                pages.add((n.metrics as PageMetrics).page);
              }
              return false;
            },
            child: TabbedLayout(
              tabs: const ['a', 'b'],
              selectedIndex: 0,
              onSelectedIndexChanged: (_) {},
              pageBuilder: (_, i) => const SizedBox.expand(),
              pagesOverlay: SizedBox(
                key: const Key('cards'),
                height: 100,
                child: PageView(children: const [Text('1'), Text('2')]),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.drag(find.byKey(const Key('cards')), const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(find.text('2'), findsOneWidget);
    expect(pages, isEmpty, reason: 'card pages moved the channel overlay');
  });

  // The pages sit under ChatBody's LayoutBuilder and the composer listens to
  // the pager from outside it. A selection synced while that LayoutBuilder
  // lays out warps the pager, whose notification must not write mid-build.
  testWidgets('a selection jump inside layout never marks listeners dirty', (
    tester,
  ) async {
    final tabs = [for (var i = 0; i < 8; i++) 'channel $i'];
    final page = ValueNotifier<double?>(null);
    addTearDown(page.dispose);

    Widget harness(int selectedIndex) => MaterialApp(
      home: Scaffold(
        body: LayoutBuilder(
          builder: (context, _) => Column(
            children: [
              ListenableBuilder(
                listenable: page,
                builder: (_, _) => const SizedBox.shrink(),
              ),
              Expanded(
                child: TabbedLayout(
                  tabs: tabs,
                  selectedIndex: selectedIndex,
                  pageNotifier: page,
                  onSelectedIndexChanged: (_) {},
                  pageBuilder: (_, i) => Container(
                    key: Key('page-$i'),
                    child: Center(child: Text(tabs[i])),
                  ),
                  pagesOverlay: ListenableBuilder(
                    listenable: page,
                    builder: (_, _) => LayoutBuilder(
                      builder: (_, _) => const SizedBox(height: 20),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    await tester.pumpWidget(harness(0));
    await tester.pumpAndSettle();

    // Past the jump span, so the sync warps the pager before flying.
    await tester.pumpWidget(harness(6));

    expect(
      tester.takeException(),
      isNull,
      reason: 'the pager reported its page while the frame was building',
    );
    await tester.pumpAndSettle();
    expect(page.value, 6, reason: 'the settle must publish the rested page');
    expect(
      tester.getTopLeft(find.byKey(const Key('page-6'))).dx,
      0,
      reason: 'the pager must land on the selected channel',
    );
  });

  group('TabbedLayout bubbles', () {
    Widget harness() => MaterialApp(
      home: Scaffold(
        body: TabbedLayout(
          tabs: const ['a', 'b'],
          selectedIndex: 0,
          stripBubbles: true,
          stripTrailing: const SizedBox(
            key: Key('bubble_trailing'),
            width: 40,
            height: 40,
          ),
          onSelectedIndexChanged: (_) {},
          pageBuilder: (_, i) => ListView(
            key: ValueKey('bubble_page_$i'),
            children: [
              for (var n = 0; n < 100; n++)
                SizedBox(height: 40, child: Text('$n')),
            ],
          ),
        ),
      ),
    );

    testWidgets('bubble action pill matches the channel pill height', (
      tester,
    ) async {
      await tester.pumpWidget(harness());
      expect(
        tester
            .getSize(find.byKey(const ValueKey('strip_bubble_actions')))
            .height,
        tester.getSize(find.byKey(const ValueKey('strip_bubble_tabs'))).height,
      );
    });

    testWidgets('the channel arrow fades in only when tabs overflow', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final tabs = ValueNotifier<List<String>>([
        for (var i = 0; i < 20; i++) 'channel $i with a long name',
      ]);
      addTearDown(tabs.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<List<String>>(
              valueListenable: tabs,
              builder: (_, items, _) => TabbedLayout(
                tabs: items,
                selectedIndex: 0,
                stripBubbles: true,
                onSelectedIndexChanged: (_) {},
                pageBuilder: (_, _) => const SizedBox.expand(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final fade = find.byKey(const Key('channel_arrow_fade'));
      expect(tester.widget<AnimatedOpacity>(fade).opacity, 1);
      expect(tester.getSize(find.byType(PopupMenuButton<int>)).width, 24);
      expect(
        tester
            .widget<PopupMenuButton<int>>(find.byType(PopupMenuButton<int>))
            .popUpAnimationStyle
            ?.duration,
        Motion.fast,
      );

      await tester.tap(find.byIcon(Icons.arrow_drop_down));
      await tester.pumpAndSettle();
      expect(find.byType(PopupMenuItem<int>), findsWidgets);
      await tester.tap(find.byType(PopupMenuItem<int>).first);
      await tester.pumpAndSettle();

      tabs.value = ['one'];
      await tester.pumpAndSettle();
      expect(tester.widget<AnimatedOpacity>(fade).opacity, 0);
    });

    testWidgets('the last channel scrolls clear of the arrow fade', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final tabs = ValueNotifier<List<String>>([
        for (var i = 0; i < 20; i++) 'channel $i with a long name',
      ]);
      addTearDown(tabs.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<List<String>>(
              valueListenable: tabs,
              builder: (_, items, _) => TabbedLayout(
                tabs: items,
                selectedIndex: 0,
                stripBubbles: true,
                onSelectedIndexChanged: (_) {},
                pageBuilder: (_, _) => const SizedBox.expand(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final strip = find.descendant(
        of: find.byType(TabBar),
        matching: find.byType(Scrollable),
      );
      final position = tester.state<ScrollableState>(strip).position;
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();

      expect(
        tester.getRect(find.text('channel 19 with a long name')).right,
        lessThanOrEqualTo(
          tester
                  .getRect(find.byKey(const ValueKey('strip_bubble_tabs')))
                  .right -
              26 +
              0.5,
        ),
        reason: 'the arrow must not cover the last channel at max scroll',
      );
    });

    testWidgets('an overscroll on a short page does not retract the bubbles', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TabbedLayout(
              tabs: const ['a', 'b'],
              selectedIndex: 0,
              stripBubbles: true,
              onSelectedIndexChanged: (_) {},
              pageBuilder: (_, i) => ListView(
                key: ValueKey('short_page_$i'),
                physics: const AlwaysScrollableScrollPhysics(
                  parent: BouncingScrollPhysics(),
                ),
                children: const [SizedBox(height: 40, child: Text('only'))],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final page = find.byKey(const ValueKey('short_page_0'));
      expect(find.byType(TabBar), findsOneWidget);

      await tester.drag(page, const Offset(0, -400));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byType(TabBar)).dy,
        greaterThanOrEqualTo(0),
        reason: 'an overscroll with nothing past the viewport retracted',
      );
    });

    testWidgets('bubbles retract after a long scroll up and return at rest', (
      tester,
    ) async {
      await tester.pumpWidget(harness());
      final page = find.byKey(const ValueKey('bubble_page_0'));
      expect(find.byType(TabBar), findsOneWidget);

      await tester.drag(page, const Offset(0, -40));
      await tester.pumpAndSettle();
      expect(
        find.byType(TabBar),
        findsOneWidget,
        reason: 'a short drag is not enough to retract',
      );

      await tester.drag(page, const Offset(0, -400));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byType(TabBar)).dy,
        lessThan(0),
        reason: 'the bubbles retract once the reader is far up history',
      );

      await tester.drag(page, const Offset(0, 800));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byType(TabBar)).dy,
        greaterThanOrEqualTo(0),
        reason: 'returning to the newest rows brings the bubbles back',
      );

      final controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          home: Scaffold(
            body: TabbedLayout(
              tabs: const ['a', 'b'],
              selectedIndex: 0,
              stripBubbles: true,
              onSelectedIndexChanged: (_) {},
              pageBuilder: (_, i) => ListView.builder(
                key: ValueKey('jump_page_$i'),
                controller: i == 0 ? controller : null,
                reverse: true,
                itemCount: 100,
                itemBuilder: (_, n) => SizedBox(height: 40, child: Text('$n')),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final jumpPage = find.byKey(const ValueKey('jump_page_0'));

      await tester.drag(jumpPage, const Offset(0, 400));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byType(TabBar)).dy,
        lessThan(0),
        reason: 'reading history retracts the bubbles',
      );

      // A FAB jump carries no drag details, so only the newest row can
      // bring the bubbles back.
      controller.jumpTo(0);
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byType(TabBar)).dy,
        greaterThanOrEqualTo(0),
        reason: 'a jump to the newest row left the bubbles retracted',
      );
    });

    testWidgets('a split pane at newest does not pop the bubbles', (
      tester,
    ) async {
      final growth = ValueNotifier<int>(0);
      addTearDown(growth.dispose);
      Widget pane(int index) => ValueListenableBuilder<int>(
        valueListenable: growth,
        builder: (_, extra, _) => ListView.builder(
          key: ValueKey('split_pane_$index'),
          reverse: true,
          itemCount: 100,
          itemBuilder: (_, n) => SizedBox(
            // The other pane's newest row grows with live chat.
            height: n == 0 && index == 1 ? 40 + extra * 20 : 40,
            child: Text('$n'),
          ),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TabbedLayout(
              tabs: const ['a', 'b'],
              selectedIndex: 0,
              stripBubbles: true,
              singlePage: Column(
                children: [
                  Expanded(child: pane(0)),
                  Expanded(child: pane(1)),
                ],
              ),
              onSelectedIndexChanged: (_) {},
              pageBuilder: (_, _) => const SizedBox.shrink(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.drag(
        find.byKey(const ValueKey('split_pane_0')),
        const Offset(0, 400),
      );
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byType(TabBar)).dy,
        lessThan(0),
        reason: 'reading history retracts the bubbles',
      );

      growth.value = 3;
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byType(TabBar)).dy,
        lessThan(0),
        reason: 'the other split pane at newest popped the bubbles back',
      );
    });
  });

  group('TabbedLayout single page', () {
    testWidgets('the strip selects while one fixed view stays mounted', (
      tester,
    ) async {
      final selected = ValueNotifier<int>(0);
      final reported = <int>[];
      addTearDown(selected.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: selected,
              builder: (_, _) => TabbedLayout(
                tabs: const ['a', 'b', 'c'],
                selectedIndex: selected.value,
                onSelectedIndexChanged: (i) {
                  reported.add(i);
                  selected.value = i;
                },
                pageBuilder: (_, _) => const SizedBox.shrink(),
                singlePage: const Text('split'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('split'), findsOneWidget);
      expect(find.byType(PageView), findsNothing);

      await tester.tap(find.text('b'));
      await tester.pumpAndSettle();
      expect(reported, [1]);
      expect(find.text('split'), findsOneWidget);
    });
  });

  group('TabbedLayout tab drag', () {
    Widget harness({void Function(int, int)? onReorder, bool menu = false}) =>
        MaterialApp(
          key: UniqueKey(),
          home: Scaffold(
            body: TabbedLayout(
              tabs: const ['a', 'b', 'c'],
              selectedIndex: 0,
              onSelectedIndexChanged: (_) {},
              onReorderTabs: onReorder ?? (_, _) {},
              tabMenuBuilder: menu
                  ? (context, index, close) => [
                      MenuItemButton(
                        onPressed: close,
                        child: const Text('Menu'),
                      ),
                    ]
                  : null,
              pageBuilder: (_, i) => Center(child: Text('page $i')),
            ),
          ),
        );

    Finder tab(String label) =>
        find.descendant(of: find.byType(TabBar), matching: find.text(label));

    testWidgets('holding a tab opens its menu', (tester) async {
      await tester.pumpWidget(harness(menu: true));
      await tester.pumpAndSettle();

      final gesture = await tester.startGesture(tester.getCenter(tab('b')));
      await tester.pump(const Duration(milliseconds: 700));

      expect(find.text('Menu'), findsOneWidget);
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('moving after the hold dismisses the menu', (tester) async {
      await tester.pumpWidget(harness(menu: true));
      await tester.pumpAndSettle();

      final gesture = await tester.startGesture(tester.getCenter(tab('a')));
      await tester.pump(const Duration(milliseconds: 700));
      expect(find.text('Menu'), findsOneWidget);

      await gesture.moveBy(const Offset(30, 0));
      await tester.pumpAndSettle();
      expect(find.text('Menu'), findsNothing);
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('holding and dragging a tab moves it', (tester) async {
      (int, int)? moved;
      await tester.pumpWidget(
        harness(onReorder: (from, to) => moved = (from, to)),
      );
      await tester.pumpAndSettle();

      final gesture = await tester.startGesture(tester.getCenter(tab('a')));
      await tester.pump(const Duration(milliseconds: 700));
      // Past C's midpoint, so it lands after C.
      await gesture.moveTo(tester.getCenter(tab('c')) + const Offset(24, 0));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(moved, (0, 2));
    });

    testWidgets('holding a tab at the edge keeps scrolling', (tester) async {
      tester.view.physicalSize = const Size(320, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      (int, int)? moved;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TabbedLayout(
              tabs: [
                for (var i = 0; i < 20; i++) 'channel $i with a long name',
              ],
              selectedIndex: 0,
              onSelectedIndexChanged: (_) {},
              onReorderTabs: (from, to) => moved = (from, to),
              pageBuilder: (_, _) => const SizedBox.expand(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final strip = find.descendant(
        of: find.byType(TabBar),
        matching: find.byType(Scrollable),
      );
      final position = tester.state<ScrollableState>(strip).position;
      final startPixels = position.pixels;
      final tabBar = tester.getRect(find.byType(TabBar));

      final gesture = await tester.startGesture(
        tester.getCenter(tab('channel 0 with a long name')),
      );
      await tester.pump(const Duration(milliseconds: 700));
      await gesture.moveTo(Offset(tabBar.right - 2, tabBar.center.dy));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(position.pixels, greaterThan(startPixels));

      await gesture.up();
      await tester.pumpAndSettle();
      expect(moved, isNotNull);
      expect(moved!.$1, 0);
      expect(
        moved!.$2,
        greaterThan(0),
        reason: 'the drop lands at the scrolled gap, not the picked-up spot',
      );
    });
  });
}
