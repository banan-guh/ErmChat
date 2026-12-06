import 'package:ermchat/widgets/dialogs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('closing a dialog does not use a disposed controller', (
    tester,
  ) async {
    final cases =
        <
          ({
            String title,
            Future<Object?> Function(BuildContext context) open,
            String input,
            String confirm,
            Object? expected,
          })
        >[
          (
            title: 'Add host',
            open: (context) =>
                showTextDialog(context, title: 'Add host', confirmLabel: 'Add'),
            input: 'kappa.lol',
            confirm: 'Add',
            expected: 'kappa.lol',
          ),
          (
            title: 'Timeout',
            open: (context) => showNumberDialog(
              context,
              title: 'Timeout',
              label: 'Seconds',
              min: 1,
              max: 600,
            ),
            input: '30',
            confirm: 'Use value',
            expected: 30,
          ),
        ];
    for (final c in cases) {
      Object? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  result = await c.open(context);
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), c.input);
      await tester.tap(find.text(c.confirm));
      // The route pops first and animates out afterwards.
      await tester.pump();
      expect(tester.takeException(), isNull, reason: c.title);
      await tester.pumpAndSettle();

      expect(result, c.expected, reason: c.title);
      expect(tester.takeException(), isNull, reason: c.title);
    }
  });
}
