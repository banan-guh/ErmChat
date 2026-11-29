import 'package:ermchat/widgets/dialogs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('closing a text dialog does not use a disposed controller', (
    tester,
  ) async {
    String? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await showTextDialog(
                  context,
                  title: 'Add host',
                  confirmLabel: 'Add',
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'kappa.lol');
    await tester.tap(find.text('Add'));
    // The route pops first and animates out afterwards.
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpAndSettle();

    expect(result, 'kappa.lol');
    expect(tester.takeException(), isNull);
  });

  testWidgets('closing a number dialog does not use a disposed controller', (
    tester,
  ) async {
    int? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await showNumberDialog(
                  context,
                  title: 'Timeout',
                  label: 'Seconds',
                  min: 1,
                  max: 600,
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '30');
    await tester.tap(find.text('Use value'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpAndSettle();

    expect(result, 30);
    expect(tester.takeException(), isNull);
  });
}
