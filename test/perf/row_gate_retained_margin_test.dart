import 'package:ermchat/widgets/row_gate.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('row gates retain past the viewport up to the margin', (tester) async {
    final gates = <RowGateState>{};
    final controller = ScrollController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: SizedBox(
          height: 800,
          child: SingleChildScrollView(
            controller: controller,
            child: Column(
              children: List.generate(
                40,
                (i) => SizedBox(
                  height: 100,
                  child: RowGate(key: ValueKey(i), gates: gates, child: const SizedBox.expand()),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(gates.length, 40, reason: 'every built row registers its gate');
    final states = List.generate(40, (i) => tester.state<RowGateState>(find.byKey(ValueKey(i))));

    syncRowGates(gates, controller.position);

    expect(1200.0, lessThan(800.0 + kRowRetainMargin), reason: 'row 12 must sit inside the retain margin');
    expect(3500.0, greaterThan(800.0 + kRowRetainMargin), reason: 'row 35 must sit past the retain margin');

    expect(states[2].visible.value, isTrue, reason: 'row 2 at top 200 intersects the 800 viewport');
    expect(states[2].retained.value, isTrue, reason: 'a visible row is always retained');
    expect(states[12].visible.value, isFalse, reason: 'row 12 at top 1200 sits past the 800 viewport');
    expect(states[12].retained.value, isTrue, reason: 'row 12 at top 1200 stays within kRowRetainMargin');
    expect(states[35].visible.value, isFalse, reason: 'row 35 at top 3500 sits far past the viewport');
    expect(states[35].retained.value, isFalse, reason: 'row 35 at top 3500 sits past kRowRetainMargin');

    var retainedFlaps = 0;
    void onRetained() => retainedFlaps++;
    states[12].retained.addListener(onRetained);
    controller.jumpTo(500);
    await tester.pump();
    syncRowGates(gates, controller.position);
    states[12].retained.removeListener(onRetained);

    expect(states[12].retained.value, isTrue, reason: 'row 12 at top 700 stays within kRowRetainMargin');
    expect(retainedFlaps, 0, reason: 'retained must not flap while the row stays within the margin');
  });
}
