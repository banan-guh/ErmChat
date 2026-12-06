import 'package:ermchat/composer/composer_bar.dart';
import 'package:ermchat/util/chrome_theme.dart';
import 'package:ermchat/util/layout_density.dart';
import 'package:ermchat/util/prefs.dart';
import 'package:ermchat/util/prefs_store.dart';
import 'package:ermchat/util/settings.dart';
import 'widget_test_harness.dart';

// Compact layout end to end: the app bar folds away, the bell and menu dock
// in the composer's bottom row, the join tab stays last in the strip, and the
// welcome view keeps the app bar.
void main() {
  setUp(() {
    HomeScreen.disableJoinSpinner = true;
  });

  Future<void> pumpJoined(
    WidgetTester tester, {
    required LayoutDensity density,
    String? chromeTheme,
  }) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3.0;
    tester.view.viewInsets = FakeViewPadding.zero;
    tester.view.viewPadding = const FakeViewPadding(top: 72, bottom: 45);
    addTearDown(tester.view.reset);

    final values = <String, Object>{
      'access_token': 'test_token',
      'layout_density': density.name,
    };
    if (chromeTheme != null) values['chrome_theme'] = chromeTheme;
    SharedPreferences.setMockInitialValues(values);
    FlutterSecureStorage.setMockInitialValues({
      'accounts': '[{"login":"me","user_id":"42","access_token":"test_token"}]',
      'active_login': 'me',
    });

    final fakeIrc = FakeIrcService();
    final fakeIrcRead = FakeIrcReadService();
    await tester.pumpWidget(
      TwitchChatApp(
        key: UniqueKey(),
        eventSubService: FakeEventSubService(),
        recentMessagesService: FakeRecentMessagesService(),
        ircService: fakeIrc,
        ircReadService: fakeIrcRead,
      ),
    );
    await tester.pump();

    await tester.tap(find.byTooltip('Add channels'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'testchannel');
    await tester.tap(find.text('Add', skipOffstage: false));
    await tester.pumpAndSettle();

    fakeIrc.triggerConnect();
    fakeIrcRead.triggerConnect();
    fakeIrc.triggerJoin('testchannel');
    fakeIrcRead.triggerJoin('testchannel');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
  }

  Future<void> settlePrefs(WidgetTester tester) async {
    PrefsStore.instance.notifyChanged();
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();
  }

  testWidgets('compact splash hides while the keyboard is up', (tester) async {
    await pumpJoined(tester, density: LayoutDensity.compact);
    final prefs = await Prefs.load();
    final spec = ChromeTheme.ermchat.spec.copyWith(compact: true);
    await prefs.setCustomChromeThemes([spec]);
    await prefs.setChromeThemeKey('${Prefs.customChromeThemePrefix}0');
    await settlePrefs(tester);

    final home = tester.element(find.byType(HomeScreen));
    final chat = ProviderScope.containerOf(home).read(chatProvider);
    final info = chat.channelFor('testchannel')!.info;
    final input = find.byKey(inputBarKey);
    final field = find.byKey(const Key('message_input'));
    double clearance() => IslandScope.maybeOf(
      tester.element(find.byType(CustomScrollView).first),
    )!.metrics.clearance(page: 'testchannel');

    final inputH = tester.getSize(input).height;

    // Once the splash is up, its ticks must not move the chat.
    const long =
        'Live with 123456 viewers for 123h 59m · Slow (30s) · Followers only';
    info.setStatus(long, live: true);
    await tester.pumpAndSettle();
    expect(find.text(long), findsOneWidget);
    final live = clearance();
    info.setStatus('Live with 7 viewers', live: true);
    expect(
      clearance(),
      closeTo(live, 0.5),
      reason: 'the chat does not drift when the splash text changes',
    );
    info.setStatus('Live with 7 viewers', live: true);
    await tester.pumpAndSettle();
    expect(
      clearance(),
      closeTo(live, 0.5),
      reason: 'the chat does not drift when the splash text changes',
    );

    // Typing keeps the splash visible and the chat still.
    await tester.tap(field);
    await tester.enterText(field, 'hello');
    await tester.pumpAndSettle();
    expect(find.text('Live with 7 viewers'), findsOneWidget);
    expect(clearance(), closeTo(live, 0.5));

    // With the keyboard up the footer is clipped away with the row, so its
    // splash no longer adds an offset to any page.
    await tester.pump();
    for (final kb in <double>[100, 200, 300]) {
      tester.view.viewInsets = FakeViewPadding(bottom: kb);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pump(const Duration(milliseconds: 400));
    final open = clearance();
    info.setStatus('Live with 7 viewers for 2h 3m', live: true);
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.getSize(input).height, inputH);
    expect(
      clearance(),
      closeTo(open, 0.5),
      reason:
          'a clipped splash adds no channel offset while the keyboard is up',
    );

    // Closing the keyboard brings the splash and its ease back.
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Live with 7 viewers for 2h 3m'), findsOneWidget);
    expect(
      find.ancestor(
        of: find.text('Live with 7 viewers for 2h 3m'),
        matching: find.byType(AnimatedSize),
      ),
      findsOneWidget,
    );
  });

  // A softlock: with the view menu in the row or the field, hiding the input
  // took the menu with it, and the menu is the only way back.
  testWidgets('hiding the input never hides the view menu', (tester) async {
    await pumpJoined(tester, density: LayoutDensity.compact);
    final prefs = await Prefs.load();
    final dankchat4 = ChromeTheme.dankchat4.spec;
    final placements = {
      'row': dankchat4,
      'field': dankchat4.copyWith(
        rowEnd: [ChromeAction.threads],
        fieldEnd: [FieldItem.action(ChromeAction.viewMenu)],
      ),
    };
    for (final MapEntry(key: place, value: spec) in placements.entries) {
      await Settings.showInput.set(true);
      await prefs.setCustomChromeThemes([spec]);
      await prefs.setChromeThemeKey('${Prefs.customChromeThemePrefix}0');
      await settlePrefs(tester);
      await Settings.showInput.set(false);
      await settlePrefs(tester);
      expect(
        find.byIcon(Icons.expand_more),
        findsOneWidget,
        reason: 'menu in the $place',
      );
      expect(
        find.byKey(const Key('bottom_chrome_bar')),
        findsNothing,
        reason: 'only the menu stays, menu in the $place',
      );
    }
  });
}
