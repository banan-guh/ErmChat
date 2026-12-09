import 'package:ermchat/screens/settings/settings_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('a keyboard closing into settings does not resize the page', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(tester.view.reset);

    const bodyKey = Key('body');
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsPage(
          title: const Text('Settings'),
          body: Column(
            children: [
              const TextField(),
              Expanded(child: SizedBox.expand(key: bodyKey)),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    // The IME belongs to the page below and is closing: keep full height so
    // the settings content is already painted where the keyboard leaves.
    final full = tester.getSize(find.byKey(bodyKey)).height;
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pump();
    expect(tester.getSize(find.byKey(bodyKey)).height, full, reason: 'a departing IME squeezed the settings body');

    // Once a field on this page owns the keyboard, the body makes room for it.
    await tester.tap(find.byType(TextField));
    await tester.pump();
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pump();
    expect(tester.getSize(find.byKey(bodyKey)).height, lessThan(full));
  });
}
