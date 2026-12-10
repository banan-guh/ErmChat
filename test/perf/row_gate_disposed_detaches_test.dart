// Unmounted rows must leave the shared gate set and dispose their notifiers.
import 'package:ermchat/widgets/row_gate.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('disposed row gates leave the shared set', (tester) async {
    final gates = <RowGateState>{};
    final first = GlobalKey<RowGateState>();

    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            for (var i = 0; i < 5; i++)
              RowGate(key: i == 0 ? first : ValueKey<int>(i), gates: gates, child: const SizedBox()),
          ],
        ),
      ),
    );

    expect(gates.length, 5);
    final state = first.currentState!;

    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump();

    expect(
      gates.isEmpty,
      isTrue,
      reason: 'the per-frame scan grows forever if disposed rows stay in the shared gate set',
    );
    expect(() => state.visible.addListener(() {}), throwsFlutterError);
  });
}
