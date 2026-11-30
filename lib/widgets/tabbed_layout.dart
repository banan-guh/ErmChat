import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';

import '../l10n/l10n.dart';
import '../util/haptics.dart';
import '../util/insets.dart';
import 'chrome_menu_button.dart';
import 'design_tokens.dart';

// M3 Expressive fastSpatial spring (stiffness 800), critically damped.
class _SnapPhysics extends PageScrollPhysics {
  const _SnapPhysics({super.parent});

  static final SpringDescription _spring = SpringDescription.withDampingRatio(
    mass: 1.0,
    stiffness: 800.0,
    ratio: 1.0,
  );

  @override
  _SnapPhysics applyTo(ScrollPhysics? ancestor) =>
      _SnapPhysics(parent: buildParent(ancestor));

  @override
  SpringDescription get spring => _spring;
}

/// Page physics for a panel's `TabBarView`: the same fast settle the main
/// channel pager uses when the setting is on.
ScrollPhysics panelPagePhysics(bool fast) =>
    fast ? const _SnapPhysics() : const PageScrollPhysics();

class _AxisAwareFlingVelocityTracker extends VelocityTracker {
  _AxisAwareFlingVelocityTracker(super.kind)
    : _ios = IOSScrollViewFlingVelocityTracker(kind),
      super.withKind();

  final IOSScrollViewFlingVelocityTracker _ios;
  Offset? _lastPosition;
  double _totalDx = 0;
  double _totalDy = 0;

  @override
  void addPosition(Duration time, Offset position) {
    super.addPosition(time, position);
    _ios.addPosition(time, position);
    final last = _lastPosition;
    if (last != null) {
      final delta = position - last;
      _totalDx += delta.dx.abs();
      _totalDy += delta.dy.abs();
    }
    _lastPosition = position;
  }

  @override
  VelocityEstimate? getVelocityEstimate() {
    if (_totalDy >= _totalDx) {
      return super.getVelocityEstimate();
    }
    return _ios.getVelocityEstimate();
  }
}

class _SwipeScrollBehavior extends ScrollBehavior {
  const _SwipeScrollBehavior();

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => child;

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    return StretchingOverscrollIndicator(
      axisDirection: details.direction,
      clipBehavior: details.decorationClipBehavior ?? Clip.hardEdge,
      child: child,
    );
  }

  @override
  GestureVelocityTrackerBuilder velocityTrackerBuilder(BuildContext context) {
    return (PointerEvent event) => _AxisAwareFlingVelocityTracker(event.kind);
  }
}

/// The channels chrome tied to a page shows at the pager's fractional
/// [page], each with its offset in page widths: both neighbors mid-swipe,
/// else [selected] at rest.
List<(String, double)> swipeShown(
  List<String> names,
  double? page,
  String? selected,
) {
  final left = page?.floor() ?? -1;
  final t = page == null ? 0.0 : page - left;
  final swiping =
      t >= 0.001 && t <= 0.999 && left >= 0 && left + 1 < names.length;
  return swiping
      ? [(names[left], -t), (names[left + 1], 1 - t)]
      : [if (selected != null) (selected, 0.0)];
}

class TabbedLayout extends StatefulWidget {
  final List<String> tabs;
  final int selectedIndex;
  final ValueChanged<int> onSelectedIndexChanged;
  final ValueChanged<int>? onFocusChanged;
  final ValueChanged<int>? onTabTapped;
  final IndexedWidgetBuilder pageBuilder;
  final IndexedWidgetBuilder? tabBuilder;
  final AlignmentGeometry tabAlignment;
  final bool focusOnHalfDrag;
  final Color? tabBarColor;

  /// Snappier page-settle spring. False = stock PageScrollPhysics.
  final bool fastSnap;

  /// Keeps the pages beside the focused one built (and paused) so a manual
  /// swipe never mounts a page mid-gesture. They grow to full height over a
  /// few frames, spreading the layout cost. Off = only the visible page lives.
  final bool preloadAdjacentPages;

  /// Off hides tab strip (hidden-chrome / fullscreen mode).
  final bool showTabBar;

  /// Fullscreen: the system bars are hidden, so the cards take the top edge.
  final bool fullscreen;

  /// The pager's fractional page while it moves, so chrome outside the pages
  /// slides with them. Never written during build or layout: a position
  /// reported mid-frame lands right after it.
  final ValueNotifier<double?>? pageNotifier;

  /// Cards over the top of the pages (pin, poll, prediction, hype train).
  /// Gets the height left below its top, for keyboard-aware sizing.
  final Widget? pagesOverlay;

  /// Key for the page stack, so callers can anchor floating chrome to the
  /// pages instead of the screen.
  final GlobalKey? pagesKey;

  /// Gap around the [pagesOverlay] cards.
  static const double cardInset = kChromeMenuMargin / 2;

  /// Trailing action tab after the channels (compact layout's join button).
  /// It has no page: swipes never reach it and a tap runs [onAddTab]
  /// without moving the selection.
  final Widget? addTab;
  final VoidCallback? onAddTab;

  /// Pinned after the scrolling tabs (compact layout's top bar actions).
  final Widget? stripTrailing;

  /// Floats as a button in the pages' top-right corner while [fullscreen]
  /// hides the strip: the view menu, the way back out.
  final Widget? fullscreenMenu;

  /// Splits the strip into floating pills, tabs then [stripTrailing], over
  /// a clear strip.
  final bool stripBubbles;

  /// The strip's height with [stripBubbles]: the pills and their margins.
  static const double bubbleStripHeight = _bubbleH + 2 * _bubbleGap;
  static const double _bubbleH = 44;
  static const double _bubbleGap = 6;

  /// Status bar clearance above the strip when nothing sits over it.
  final double stripTopInset;

  /// Slot between the tab strip and the pages (stream player dock).
  final Widget? belowTabBar;

  /// Replaces the pager with one fixed view while the strip still selects.
  /// Split chat keeps both panes mounted and swaps channels through the tabs.
  final Widget? singlePage;

  /// Holds and drags a tab onto another to move it. A hold that never moves
  /// does nothing.
  final void Function(int oldIndex, int newIndex)? onReorderTabs;

  /// Rows for a held tab's channel menu. [close] dismisses it.
  final List<Widget> Function(
    BuildContext context,
    int index,
    VoidCallback close,
  )?
  tabMenuBuilder;

  const TabbedLayout({
    super.key,
    required this.tabs,
    required this.selectedIndex,
    required this.onSelectedIndexChanged,
    required this.pageBuilder,
    this.onFocusChanged,
    this.onTabTapped,
    this.tabBuilder,
    this.tabAlignment = Alignment.centerLeft,
    this.focusOnHalfDrag = false,
    this.tabBarColor,
    this.fastSnap = true,
    this.preloadAdjacentPages = false,
    this.showTabBar = true,
    this.fullscreen = false,
    this.pageNotifier,
    this.pagesOverlay,
    this.pagesKey,
    this.addTab,
    this.onAddTab,
    this.stripTrailing,
    this.fullscreenMenu,
    this.stripBubbles = false,
    this.stripTopInset = 0,
    this.belowTabBar,
    this.singlePage,
    this.onReorderTabs,
    this.tabMenuBuilder,
  });

  @override
  State<TabbedLayout> createState() => TabbedLayoutState();
}

class TabbedLayoutState extends State<TabbedLayout>
    with TickerProviderStateMixin {
  /// Row height in the channel dropdown: denser than a menu's default.
  static const double _channelRowH = 40;

  // Pager is single writer: indicator, focus, selection derived one-way from its position.
  PageController? _pageController;

  // Visual mirror for tab strip. Index set instantly; offset rides on [TabController.offset].
  TabController? _tabController;

  int _tabLength = 0;
  // Whether the controller was built with the trailing add tab slot.
  bool _hasAddTab = false;
  // Last reported index. Dedups settle commits.
  int _lastReportedIndex = 0;
  // Drag-reorder state. A hold picks the tab up and opens its menu; moving
  // closes the menu and lets the tab follow the finger.
  bool _tabDragMoved = false;
  Offset? _tabDragStartGlobal;
  int? _tabDragGap;
  Offset? _tabDragGlobal;
  bool _tabDragRtl = false;
  List<Rect> _tabDragRects = const [];
  double _tabDragStartPixels = 0;
  ScrollPosition? _tabDragStrip;
  double _tabDragSpeed = 0;
  Duration _tabDragLastTick = Duration.zero;
  late final Ticker _tabDragTick;
  // Previous tab order, so a reorder can jump the pager instead of animating.
  List<String> _tabOrder = const [];
  // Anchors the strip scroll for edge auto-scroll during a tab drag.
  final _tabBarKey = GlobalKey();
  // One key per tab for measuring where a drag would land.
  List<GlobalKey> _tabKeys = const [];
  // One menu controller per tab; the held tab's controller opens its menu.
  List<MenuController> _tabMenuControllers = const [];
  int? _tabDragIndex;
  // Focused page index. Pages outside it get TickerMode disabled, so
  // background channels stop rebuilding and animating.
  int _activeIndex = 0;
  // True while the pager is moving; offscreen pages wait to grow then.
  final _moving = ValueNotifier<bool>(false);
  // In-flight jump target. Intermediate crossings are flyover (no focus/commit). Cleared on land or finger grab.
  int? _programmaticTarget;
  // True while a finger holds the pager.
  bool _pointerDragging = false;
  // A prop-driven selection change that arrived mid-drag; applied on lift.
  int? _deferredProgrammaticIndex;
  // True only inside the pre-jump of a long _goTo; swallows the transient
  // scroll-end so the landing still owns the commit.
  bool _preJumping = false;
  // The pages stack's key, so floating chrome anchors to the pages.
  final _pagesKey = GlobalKey();

  // DankChat's toolbar tracker: hide after 100dp of upward drag, show after
  // 36dp down, and reset the accumulator when the drag reverses.
  static const double _bubbleHideThreshold = 100;
  static const double _bubbleShowThreshold = 36;
  // The newest row is live chat, where the bubbles always stay up.
  static const double _newestEps = 0.5;
  // Fastest edge auto-scroll while dragging a tab.
  static const double _maxTabScrollSpeed = 520;
  double _retractAccum = 0;
  final _stripRetracted = ValueNotifier<bool>(false);
  final _stripOverflow = ValueNotifier<bool>(false);
  // The list whose history scroll hid the strip. A neighbor page or the other
  // split pane also sits at newest, and must not bring the chrome back.
  BuildContext? _retractContext;

  // Width of the fade where tabs meet the pinned strip actions.
  static const double _stripFade = 12;
  static const double _bubbleArrowWidth = 24;
  static const double _bubbleArrowBackingWidth = _bubbleArrowWidth + 2;
  static const double _bubbleFadeWidth = 48;
  // End padding lets the last tab scroll clear of the arrow's fade.
  static const double _bubbleArrowSpacer = _bubbleArrowBackingWidth;
  static const _jumpDuration = Motion.slow;
  // Longest span animated in one go. Longer jumps land within this distance
  // first, so the flight only builds a few pages (as ViewPager2 does).
  static const _jumpSpan = 3;

  void _initControllers() {
    final len = widget.tabs.length;
    _stripOverflow.value = false;
    _tabLength = len;
    _hasAddTab = widget.addTab != null;
    _tabOrder = List.of(widget.tabs);
    _tabKeys = [
      for (var i = 0; i < len; i++) GlobalKey(debugLabel: 'channel tab $i'),
    ];
    _tabMenuControllers = [for (var i = 0; i < len; i++) MenuController()];
    _resetTabDrag();
    // Pages shift when channels change, so the old retracting list is gone.
    _retractContext = null;
    _tabController?.dispose();
    _tabController = null;
    if (len == 0) {
      _pageController?.dispose();
      _pageController = null;
      return;
    }
    final idx = widget.selectedIndex.clamp(0, len - 1);
    _lastReportedIndex = idx;
    _activeIndex = idx;
    _programmaticTarget = null;
    _deferredProgrammaticIndex = null;
    _pointerDragging = false;
    // PageController kept across tab-count changes (swap reuses stale ScrollPosition). Only TabController recreated.
    if (widget.singlePage != null) {
      _pageController?.dispose();
      _pageController = null;
    } else {
      _pageController ??= PageController(initialPage: idx);
    }
    _tabController = TabController(
      length: len + (_hasAddTab ? 1 : 0),
      vsync: this,
      initialIndex: idx,
    );
    // Force page to selection on controller swap via _goTo (suppresses flyover commits).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _goTo(idx);
      // The page reaches idx via _goTo, but the scrollable tab strip only
      // auto-scrolls to the selected tab on an index change/animation, and a
      // controller swap sets initialIndex without firing that. When the page
      // is already parked on idx (initialPage honored) _goTo early-returns and
      // no scroll notification fires, so the new tab stays off-screen. Drive
      // the strip directly so it always reveals the added channel.
      _tabController?.animateTo(idx);
    });
  }

  // ---- One-way mirror: physical page -> tab strip visuals ------------------

  // The strip's scroll position, and whether a finger scrolled it away from
  // where the pager puts it.
  ScrollPosition? _stripPosition;
  bool _stripDisplaced = false;
  // Glides the strip from where the finger left it to where TabBar puts
  // it. The target moves with the swipe, so each tick blends toward the
  // latest one and the glide ends exactly on it.
  late final _stripCatchUp = AnimationController(
    vsync: this,
    duration: Motion.normal,
  )..addListener(_glideStrip);
  double _glideFrom = 0;
  double _glideTo = 0;

  void _updateStripOverflow(ScrollMetrics metrics) {
    final overflows = metrics.maxScrollExtent > 0;
    if (_stripOverflow.value != overflows) _stripOverflow.value = overflows;
  }

  bool _onStripMetrics(ScrollMetricsNotification n) {
    _updateStripOverflow(n.metrics);
    return false;
  }

  bool _onStripNotification(ScrollNotification n) {
    _updateStripOverflow(n.metrics);
    if (n is ScrollStartNotification && n.dragDetails != null) {
      final context = n.context;
      _stripPosition = context == null
          ? null
          : Scrollable.maybeOf(context)?.position;
      _stripDisplaced = true;
      _stripCatchUp.stop();
    }
    return false;
  }

  void _glideStrip() {
    final strip = _stripPosition;
    if (strip == null ||
        !strip.hasPixels ||
        strip.context.notificationContext?.mounted != true) {
      _stripCatchUp.stop();
      return;
    }
    final t = Motion.enter.transform(_stripCatchUp.value);
    strip.jumpTo(_glideFrom + (_glideTo - _glideFrom) * t);
  }

  void _mirrorPageToStrip(double page) {
    final ctrl = _tabController;
    if (ctrl == null) return;
    if (ctrl.indexIsChanging) {
      // A tab tap scrolls the strip itself.
      _stripCatchUp.stop();
      return;
    }
    final strip = _stripPosition;
    if (strip == null || !strip.hasPixels) {
      _syncStrip(ctrl, page);
      return;
    }
    if (_stripCatchUp.isAnimating) {
      // TabBar re-centres the strip on every offset tick: take that as
      // the new target and put the strip back on the glide.
      _syncStrip(ctrl, page);
      _glideTo = strip.pixels;
      _glideStrip();
      return;
    }
    if (!_stripDisplaced) {
      _syncStrip(ctrl, page);
      return;
    }
    // TabBar jumps a scrolled-away strip back to the tab on the first
    // offset tick. Read where it lands, then glide there instead.
    final from = strip.pixels;
    _syncStrip(ctrl, page);
    final to = strip.pixels;
    // A tick that moves nothing (the drag's first, at rest) leaves the
    // strip displaced for the next.
    if ((to - from).abs() < 1) return;
    _stripDisplaced = false;
    _glideFrom = from;
    _glideTo = to;
    _stripCatchUp.forward(from: 0);
    _glideStrip();
  }

  void _syncStrip(TabController ctrl, double page) {
    final clamped = page.clamp(0.0, (_tabLength - 1).toDouble());
    final nearest = clamped.round();
    if (nearest != ctrl.index) {
      ctrl.index = nearest;
    }
    // Sign matches TabBarView's own sync: offset = page - index.
    ctrl.offset = clamped - nearest;
  }

  // ---- The single funnel: physical page position ---------------------------

  bool _onPageNotification(ScrollNotification notification) {
    final metrics = notification.metrics;
    if (metrics.axis == Axis.vertical) {
      _updateStripRetraction(notification);
      return false;
    }
    if (metrics is! PageMetrics || metrics.page == null) return false;
    final page = metrics.page!.clamp(0.0, (_tabLength - 1).toDouble());

    if (notification is ScrollStartNotification) _moving.value = true;
    if (notification is ScrollEndNotification) _moving.value = false;

    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      // Finger grabbed pager: animated jump loses ownership.
      _pointerDragging = true;
      _programmaticTarget = null;
    }

    // The pre-jump of a long _goTo is a transient warp, not the destination.
    if (_preJumping) return false;

    _reportPage(page);
    _mirrorPageToStrip(page);

    // Half-drag focus: follow nearest page, skip flyover of targeted jumps.
    // A pointer-held swipe keeps focus through its ballistic tail; programmatic
    // jumps have neither a drag nor a held pointer.
    if (notification is ScrollUpdateNotification &&
        !_isProgrammaticJump &&
        !_preJumping &&
        (_pointerDragging || notification.dragDetails != null) &&
        widget.focusOnHalfDrag) {
      final nearest = page.round();
      if (nearest != _lastReportedIndex) {
        _lastReportedIndex = nearest;
        _setActiveIndex(nearest);
        widget.onFocusChanged?.call(nearest);
      }
    }

    if (notification is ScrollEndNotification) {
      final wasDragging = _pointerDragging;
      // Scroll end = no finger. Stolen pointer (back/shade/switcher) cancels drag without dragDetails.
      _pointerDragging = false;
      final nearest = page.round();
      if (!wasDragging) {
        // Final rest: page's actual position wins. HomeScreen selection guard dedupes.
        _programmaticTarget = null;
        if (nearest != _lastReportedIndex) {
          _lastReportedIndex = nearest;
          _setActiveIndex(nearest);
          widget.onSelectedIndexChanged(nearest);
        }
      } else if (notification.dragDetails != null) {
        // Finger lift: the ballistic snap follows; its landing commits.
        _applyDeferredProgrammatic();
      } else {
        // Pointer steal: commit honest position, settle or fly to deferred selection.
        _programmaticTarget = null;
        if (nearest != _lastReportedIndex) {
          _lastReportedIndex = nearest;
          _setActiveIndex(nearest);
          widget.onSelectedIndexChanged(nearest);
        }
        if (_deferredProgrammaticIndex != null) {
          _applyDeferredProgrammatic();
        } else {
          _goTo(nearest);
        }
      }
    }
    return false;
  }

  bool get _isProgrammaticJump => _programmaticTarget != null;

  // The newest row is live chat, so the chrome returns however the list got
  // there: a FAB jump, a fling, or a rebuilt window that emits no scroll.
  void _syncStripToNewest(ScrollMetrics metrics, BuildContext? context) {
    if (_stripRetracted.value &&
        _retractContext != null &&
        context != null &&
        context != _retractContext) {
      return;
    }
    if (metrics.pixels > metrics.minScrollExtent + _newestEps) return;
    _retractAccum = 0;
    _stripRetracted.value = false;
    _retractContext = null;
  }

  bool _onPageMetrics(ScrollMetricsNotification notification) {
    if (!widget.stripBubbles || !widget.showTabBar) return false;
    if (notification.metrics.axis == Axis.vertical) {
      _syncStripToNewest(notification.metrics, notification.context);
    }
    return false;
  }

  // A reversed chat list grows [pixels] as the reader moves up into history,
  // so a positive drag delta means reading older rows. Ballistic and
  // layout-driven updates carry no drag details and never move the strip.
  void _updateStripRetraction(ScrollNotification notification) {
    if (!widget.stripBubbles || !widget.showTabBar) return;
    _syncStripToNewest(notification.metrics, notification.context);
    if (notification is! ScrollUpdateNotification ||
        notification.dragDetails == null) {
      return;
    }
    final delta = notification.scrollDelta ?? 0;
    if (delta == 0) return;
    // An overscroll on a list with nothing past the viewport is not reading
    // history. A fitted chat stretches or bounces, it does not scroll.
    if (delta > 0 && notification.metrics.extentAfter <= 0) return;
    if ((_retractAccum > 0 && delta < 0) || (_retractAccum < 0 && delta > 0)) {
      _retractAccum = 0;
    }
    _retractAccum += delta;
    if (_retractAccum > _bubbleHideThreshold) {
      _retractContext = notification.context;
      _stripRetracted.value = true;
      _retractAccum = 0;
    } else if (_retractAccum < -_bubbleShowThreshold) {
      _stripRetracted.value = false;
      _retractContext = null;
      _retractAccum = 0;
    }
  }

  // Content width of the bubble tab pill, so it stays a bubble instead of a
  // full-width grey bar. The matching tabBuilder uses the same 14pt semibold
  // label; each Tab adds 12pt of label padding on both sides.
  double _bubbleTabWidth(BuildContext context) {
    final style = DefaultTextStyle.of(
      context,
    ).style.merge(const TextStyle(fontSize: 14, fontWeight: FontWeight.w600));
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    var width = 0.0;
    for (final tab in widget.tabs) {
      final painter = TextPainter(
        text: TextSpan(text: tab, style: style),
        textDirection: direction,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      width += painter.width.ceilToDouble() + 24;
      painter.dispose();
    }
    if (_hasAddTab) width += 48;
    width += 12; // pill horizontal padding
    return width + 8; // room for the scrollable TabBar's rounding
  }

  int? _pendingActiveIndex;
  double? _pendingPage;
  bool _pageFlushQueued = false;

  /// Publishes the pager's page to [TabbedLayout.pageNotifier]. A notification
  /// can arrive from build or layout, where a write would mark listeners dirty,
  /// so that frame's last page lands right after it. Nothing is dropped.
  void _reportPage(double page) {
    if (widget.pageNotifier == null) return;
    if (SchedulerBinding.instance.schedulerPhase !=
        SchedulerPhase.persistentCallbacks) {
      widget.pageNotifier!.value = page;
      return;
    }
    _pendingPage = page;
    if (_pageFlushQueued) return;
    _pageFlushQueued = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _pageFlushQueued = false;
      final pending = _pendingPage;
      _pendingPage = null;
      if (!mounted || pending == null) return;
      widget.pageNotifier?.value = pending;
    });
  }

  /// Marks [index] as the visible page. Defers out of the layout phase so a
  /// scroll notification cannot setState mid-build.
  void _setActiveIndex(int index) {
    // The latest request wins; a queued older one is dropped.
    _pendingActiveIndex = null;
    if (_activeIndex == index) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      _pendingActiveIndex = index;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        final pending = _pendingActiveIndex;
        if (mounted && pending != null) _setActiveIndex(pending);
      });
      return;
    }
    setState(() => _activeIndex = index);
  }

  // ---- Entry points that drive the pager -----------------------------------

  void _goTo(int index, {bool jump = false}) {
    if (index < 0 || index >= _tabLength) return;
    final pc = _pageController;
    if (widget.singlePage != null) {
      // A single page answers no swipes, so the strip alone moves.
      _programmaticTarget = null;
      _lastReportedIndex = index;
      _setActiveIndex(index);
      _tabController?.animateTo(index);
      return;
    }
    // A jump can arrive before the pager has a position to move.
    if (pc == null || !pc.hasClients) return;
    if (jump) {
      // A reorder moves the selected page without moving the user.
      pc.jumpToPage(index);
      _programmaticTarget = null;
      _lastReportedIndex = index;
      _setActiveIndex(index);
      _tabController?.animateTo(index);
      return;
    }
    final page = pc.page;
    if (page != null && page.round() == index) {
      // Zero-distance jump: settle bookkeeping here.
      _programmaticTarget = null;
      if (_lastReportedIndex != index) {
        _lastReportedIndex = index;
        _setActiveIndex(index);
        widget.onSelectedIndexChanged(index);
      }
      return;
    }
    _programmaticTarget = index;
    // forcePixels past maxScrollExtent to materialize the new page (lazy PageView extent is stale).
    final vw = pc.position.viewportDimension;
    final target = index * vw;
    if (target > pc.position.maxScrollExtent) {
      // ignore: invalid_use_of_protected_member
      pc.position.forcePixels(target);
      _programmaticTarget = null;
      if (_lastReportedIndex != index) {
        _lastReportedIndex = index;
        _setActiveIndex(index);
        widget.onSelectedIndexChanged(index);
      }
      return;
    }
    // Warp near the target first so the flight does not build and paint every
    // page in between. The warp's scroll notification is swallowed above.
    final current = page?.round();
    if (current != null && (index - current).abs() > _jumpSpan) {
      _preJumping = true;
      pc.jumpToPage(index > current ? index - _jumpSpan : index + _jumpSpan);
      _preJumping = false;
    }
    pc.animateToPage(index, duration: _jumpDuration, curve: Motion.move);
  }

  void _onTabTap(int index) {
    if (index >= _tabLength) {
      // TabBar already started animating to the add tab; snap it back.
      _tabController?.index = _lastReportedIndex;
      widget.onAddTab?.call();
      return;
    }
    widget.onTabTapped?.call(index);
    // Tap is an explicit choice: commit the target now instead of on landing.
    // The landing report dedups against _lastReportedIndex.
    if (index != _lastReportedIndex) {
      _lastReportedIndex = index;
      _setActiveIndex(index);
      widget.onSelectedIndexChanged(index);
    }
    _goTo(index);
  }

  /// One channel tab. With [TabbedLayout.onReorderTabs], holding it picks it
  /// up.
  Widget _buildTabItem(BuildContext context, int i) {
    final body = SizedBox(
      height: double.infinity,
      child: InkWell(
        onTap: () => _onTabTap(i),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Center(
            child: widget.tabBuilder?.call(context, i) ?? Text(widget.tabs[i]),
          ),
        ),
      ),
    );
    final key = widget.onReorderTabs != null && i < _tabKeys.length
        ? _tabKeys[i]
        : null;
    if (widget.onReorderTabs == null) return Tab(key: key, child: body);

    final gap = _tabDragGap;
    final markerTab = gap == null
        ? null
        : (gap == widget.tabs.length ? widget.tabs.length - 1 : gap);
    final markerRight = gap == widget.tabs.length ? !_tabDragRtl : _tabDragRtl;
    final marker = markerTab == i;
    final scheme = Theme.of(context).colorScheme;
    final line = BorderSide(color: scheme.primary, width: 3);
    final draggable = LongPressDraggable<int>(
      data: i,
      feedback: _tabDragFeedback(context, i),
      childWhenDragging: Opacity(opacity: 0.35, child: body),
      onDragStarted: () => _startTabDrag(i),
      onDragUpdate: _onTabDragUpdate,
      onDragEnd: (_) => _endTabDrag(i),
      child: AnimatedContainer(
        duration: Motion.fast,
        decoration: BoxDecoration(
          color: marker
              ? scheme.primary.withValues(alpha: 0.12)
              : Colors.transparent,
          border: marker
              ? Border(
                  left: markerRight ? BorderSide.none : line,
                  right: markerRight ? line : BorderSide.none,
                )
              : null,
        ),
        child: body,
      ),
    );
    final menuBuilder = widget.tabMenuBuilder;
    final controller = i < _tabMenuControllers.length
        ? _tabMenuControllers[i]
        : null;
    final child = menuBuilder != null && controller != null
        ? MenuAnchor(
            controller: controller,
            menuChildren: menuBuilder(context, i, controller.close),
            builder: (context, _, child) => child!,
            child: draggable,
          )
        : draggable;
    return Tab(key: key, child: child);
  }

  void _startTabDrag(int i) {
    final strip = _tabBarScrollPosition();
    final rects = <Rect>[];
    for (final key in _tabKeys) {
      final box = key.currentContext?.findRenderObject();
      if (box is RenderBox && box.hasSize) {
        rects.add(box.localToGlobal(Offset.zero) & box.size);
      }
    }
    _tabDragGap = null;
    _tabDragMoved = false;
    _tabDragStartGlobal = null;
    _tabDragGlobal = null;
    _tabDragRtl = Directionality.of(context) == TextDirection.rtl;
    _tabDragRects = rects;
    _tabDragStrip = strip;
    _tabDragStartPixels = strip != null && strip.hasPixels ? strip.pixels : 0;
    _tabDragSpeed = 0;
    final box = i < _tabKeys.length
        ? _tabKeys[i].currentContext?.findRenderObject()
        : null;
    final anchor = box is RenderBox && box.hasSize
        ? box.localToGlobal(Offset.zero) & box.size
        : null;
    _tabDragStartGlobal = anchor?.center;
    _tabDragIndex = i;
    if (widget.tabMenuBuilder != null && i < _tabMenuControllers.length) {
      _tabMenuControllers[i].open();
    }
    Haptics.press();
  }

  void _resetTabDrag() {
    _stopTabAutoScroll();
    _tabDragGap = null;
    _tabDragGlobal = null;
    _tabDragStartGlobal = null;
    _tabDragRects = const [];
    _tabDragStrip = null;
    _tabDragMoved = false;
    _tabDragIndex = null;
  }

  void _endTabDrag(int from) {
    final gap = _tabDragGap;
    final moved = _tabDragMoved;
    _resetTabDrag();
    setState(() {});
    if (!moved) return;
    if (gap == null) return;
    // The gap is before-tab in the current order; the callback wants the
    // index after the moved tab is removed.
    final to = gap > from ? gap - 1 : gap;
    if (to == from) return;
    Haptics.press();
    widget.onReorderTabs?.call(from, to);
  }

  Widget _tabDragFeedback(BuildContext context, int i) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: Colors.transparent,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: ShapeDecoration(
          color: scheme.surfaceContainerHighest,
          shape: const StadiumBorder(),
          shadows: const [
            BoxShadow(
              color: Color(0x44000000),
              blurRadius: 12,
              offset: Offset(0, 4),
            ),
          ],
        ),
        child: Text(
          widget.tabs[i],
          maxLines: 1,
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
      ),
    );
  }

  void _onTabDragUpdate(DragUpdateDetails details) {
    _tabDragGlobal = details.globalPosition;
    final start = _tabDragStartGlobal;
    if (start == null) {
      _tabDragStartGlobal = details.globalPosition;
    } else if (!_tabDragMoved &&
        (details.globalPosition - start).distance > 24) {
      _tabDragMoved = true;
      final index = _tabDragIndex;
      if (widget.tabMenuBuilder != null &&
          index != null &&
          index < _tabMenuControllers.length) {
        _tabMenuControllers[index].close();
      }
    }
    _updateTabDragGap();
    _updateTabDragSpeed(details.globalPosition);
  }

  /// The gap under the pointer, recomputed as the strip scrolls under it.
  void _updateTabDragGap() {
    final pointer = _tabDragGlobal;
    final rects = _tabDragRects;
    if (pointer == null || rects.isEmpty) return;
    if (_tabDragBelowStrip(pointer)) {
      if (_tabDragGap != null) setState(() => _tabDragGap = null);
      return;
    }
    final strip = _tabDragStrip;
    final scrolled = strip != null && strip.hasPixels
        ? strip.pixels - _tabDragStartPixels
        : 0.0;
    var gap = 0;
    for (final rect in rects) {
      final center = rect.center.dx - scrolled;
      if (_tabDragRtl ? center > pointer.dx : center < pointer.dx) gap++;
    }
    if (gap != _tabDragGap) setState(() => _tabDragGap = gap);
  }

  void _updateTabDragSpeed(Offset global) {
    if (_tabDragBelowStrip(global)) {
      _stopTabAutoScroll();
      return;
    }
    final box = _tabBarKey.currentContext?.findRenderObject();
    final strip = _tabDragStrip;
    if (box is! RenderBox ||
        !box.hasSize ||
        strip == null ||
        !strip.hasPixels) {
      _stopTabAutoScroll();
      return;
    }
    final x = box.globalToLocal(global).dx;
    final width = box.size.width;
    final edge = (width * 0.22).clamp(56.0, 96.0).toDouble();
    double speed = 0;
    if (x < edge) {
      final strength = ((edge - x) / edge).clamp(0.0, 1.0).toDouble();
      speed = -_maxTabScrollSpeed * strength;
    } else if (x > width - edge) {
      final strength = ((x - (width - edge)) / edge).clamp(0.0, 1.0).toDouble();
      speed = _maxTabScrollSpeed * strength;
    }
    _tabDragSpeed = speed;
    if (speed == 0) {
      _stopTabAutoScroll();
    } else if (!_tabDragTick.isActive) {
      _tabDragLastTick = Duration.zero;
      _tabDragTick.start();
    }
  }

  void _stopTabAutoScroll() {
    if (_tabDragTick.isActive) _tabDragTick.stop();
    _tabDragSpeed = 0;
    _tabDragLastTick = Duration.zero;
  }

  /// True once the pointer leaves the strip for the split and action zones.
  bool _tabDragBelowStrip(Offset global) {
    final box = _tabBarKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return false;
    final bottom = box.localToGlobal(Offset.zero).dy + box.size.height;
    return global.dy > bottom + 24;
  }

  void _onTabDragTick(Duration elapsed) {
    final dt =
        (elapsed - _tabDragLastTick).inMicroseconds /
        Duration.microsecondsPerSecond;
    _tabDragLastTick = elapsed;
    final strip = _tabDragStrip;
    if (dt <= 0 || _tabDragSpeed == 0 || strip == null || !strip.hasPixels) {
      return;
    }
    final next = (strip.pixels + _tabDragSpeed * dt)
        .clamp(strip.minScrollExtent, strip.maxScrollExtent)
        .toDouble();
    if (next == strip.pixels) {
      _stopTabAutoScroll();
      return;
    }
    strip.jumpTo(next);
    _updateTabDragGap();
  }

  ScrollPosition? _tabBarScrollPosition() {
    final context = _tabBarKey.currentContext;
    if (context is! Element) return null;
    ScrollPosition? found;
    void visit(Element element) {
      if (found != null) return;
      final state = element is StatefulElement ? element.state : null;
      if (state is ScrollableState) {
        found = state.position;
        return;
      }
      element.visitChildElements(visit);
    }

    context.visitChildElements(visit);
    return found;
  }

  void _applyDeferredProgrammatic() {
    final pending = _deferredProgrammaticIndex;
    if (pending == null) return;
    _deferredProgrammaticIndex = null;
    _goTo(pending);
  }

  @override
  void initState() {
    super.initState();
    _tabDragTick = createTicker(_onTabDragTick);
    _initControllers();
  }

  @override
  void didUpdateWidget(TabbedLayout oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((oldWidget.singlePage == null) != (widget.singlePage == null)) {
      _initControllers();
      return;
    }
    if (oldWidget.selectedIndex != widget.selectedIndex ||
        oldWidget.stripBubbles != widget.stripBubbles ||
        oldWidget.showTabBar != widget.showTabBar) {
      _stripRetracted.value = false;
      _retractAccum = 0;
      _retractContext = null;
    }
    final len = widget.tabs.length;
    final orderChanged =
        len == _tabOrder.length && !listEquals(_tabOrder, widget.tabs);
    _tabOrder = List.of(widget.tabs);
    if (len != _tabLength || (widget.addTab != null) != _hasAddTab) {
      _initControllers();
    } else if (len > 0) {
      // Externally-driven selection change. Pager follows unless finger is down (defers to lift).
      final idx = widget.selectedIndex.clamp(0, len - 1);
      if (idx != _lastReportedIndex) {
        if (_pointerDragging) {
          _deferredProgrammaticIndex = idx;
        } else if (!_isProgrammaticJump || _programmaticTarget != idx) {
          _goTo(idx, jump: orderChanged);
        }
      }
    }
  }

  @override
  void dispose() {
    _moving.dispose();
    _stripRetracted.dispose();
    _stripOverflow.dispose();
    _stripCatchUp.dispose();
    _pageController?.dispose();
    _tabController?.dispose();
    _tabDragTick.dispose();
    super.dispose();
  }

  TabAlignment _resolveTabAlignment() {
    if (widget.tabAlignment == Alignment.center) {
      return TabAlignment.center;
    }
    return TabAlignment.start;
  }

  @override
  Widget build(BuildContext context) {
    final tabs = widget.tabs;
    if (tabs.isEmpty) return const SizedBox.shrink();

    final theme = Theme.of(context);

    // The OS back-gesture strip is exactly as wide as the platform reports.
    // Zero (iOS, three-button nav, desktop, web) leaves the edge to the pages.
    final edgeInset = MediaQuery.systemGestureInsetsOf(context);

    // The Row stays put with or without trailing actions, so a layout flip
    // never remounts the TabBar.
    final bubbles = widget.stripBubbles;
    Widget pill(Widget child, {Key? key, double horizontal = 6}) => bubbles
        // The stadium ends curve in, so the tab indicator would run past them
        // as a square otherwise.
        ? ClipPath(
            clipper: const ShapeBorderClipper(shape: StadiumBorder()),
            child: DecoratedBox(
              key: key,
              decoration: ShapeDecoration(
                color: theme.colorScheme.surfaceContainerHigh,
                shape: const StadiumBorder(),
              ),
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: horizontal),
                child: child,
              ),
            ),
          )
        : child;
    final tabStrip = Padding(
      padding: bubbles
          ? EdgeInsets.fromLTRB(
              8,
              widget.stripTopInset + TabbedLayout._bubbleGap,
              8,
              TabbedLayout._bubbleGap,
            )
          : EdgeInsets.only(top: widget.stripTopInset),
      child: SizedBox(
        height: bubbles ? TabbedLayout._bubbleH : 40,
        child: Row(
          children: [
            Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: SizedBox(
                  width: bubbles ? _bubbleTabWidth(context) : null,
                  child: pill(
                    key: const ValueKey('strip_bubble_tabs'),
                    Row(
                      children: [
                        Expanded(
                          child: ValueListenableBuilder<bool>(
                            valueListenable: _stripOverflow,
                            builder: (_, overflow, _) => Stack(
                              children: [
                                SizedBox.expand(
                                  child:
                                      // Fades tabs out where they scroll under the pinned actions
                                      // instead of hard-cutting them. Always mounted (fully opaque
                                      // without actions) so a layout flip never remounts the TabBar.
                                      ShaderMask(
                                        blendMode: BlendMode.dstIn,
                                        shaderCallback: (rect) {
                                          final fadeWidth = bubbles
                                              ? overflow
                                                    ? _bubbleFadeWidth
                                                    : 0
                                              : widget.stripTrailing == null
                                              ? 0
                                              : _stripFade;
                                          if (fadeWidth == 0) {
                                            return const LinearGradient(
                                              colors: [
                                                Colors.white,
                                                Colors.white,
                                              ],
                                            ).createShader(
                                              rect,
                                              textDirection: Directionality.of(
                                                context,
                                              ),
                                            );
                                          }
                                          final fadeStart =
                                              (1 - fadeWidth / rect.width)
                                                  .clamp(0.0, 1.0);
                                          if (bubbles) {
                                            final fadeEnd =
                                                (1 -
                                                        _bubbleArrowWidth /
                                                            rect.width)
                                                    .clamp(0.0, 1.0);
                                            return LinearGradient(
                                              begin: AlignmentDirectional
                                                  .centerStart,
                                              end: AlignmentDirectional
                                                  .centerEnd,
                                              colors: [
                                                Colors.white,
                                                Colors.white,
                                                Colors.white.withValues(
                                                  alpha: 0.35,
                                                ),
                                                Colors.white.withValues(
                                                  alpha: 0.35,
                                                ),
                                              ],
                                              stops: [0, fadeStart, fadeEnd, 1],
                                            ).createShader(
                                              rect,
                                              textDirection: Directionality.of(
                                                context,
                                              ),
                                            );
                                          }
                                          return LinearGradient(
                                            begin: AlignmentDirectional
                                                .centerStart,
                                            end: AlignmentDirectional.centerEnd,
                                            colors: const [
                                              Colors.white,
                                              Colors.white,
                                              Colors.transparent,
                                            ],
                                            stops: [0, fadeStart, 1],
                                          ).createShader(
                                            rect,
                                            textDirection: Directionality.of(
                                              context,
                                            ),
                                          );
                                        },
                                        // TabBar disables the behavior-built overscroll indicator
                                        // for scrollable tabs, so install the stretch directly.
                                        child: StretchingOverscrollIndicator(
                                          axisDirection:
                                              Directionality.of(context) ==
                                                  TextDirection.rtl
                                              ? AxisDirection.left
                                              : AxisDirection.right,
                                          child: ScrollConfiguration(
                                            behavior:
                                                const _SwipeScrollBehavior(),
                                            child: NotificationListener<ScrollNotification>(
                                              onNotification:
                                                  _onStripNotification,
                                              child: NotificationListener<ScrollMetricsNotification>(
                                                onNotification: _onStripMetrics,
                                                child: TabBar(
                                                  key: _tabBarKey,
                                                  controller: _tabController,
                                                  onTap: _onTabTap,
                                                  isScrollable: true,
                                                  tabAlignment:
                                                      _resolveTabAlignment(),
                                                  // Lets the last tab scroll clear of the fade.
                                                  padding: EdgeInsetsDirectional.only(
                                                    end: bubbles
                                                        ? overflow
                                                              ? _bubbleArrowSpacer
                                                              : 0
                                                        : widget.stripTrailing ==
                                                              null
                                                        ? 0
                                                        : _stripFade,
                                                  ),
                                                  labelPadding: EdgeInsets.zero,
                                                  indicator: BoxDecoration(
                                                    border: Border(
                                                      bottom: BorderSide(
                                                        color: theme
                                                            .colorScheme
                                                            .primary,
                                                        width: 2,
                                                      ),
                                                    ),
                                                  ),
                                                  indicatorSize:
                                                      TabBarIndicatorSize.label,
                                                  // No full-width divider; the strip's tone separates it.
                                                  dividerHeight: 0,
                                                  tabs: [
                                                    for (
                                                      var i = 0;
                                                      i < tabs.length;
                                                      i++
                                                    )
                                                      _buildTabItem(context, i),
                                                    if (_hasAddTab)
                                                      Tab(
                                                        child: Padding(
                                                          padding:
                                                              const EdgeInsets.symmetric(
                                                                horizontal: 12,
                                                              ),
                                                          child: widget.addTab,
                                                        ),
                                                      ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                ),
                                if (bubbles)
                                  PositionedDirectional(
                                    end: 0,
                                    top: 0,
                                    bottom: 0,
                                    width: _bubbleArrowBackingWidth,
                                    child: IgnorePointer(
                                      ignoring: !overflow,
                                      child: ExcludeSemantics(
                                        excluding: !overflow,
                                        child: AnimatedOpacity(
                                          key: const Key('channel_arrow_fade'),
                                          opacity: overflow ? 1 : 0,
                                          duration: Motion.fast,
                                          child: DecoratedBox(
                                            decoration: BoxDecoration(
                                              border: BorderDirectional(
                                                end: BorderSide(
                                                  color: theme
                                                      .colorScheme
                                                      .surfaceContainerHigh,
                                                  width: 2,
                                                ),
                                              ),
                                            ),
                                            child: Align(
                                              alignment: AlignmentDirectional
                                                  .centerEnd,
                                              child: SizedBox(
                                                width: _bubbleArrowWidth,
                                                child: PopupMenuButton<int>(
                                                  tooltip:
                                                      context.l10n.pageChannels,
                                                  onSelected: _onTabTap,
                                                  padding: EdgeInsets.zero,
                                                  style: const ButtonStyle(
                                                    backgroundColor:
                                                        WidgetStatePropertyAll(
                                                          Colors.transparent,
                                                        ),
                                                  ),
                                                  popUpAnimationStyle:
                                                      const AnimationStyle(
                                                        duration: Motion.fast,
                                                      ),
                                                  // Opens on the current channel, scrolled to it.
                                                  initialValue:
                                                      _lastReportedIndex,
                                                  // Six rows plus the menu's padding, then it scrolls.
                                                  constraints:
                                                      const BoxConstraints(
                                                        maxHeight:
                                                            6 * _channelRowH +
                                                            16,
                                                      ),
                                                  itemBuilder: (_) => [
                                                    for (
                                                      var i = 0;
                                                      i < tabs.length;
                                                      i++
                                                    )
                                                      PopupMenuItem(
                                                        value: i,
                                                        height: _channelRowH,
                                                        child: Row(
                                                          children: [
                                                            SizedBox(
                                                              width: 32,
                                                              child:
                                                                  i ==
                                                                      _lastReportedIndex
                                                                  ? const Icon(
                                                                      Icons
                                                                          .done,
                                                                      size: 20,
                                                                    )
                                                                  : null,
                                                            ),
                                                            Flexible(
                                                              child: Text(
                                                                tabs[i],
                                                              ),
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                  ],
                                                  child: const Center(
                                                    child: Icon(
                                                      Icons.arrow_drop_down,
                                                      size: 20,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (widget.stripTrailing case final trailing?)
              if (bubbles) ...[
                const SizedBox(width: 6),
                pill(
                  IconButtonTheme(
                    data: IconButtonThemeData(
                      style: IconButton.styleFrom(
                        minimumSize: const Size.square(40),
                        padding: EdgeInsets.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),
                    child: SizedBox(
                      height: TabbedLayout._bubbleH,
                      child: trailing,
                    ),
                  ),
                  key: const ValueKey('strip_bubble_actions'),
                  horizontal: 4,
                ),
              ] else
                trailing,
          ],
        ),
      ),
    );

    // Bubbles float over the pages like the composer island. The pages keep
    // their full height and their own top clearance, so rows scroll beneath
    // the pills instead of sitting under a separate pane.
    final overlayBubbles = bubbles && widget.belowTabBar == null;
    final cardsTop =
        (widget.fullscreen
            ? 0.0
            : widget.showTabBar
            ? 0.0
            : statusBarHeight(context)) +
        kChromeMenuMargin +
        (overlayBubbles && widget.showTabBar
            ? widget.stripTopInset + TabbedLayout.bubbleStripHeight
            : 0);
    final pages = Stack(
      key: widget.pagesKey ?? _pagesKey,
      children: [
        NotificationListener<ScrollMetricsNotification>(
          onNotification: _onPageMetrics,
          child: NotificationListener<ScrollNotification>(
            onNotification: _onPageNotification,
            child: widget.singlePage != null
                ? TickerMode(enabled: true, child: widget.singlePage!)
                : ScrollConfiguration(
                    behavior: _SwipeScrollBehavior().copyWith(
                      dragDevices: {
                        PointerDeviceKind.touch,
                        PointerDeviceKind.mouse,
                        PointerDeviceKind.stylus,
                        PointerDeviceKind.unknown,
                      },
                    ),
                    child: PageView.builder(
                      controller: _pageController,
                      physics: widget.fastSnap
                          ? const _SnapPhysics()
                          : const PageScrollPhysics(),
                      // Keep adjacent pages built so manual swipes stay smooth;
                      // background pages pause through the disabled TickerMode.
                      allowImplicitScrolling: widget.preloadAdjacentPages,
                      itemCount: tabs.length,
                      itemBuilder: (context, i) => TickerMode(
                        enabled: i == _activeIndex,
                        child: _PageWarmup(
                          warm: widget.preloadAdjacentPages,
                          active: i == _activeIndex,
                          moving: _moving,
                          child: widget.pageBuilder(context, i),
                        ),
                      ),
                    ),
                  ),
          ),
        ),
        if (edgeInset.left > 0)
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: edgeInset.left,
            child: const EdgeExclusionZone(),
          ),
        if (edgeInset.right > 0)
          Positioned(
            right: 0,
            top: 0,
            bottom: 0,
            width: edgeInset.right,
            child: const EdgeExclusionZone(),
          ),
        if (widget.fullscreen && widget.fullscreenMenu != null)
          Positioned(
            top: widget.stripTopInset + kChromeMenuMargin,
            right: 16,
            child: FloatingMenuShell(child: widget.fullscreenMenu!),
          ),
        if (widget.pagesOverlay != null)
          AnimatedPositioned(
            duration: Motion.normal,
            curve: Motion.move,
            top: cardsTop - TabbedLayout.cardInset,
            left: 0,
            right: 0,
            bottom: 0,
            // The cards' own scrolling stays inside: ancestors read page
            // scrolls as channel swipes.
            child: NotificationListener<ScrollNotification>(
              onNotification: (_) => true,
              child: Align(
                alignment: Alignment.topCenter,
                child: widget.pagesOverlay,
              ),
            ),
          ),
      ],
    );

    if (overlayBubbles) {
      return Stack(
        children: [
          Positioned.fill(child: pages),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: ValueListenableBuilder<bool>(
              valueListenable: _stripRetracted,
              builder: (context, retracted, _) {
                if (!widget.showTabBar) return const SizedBox.shrink();
                return IgnorePointer(
                  ignoring: retracted,
                  child: AnimatedSlide(
                    offset: retracted ? const Offset(0, -1) : Offset.zero,
                    duration: Motion.normal,
                    curve: Motion.move,
                    child: AnimatedOpacity(
                      opacity: retracted ? 0 : 1,
                      duration: Motion.normal,
                      child: tabStrip,
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      );
    }

    return Column(
      children: [
        AnimatedSize(
          duration: Motion.normal,
          curve: Motion.move,
          child: ValueListenableBuilder<bool>(
            valueListenable: _stripRetracted,
            builder: (context, retracted, _) {
              if (!widget.showTabBar) return const SizedBox.shrink();
              if (bubbles && retracted) {
                return SizedBox(height: widget.stripTopInset);
              }
              return bubbles
                  ? tabStrip
                  : ColoredBox(
                      key: const ValueKey('strip_bar_background'),
                      color:
                          widget.tabBarColor ??
                          theme.colorScheme.surfaceContainer,
                      child: tabStrip,
                    );
            },
          ),
        ),
        if (widget.belowTabBar != null) widget.belowTabBar!,
        Expanded(child: pages),
      ],
    );
  }
}

// Claims horizontal drags in the OS back-gesture strip so the pager never
// starts a channel swipe there. Translucent: taps and vertical scrolls fall
// through, and the callbacks stay empty because winning the arena is enough.
class EdgeExclusionZone extends StatelessWidget {
  const EdgeExclusionZone({super.key});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragStart: (_) {},
      onHorizontalDragUpdate: (_) {},
      onHorizontalDragEnd: (_) {},
    );
  }
}

/// Grows an offscreen page from a small layout to full height over a few
/// frames, so a neighbor mounts without laying out a whole screen at once.
class _PageWarmup extends StatefulWidget {
  const _PageWarmup({
    required this.warm,
    required this.active,
    required this.moving,
    required this.child,
  });

  /// Whether offscreen pages may grow at all.
  final bool warm;
  final bool active;
  final ValueListenable<bool> moving;
  final Widget child;

  @override
  State<_PageWarmup> createState() => _PageWarmupState();
}

class _PageWarmupState extends State<_PageWarmup> {
  static const _steps = [0.15, 0.3, 0.45, 0.6, 0.75, 0.9, 1.0];
  int _step = 0;
  int? _frame;
  bool _everActive = false;

  @override
  void initState() {
    super.initState();
    _everActive = widget.active;
    widget.moving.addListener(_onMoving);
    _schedule();
  }

  @override
  void didUpdateWidget(_PageWarmup old) {
    super.didUpdateWidget(old);
    if (old.moving != widget.moving) {
      old.moving.removeListener(_onMoving);
      widget.moving.addListener(_onMoving);
      _schedule();
    }
    if (old.warm != widget.warm) {
      if (widget.warm) {
        _schedule();
      } else {
        _stop();
      }
    }
    if (widget.active) {
      _everActive = true;
      _stop();
      _step = _steps.length - 1;
    }
  }

  void _onMoving() {
    if (widget.moving.value) {
      _stop();
      if (mounted) setState(() {});
    } else {
      _schedule();
    }
  }

  void _schedule() {
    if (!widget.warm ||
        _everActive ||
        widget.active ||
        widget.moving.value ||
        _step >= _steps.length - 1 ||
        _frame != null) {
      return;
    }
    _frame = SchedulerBinding.instance.scheduleFrameCallback((_) {
      _frame = null;
      if (!mounted || widget.active || _everActive) return;
      setState(() => _step++);
      _schedule();
    });
  }

  void _stop() {
    final frame = _frame;
    if (frame == null) return;
    SchedulerBinding.instance.cancelFrameCallbackWithId(frame);
    _frame = null;
  }

  @override
  void dispose() {
    widget.moving.removeListener(_onMoving);
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final full =
        _everActive || widget.active || widget.moving.value || !widget.warm;
    final step = full ? _steps.length - 1 : _step;
    return LayoutBuilder(
      builder: (context, constraints) => ClipRect(
        child: Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: constraints.maxWidth,
            height: constraints.maxHeight * _steps[step],
            child: widget.child,
          ),
        ),
      ),
    );
  }
}
