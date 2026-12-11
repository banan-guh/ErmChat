import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform, ValueListenable;
import 'package:flutter/gestures.dart' show PointerSignalEvent;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';

import 'chat_rows.dart';
import 'island_metrics.dart';
import '../util/settings.dart';

/// Rows a re-anchor shifted within one sliver: new index by key, and layout offset per
/// index. Live for the one rebuild and layout applying it.
class ChatMoves {
  final Map<String, int> indexOf = {};
  final Map<int, double> offsets = {};

  int? find(Key key) => key is ValueKey<String> ? indexOf[key.value] : null;

  void clear() {
    indexOf.clear();
    offsets.clear();
  }
}

/// A [SliverList] restoring the offsets of moved rows; a moved child keeps no offset
/// unless its new slot held a child last layout (flutter#153922).
class MovingChatSliverList extends SliverList {
  const MovingChatSliverList({super.key, required super.delegate, required this.moves});

  final ChatMoves moves;

  @override
  RenderSliverList createRenderObject(BuildContext context) =>
      _RenderMovingChatSliverList(childManager: context as SliverMultiBoxAdaptorElement, moves: moves);
}

class _RenderMovingChatSliverList extends RenderSliverList {
  _RenderMovingChatSliverList({required super.childManager, required this.moves});

  final ChatMoves moves;

  @override
  void performLayout() {
    final offsets = moves.offsets;
    if (offsets.isNotEmpty) {
      for (RenderBox? c = firstChild; c != null; c = childAfter(c)) {
        final d = c.parentData! as SliverMultiBoxAdaptorParentData;
        final o = offsets[d.index];
        if (o != null) d.layoutOffset = o;
      }
      offsets.clear();
    }
    super.performLayout();
  }
}

/// Applies a resolver on top of the platform physics; everything else delegates
/// to the parent, so fling, overscroll and gesture routing are stock.
mixin _HoldPhysicsMixin on ScrollPhysics {
  double? Function(ScrollMetrics, bool bouncing) get resolve;

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) =>
      resolve(newPosition, isScrolling && this is BouncingScrollPhysics) ??
      super.adjustPositionForNewDimensions(
        oldPosition: oldPosition,
        newPosition: newPosition,
        isScrolling: isScrolling,
        velocity: velocity,
      );
}

class _HoldClampingPhysics extends ClampingScrollPhysics with _HoldPhysicsMixin {
  const _HoldClampingPhysics({super.parent, required this.resolve});

  @override
  final double? Function(ScrollMetrics, bool bouncing) resolve;

  @override
  _HoldClampingPhysics applyTo(ScrollPhysics? ancestor) =>
      _HoldClampingPhysics(parent: buildParent(ancestor), resolve: resolve);
}

class _HoldBouncingPhysics extends BouncingScrollPhysics with _HoldPhysicsMixin {
  const _HoldBouncingPhysics({super.parent, required this.resolve});

  @override
  final double? Function(ScrollMetrics, bool bouncing) resolve;

  @override
  _HoldBouncingPhysics applyTo(ScrollPhysics? ancestor) =>
      _HoldBouncingPhysics(parent: buildParent(ancestor), resolve: resolve);
}

/// The shared scroll surface for chat-like lists: reversed scroll view, hold physics,
/// island inset and scroll-down button. It knows nothing of live chat or archive;
/// callers pass the slivers.
class ChatListShell extends StatelessWidget {
  const ChatListShell({
    super.key,
    required this.controller,
    required this.slivers,
    required this.onScrollNotification,
    this.onPointerSignal,
    this.center,
    this.resolve,
    this.alwaysScrollable = false,
    this.physics,
    this.atBottom,
    this.onJumpToBottom,
    this.heroTag,
    this.islandPage,
    this.clearsIsland = true,
    this.cacheExtent,
    this.scrollViewKey,
    this.semanticChildCount,
    this.keyboardDismissBehavior = ScrollViewKeyboardDismissBehavior.manual,
    this.dismissKeyboardOnTap = true,
  });

  final ScrollController controller;
  final List<Widget> slivers;
  final bool Function(ScrollNotification notification) onScrollNotification;
  final void Function(PointerSignalEvent event)? onPointerSignal;
  final Key? center;
  final double? Function(ScrollMetrics metrics, bool bouncing)? resolve;

  /// Takes drags even when the content fits, so a list with one rest still stretches instead of going dead.
  final bool alwaysScrollable;
  final ScrollPhysics? physics;
  final ValueListenable<bool>? atBottom;
  final VoidCallback? onJumpToBottom;
  final Object? heroTag;
  final String? islandPage;

  /// Whether this list clears the floating island; split chat turns it off for the pane off it.
  final bool clearsIsland;
  final ScrollCacheExtent? cacheExtent;
  final Key? scrollViewKey;
  final int? semanticChildCount;
  final ScrollViewKeyboardDismissBehavior keyboardDismissBehavior;

  /// iOS only: a touch anywhere on chat dismisses the keyboard. A Listener
  /// never competes with a row's tap, so the row action still runs.
  final bool dismissKeyboardOnTap;

  ScrollPhysics _physics() {
    final resolve = this.resolve;
    final iosMode = Settings.iosMode.value && defaultTargetPlatform != TargetPlatform.iOS;
    final parent = alwaysScrollable ? AlwaysScrollableScrollPhysics(parent: physics) : physics;
    if (resolve == null) {
      if (iosMode) return parent ?? const BouncingScrollPhysics();
      return parent ?? const ClampingScrollPhysics();
    }
    final ios = defaultTargetPlatform == TargetPlatform.iOS || iosMode;
    return ios
        ? _HoldBouncingPhysics(parent: parent, resolve: resolve)
        : _HoldClampingPhysics(parent: parent, resolve: resolve);
  }

  @override
  Widget build(BuildContext context) {
    final atBottom = this.atBottom;
    final onJumpToBottom = this.onJumpToBottom;
    // The whole shell listens to the mode: physics, dismiss behavior and the
    // keyboard listener all follow a toggle without a restart.
    return ValueListenableBuilder<bool>(
      valueListenable: Settings.iosMode,
      builder: (context, iosMode, _) {
        final dragDismiss =
            iosMode &&
            defaultTargetPlatform != TargetPlatform.iOS &&
            keyboardDismissBehavior == ScrollViewKeyboardDismissBehavior.manual;
        Widget content = Stack(
          clipBehavior: Clip.hardEdge,
          children: [
            Listener(
              onPointerSignal: onPointerSignal,
              child: NotificationListener<ScrollNotification>(
                onNotification: onScrollNotification,
                child: CustomScrollView(
                  key: scrollViewKey,
                  controller: controller,
                  reverse: true,
                  physics: _physics(),
                  scrollCacheExtent: cacheExtent,
                  center: center,
                  semanticChildCount: semanticChildCount,
                  keyboardDismissBehavior: dragDismiss
                      ? ScrollViewKeyboardDismissBehavior.onDrag
                      : keyboardDismissBehavior,
                  slivers: slivers,
                ),
              ),
            ),
            if (atBottom != null && onJumpToBottom != null)
              ValueListenableBuilder<bool>(
                valueListenable: atBottom,
                builder: (_, value, _) {
                  final button = Align(
                    alignment: Alignment.bottomRight,
                    child: Padding(
                      padding: const EdgeInsets.only(right: 16, bottom: 16),
                      child: ScrollDownButton(
                        atBottom: value,
                        heroTag: heroTag ?? 'scroll_down',
                        onPressed: onJumpToBottom,
                      ),
                    ),
                  );
                  return Positioned.fill(
                    child: clearsIsland ? IslandInset(page: islandPage, child: button) : button,
                  );
                },
              ),
          ],
        );
        if (dismissKeyboardOnTap && Settings.iosInteraction) {
          content = Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: (_) => FocusManager.instance.primaryFocus?.unfocus(),
            child: content,
          );
        }
        return content;
      },
    );
  }
}
