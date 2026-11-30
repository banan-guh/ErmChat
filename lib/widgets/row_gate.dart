import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:flutter/widgets.dart';

/// How far outside the viewport a row keeps its image embeds, so a short
/// scroll back shows the same picture instead of fetching it again.
const kRowRetainMargin = 1600.0;

/// Chat row that pauses its emotes while it sits outside the viewport.
/// Starts enabled so a row built offscreen still decodes its first frame.
class RowGate extends StatefulWidget {
  const RowGate({super.key, required this.gates, required this.child});

  final Set<RowGateState> gates;
  final Widget child;

  @override
  State<RowGate> createState() => RowGateState();
}

class RowGateState extends State<RowGate> {
  /// Whether the row intersects the viewport. Drives emote playback.
  final ValueNotifier<bool> visible = ValueNotifier(true);

  /// Whether the row sits within [kRowRetainMargin] of the viewport. Past it,
  /// the row drops state it can rebuild, such as image embeds.
  final ValueNotifier<bool> retained = ValueNotifier(true);

  @override
  void initState() {
    super.initState();
    widget.gates.add(this);
  }

  @override
  void didUpdateWidget(RowGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.gates, widget.gates)) {
      oldWidget.gates.remove(this);
      widget.gates.add(this);
    }
  }

  @override
  void dispose() {
    widget.gates.remove(this);
    visible.dispose();
    retained.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RowVisibility(
    visible: visible,
    retained: retained,
    child: ValueListenableBuilder<bool>(
      valueListenable: visible,
      builder: (_, on, child) => TickerMode(enabled: on, child: child!),
      child: widget.child,
    ),
  );
}

/// The signals of the [RowGate] above a row, for a row part that follows its
/// visibility. Changes do not rebuild the row: a listener reads the notifier.
class RowVisibility extends InheritedWidget {
  const RowVisibility({
    super.key,
    required this.visible,
    required this.retained,
    required super.child,
  });

  /// Whether the row intersects the viewport.
  final ValueListenable<bool> visible;

  /// Whether the row is still within [kRowRetainMargin] of the viewport.
  final ValueListenable<bool> retained;

  static RowVisibility? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<RowVisibility>();

  @override
  bool updateShouldNotify(RowVisibility oldWidget) =>
      !identical(oldWidget.visible, visible) ||
      !identical(oldWidget.retained, retained);
}

/// Updates each row's gate from [pos]: rows outside the viewport freeze their
/// emotes, and rows past [kRowRetainMargin] can drop what they rebuild.
void syncRowGates(Set<RowGateState> gates, ScrollPosition pos) {
  final viewport = pos.context.notificationContext?.findRenderObject();
  if (viewport is! RenderBox || !viewport.hasSize) return;
  final extent = viewport.size.height;
  for (final gate in gates) {
    final box = gate.context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) continue;
    final top = box.localToGlobal(Offset.zero, ancestor: viewport).dy;
    final bottom = top + box.size.height;
    gate.visible.value = top < extent && bottom > 0;
    gate.retained.value =
        top < extent + kRowRetainMargin && bottom > -kRowRetainMargin;
  }
}
