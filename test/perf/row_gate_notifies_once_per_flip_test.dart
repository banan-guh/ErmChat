import 'package:ermchat/widgets/row_gate.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('row gates notify once per visibility flip', (tester) async {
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
                    child: RowGate(key: ValueKey('g$i'), gates: gates, child: const SizedBox.expand()),
                  ),
              ],
            ),
          ),
        ),
      ),
    );

    final states = <RowGateState>[];
    final visibleCounts = List<int>.filled(40, 0);
    final retainedCounts = List<int>.filled(40, 0);
    for (var i = 0; i < 40; i++) {
      final state = tester.state<RowGateState>(find.byKey(ValueKey('g$i')));
      states.add(state);
      state.visible.addListener(() => visibleCounts[i]++);
      state.retained.addListener(() => retainedCounts[i]++);
    }

    syncRowGates(gates, controller.position);
    visibleCounts.fillRange(0, 40, 0);
    retainedCounts.fillRange(0, 40, 0);

    for (var i = 0; i < 50; i++) {
      syncRowGates(gates, controller.position);
    }
    expect(
      visibleCounts.fold<int>(0, (a, b) => a + b) + retainedCounts.fold<int>(0, (a, b) => a + b),
      0,
      reason: 'unchanged gates must not notify listeners every frame and churn the tree',
    );

    final far = states[5];
    expect(far.visible.value, isTrue, reason: 'row 5 starts on screen');

    controller.jumpTo(1000);
    await tester.pump();
    syncRowGates(gates, controller.position);

    expect(far.visible.value, isFalse, reason: 'row 5 leaves the viewport after the jump');
    expect(visibleCounts[5], 1, reason: 'a row leaving view flips visible exactly once');
    final totalVisible = visibleCounts.fold<int>(0, (a, b) => a + b);
    expect(totalVisible, greaterThan(0));
    expect(totalVisible, lessThanOrEqualTo(states.length));
  });
}
