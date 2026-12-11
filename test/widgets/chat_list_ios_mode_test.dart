import 'package:ermchat/util/settings.dart';
import 'package:ermchat/widgets/chat_list.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _pumpShell(WidgetTester tester) async {
  final controller = ScrollController();
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      home: Scaffold(
        body: ChatListShell(
          controller: controller,
          onScrollNotification: (_) => false,
          resolve: (_, _) => null,
          slivers: const [SliverToBoxAdapter(child: SizedBox(height: 100))],
        ),
      ),
    ),
  );
  await tester.pump();
}

CustomScrollView _scrollView(WidgetTester tester) => tester.widget<CustomScrollView>(find.byType(CustomScrollView));

void main() {
  testWidgets('chat list follows the ios mode setting', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({});
    await Settings.bind();
    await Settings.iosMode.set(false);
    addTearDown(() => Settings.iosMode.set(false));

    await _pumpShell(tester);
    expect(_scrollView(tester).physics, isA<ClampingScrollPhysics>(), reason: 'ios mode off keeps stock clamp physics');
    expect(
      _scrollView(tester).keyboardDismissBehavior,
      ScrollViewKeyboardDismissBehavior.manual,
      reason: 'ios mode off keeps manual dismiss',
    );

    await Settings.iosMode.set(true);
    await tester.pump();
    expect(_scrollView(tester).physics, isA<BouncingScrollPhysics>(), reason: 'ios mode on bounces like iOS');
    expect(
      _scrollView(tester).keyboardDismissBehavior,
      ScrollViewKeyboardDismissBehavior.onDrag,
      reason: 'ios mode on dismisses on drag',
    );

    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('ios mode tap dismisses the keyboard but keeps the row action', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({});
    await Settings.bind();
    await Settings.iosMode.set(false);
    addTearDown(() => Settings.iosMode.set(false));

    final focus = FocusNode();
    addTearDown(focus.dispose);
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var rowTaps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              TextField(focusNode: focus),
              Expanded(
                child: ChatListShell(
                  controller: controller,
                  onScrollNotification: (_) => false,
                  resolve: (_, _) => null,
                  slivers: [
                    SliverToBoxAdapter(
                      child: GestureDetector(
                        onTap: () => rowTaps++,
                        child: const SizedBox(height: 200, child: Text('row')),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );

    focus.requestFocus();
    await tester.pump();
    expect(focus.hasFocus, isTrue, reason: 'the field starts focused');
    await tester.tap(find.text('row'));
    await tester.pump();
    expect(rowTaps, 1, reason: 'a row tap still runs its action');
    expect(focus.hasFocus, isTrue, reason: 'ios mode off keeps the keyboard');

    await Settings.iosMode.set(true);
    await tester.pump();
    focus.requestFocus();
    await tester.pump();
    await tester.tap(find.text('row'));
    await tester.pump();
    expect(rowTaps, 2, reason: 'ios mode never swallows the row tap');
    expect(focus.hasFocus, isFalse, reason: 'ios mode dismisses the keyboard on the same tap');
  });
}
