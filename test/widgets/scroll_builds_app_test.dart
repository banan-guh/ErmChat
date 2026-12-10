import 'widget_test_harness.dart';

final Map<String, int> _builds = {};

void _startCounting() {
  _builds.clear();
  debugOnRebuildDirtyWidget = (element, _) {
    final name = element.widget.runtimeType.toString();
    _builds[name] = (_builds[name] ?? 0) + 1;
  };
}

int _total() => _builds.values.fold(0, (n, e) => n + e);

String _summary([int ticks = 1]) {
  final sorted = _builds.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
  final top = sorted.take(60).map((e) => '${e.key}=${(e.value / ticks).toStringAsFixed(1)}').join(' ');
  return 'total/tick=${(_total() / ticks).toStringAsFixed(1)} $top';
}

Future<FakeIrcReadService> _pumpApp(WidgetTester tester) async {
  SharedPreferences.setMockInitialValues({});
  FlutterSecureStorage.setMockInitialValues({});
  final fakeEventSub = FakeEventSubService();
  final fakeIrc = FakeIrcService();
  final fakeIrcRead = FakeIrcReadService();
  final fakeRecent = FakeRecentMessagesService();
  await tester.pumpWidget(
    TwitchChatApp(
      key: UniqueKey(),
      eventSubService: fakeEventSub,
      ircService: fakeIrc,
      ircReadService: fakeIrcRead,
      recentMessagesService: fakeRecent,
    ),
  );
  await tester.pump();
  await tester.tap(find.byTooltip('Add channels'));
  await tester.pumpAndSettle();
  await tester.enterText(find.byType(TextField).last, 'xqc');
  await tester.tap(find.text('Add', skipOffstage: false));
  await tester.pumpAndSettle();
  for (var i = 1; i <= 120; i++) {
    fakeIrcRead.emitMessage(
      TwitchMessage(
        login: 'user$i',
        text: (i % 3 == 0)
            ? 'message number $i with a body long enough to wrap across more '
                  'than one line in a narrow phone viewport so heights vary'
            : 'message number $i',
        channel: 'xqc',
        messageId: 'm$i',
      ),
    );
  }
  await tester.pump();
  await tester.pumpAndSettle();
  return fakeIrcRead;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    HomeScreen.disableJoinSpinner = true;
  });

  testWidgets('app vertical chat scroll builds per tick', (tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    await _pumpApp(tester);

    final list = find.byType(CustomScrollView).first;
    final center = tester.getCenter(list);
    final gesture = await tester.startGesture(center);
    await gesture.moveBy(const Offset(0, 4));
    await tester.pump();
    _startCounting();
    for (var tick = 0; tick < 30; tick++) {
      await gesture.moveBy(const Offset(0, 14));
      await tester.pump();
    }
    // ignore: avoid_print
    print('V30 ${_summary(30)}');
    final total = _total();
    await gesture.up();
    await tester.pumpAndSettle();
    debugOnRebuildDirtyWidget = null;
    expect(find.byType(TabbedLayout), findsOneWidget);
    expect(total / 30, lessThan(15), reason: 'chat scroll must not rebuild a large subtree per tick');
  });

  testWidgets('app pager swipe builds per tick', (tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    await _pumpApp(tester);
    // A second channel makes the pager swipeable.
    await tester.tap(find.byTooltip('Add channels'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'shroud');
    await tester.tap(find.text('Add', skipOffstage: false));
    await tester.pumpAndSettle();
    await tester.tap(find.text('xqc').first);
    await tester.pumpAndSettle();

    final pager = find.byType(PageView).first;
    final center = tester.getCenter(pager);
    final width = tester.getSize(pager).width;
    final gesture = await tester.startGesture(center);
    await gesture.moveBy(const Offset(1, 0));
    await tester.pump();
    _startCounting();
    for (var tick = 0; tick < 20; tick++) {
      await gesture.moveBy(Offset(-width * 0.05, 0));
      await tester.pump();
    }
    // ignore: avoid_print
    print('H20 ${_summary(20)}');
    final total = _total();
    final card = _builds['AnimatedSize'] ?? 0;
    await gesture.up();
    await tester.pumpAndSettle();
    debugOnRebuildDirtyWidget = null;
    expect(find.byType(TabbedLayout), findsOneWidget);
    expect(total / 20, lessThan(60), reason: 'pager swipe must not rebuild the whole page chrome per tick');
    expect(card, lessThan(5), reason: 'broadcast cards ride a transform, not a rebuild');
  });
}
