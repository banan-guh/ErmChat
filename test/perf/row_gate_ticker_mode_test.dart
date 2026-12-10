import 'package:ermchat/widgets/row_gate.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('offscreen rows freeze their tickers until scrolled back', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final gates = <RowGateState>{};

    await tester.pumpWidget(
      MaterialApp(
        home: SizedBox(
          width: 400,
          height: 800,
          child: SingleChildScrollView(
            controller: controller,
            child: Column(
              children: [
                for (var i = 0; i < 40; i++)
                  SizedBox(
                    height: 100,
                    child: RowGate(
                      gates: gates,
                      child: SizedBox.expand(key: ValueKey('g$i')),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );

    final rows = find.byType(RowGate);
    final states = <RowGateState>[for (var i = 0; i < 40; i++) tester.state<RowGateState>(rows.at(i))];

    syncRowGates(gates, controller.position);
    await tester.pump();

    bool ticking(int i) => TickerMode.valuesOf(tester.element(find.byKey(ValueKey('g$i')))).enabled;

    expect(states[2].visible.value, isTrue);
    expect(ticking(2), isTrue, reason: 'a visible row keeps ticking');
    expect(states[25].visible.value, isFalse);
    expect(ticking(25), isFalse, reason: 'offscreen rows must not animate');

    controller.jumpTo(2500);
    await tester.pump();
    syncRowGates(gates, controller.position);
    await tester.pump();

    expect(states[25].visible.value, isTrue);
    expect(ticking(25), isTrue, reason: 'a row scrolled back into view resumes ticking');
    expect(states[2].visible.value, isFalse);
    expect(ticking(2), isFalse, reason: 'offscreen rows must not animate');
  });
}
