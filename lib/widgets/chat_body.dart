import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../composer/composer_bar.dart';
import '../util/insets.dart';
import '../util/prefs.dart';
import 'island_metrics.dart';
import 'island_rings.dart';
import 'design_tokens.dart';
import 'eased_progress.dart';
import 'message_input.dart' show MessageInput;
import 'chat_pages_scope.dart' show ChatPagesScope;

/// Builds the chat content above the composer. [maxHeight] and [keyboardH]
/// feed keyboard decisions only: while the keyboard is up they describe the
/// settled room above the composer, whether it docks or floats, so the
/// decisions never flip mid-animation.
/// [composerH] is the composer's content height, without the safe area.
typedef ChatBodyBuilder =
    Widget Function(
      BuildContext context, {
      required bool hideChromeForKeyboard,
      required double maxWidth,
      required double maxHeight,
      required double keyboardH,
      required double composerH,
    });

/// Builds the emote picker overlay for the computed sheet box height,
/// inset from the stack edges (above the floating island, or into the chat
/// pane).
typedef EmotePickerBuilder =
    Widget Function(
      BuildContext context, {
      required double sheetBoxHeight,
      required EdgeInsets inset,
    });

/// Below this box height the keyboard collapses the top chrome instantly so the
/// chat keeps room. Tuned so portrait phones and roomy tablets keep the bar.
const double kKeyboardChromeCollapseBelowHeight = 300.0;

/// Collapses the top chrome when the keyboard would overflow the chat.
bool collapseChromeForKeyboard({
  required double keyboardH,
  required double maxHeight,
}) => keyboardH > 0 && maxHeight < kKeyboardChromeCollapseBelowHeight;

/// Layout assembly for the chat screen: body stack plus composer.
/// Geometry rides the stock Scaffold resize: a keyboard tick only relayouts,
/// never rebuilds. Decisions read the settled open height so they flip once
/// per gesture, never mid-animation. Content arrives as builders/widgets;
/// this file holds geometry only, no chat logic.
class ChatBody extends StatefulWidget {
  static const double sideActionWidth = 56;

  const ChatBody({
    super.key,
    required this.bodyBuilder,
    required this.threadPanel,
    required this.mentionsPanel,
    required this.modViewPanel,
    required this.emotePickerBuilder,
    required this.autocomplete,
    required this.emoteMaxFraction,
    this.keyboardHidesButtons = false,
    this.islandFlush = false,
    this.classic = false,
    this.busyListenable,
    this.isBusy,
    this.progress,
    this.onKeyboardDismissed,
    this.composer,
    this.bottomBar,
    this.sideAction,
    this.loneAction,
    this.islandFooter,
    this.islandFooterHeightFor,
    this.islandStatus,
    this.notice,
    this.replyHeader,
    this.isInPip = false,
    this.bodyReadsKeyboard = true,
    this.composerInPane = false,
    this.hideFooterOnKeyboard = false,
    this.pagesKey,
  });

  final ChatBodyBuilder bodyBuilder;
  final Widget threadPanel;
  final Widget mentionsPanel;
  final Widget modViewPanel;
  final EmotePickerBuilder emotePickerBuilder;
  final Widget autocomplete;
  final double emoteMaxFraction;
  final Widget? composer;

  /// The chat page stack's key, so chrome there follows the tabs and stream, not the app bar.
  final GlobalKey? pagesKey;

  /// Chrome below the composer (threads, bell, overflow, settings); rides with the
  /// keyboard, or clips away under [keyboardHidesButtons].
  final Widget? bottomBar;

  /// A tall action down the island's right edge, beside field and row; fills its column.
  final Widget? sideAction;

  /// The one action left with no island (view menu); floats at the corner.
  final Widget? loneAction;

  /// A full-width line at the island's foot, under row and side action; hides with the row.
  final Widget? islandFooter;

  /// Status between the field and button row, above the busy line.
  final Widget? islandStatus;

  /// The [islandFooter] height per channel, so each page lays out for its own island before the switch.
  final double Function(String channel)? islandFooterHeightFor;

  /// Hides the button row while the keyboard is up by clipping the island from below as it rises.
  final bool keyboardHidesButtons;

  /// The island runs edge to edge under the nav bar, rounded only on top; takes no hidden row.
  final bool islandFlush;

  /// The field sits edge to edge on the chat background, with no island shell (ComposerStyle.classic).
  final bool classic;

  /// Rings the island with the loading motion while [isBusy]; re-read on [busyListenable]. Null for no ring.
  final Listenable? busyListenable;
  final bool Function()? isBusy;

  /// Upload or reload progress, 0 to 1, on the island or its busy line; null while neither runs.
  final ValueListenable<double?>? progress;

  /// Fired once the keyboard settles closed, so the host can drop input focus.
  final VoidCallback? onKeyboardDismissed;

  /// System PiP mode: only the body builder output renders, so the OS window shows just the video.
  final bool isInPip;

  /// Whether [bodyBuilder] reads maxHeight, keyboardH and composerH; false means gestures never rebuild the body.
  final bool bodyReadsKeyboard;

  /// Docks the composer under the chat pane, so a side-by-side stream keeps full
  /// height; overlays follow it.
  final bool composerInPane;

  /// Drops the status footer on keyboard, so no channel carries a splash-driven offset.
  final bool hideFooterOnKeyboard;

  /// Reply target card floated above the composer. Null when not replying.
  final Widget? replyHeader;

  /// Notice bar floating over the chat above the composer; in the body stack so it
  /// tracks keyboard and composer height by layout.
  final Widget? notice;

  @override
  State<ChatBody> createState() => _ChatBodyState();
}

class _ChatBodyState extends State<ChatBody>
    with WidgetsBindingObserver, TickerProviderStateMixin {
  // Bottom safe area and island clearance (0 to 1); both ease with bars and island,
  // keyboard ticks move them directly.
  late final _bottomPad = _Eased(this, _onEasedTick);
  late final _presence = _Eased(this, _onEasedTick);
  double? _lastViewPadBottom;
  bool? _lastFloating;

  // The island's footprint, published by the body stack's layout.
  final _metrics = IslandMetrics();

  void _onEasedTick() {
    setState(() {});
  }

  // Stack box height with the keyboard closed, learned during layout.
  double? _fullBoxHeight;

  // Whole ChatBody height with the keyboard closed; docking and floating share it,
  // so both layouts read one geometry.
  double? _closedBodyH;

  // Settled composer content height, safe area excluded; build-time size reads throw.
  double _composerH = 56.0;

  /// Whether the edge-to-edge line last showed an upload, so it fades out the way it showed.
  bool _lineShowedUpload = false;

  // Island heights for its own layout: field slot, footer, row under the field
  // (row clip writes, keyboard gate reads).
  final _flowH = _Slot();
  final _statusH = _Slot();
  final _footerH = _Slot();
  final _rowH = _Slot();

  // Keyboard height hiding the row (nav bar plus row); zero when it never hides.
  double _hideSpan = 0;

  // Cached chat body and the inputs it was built from.
  Widget? _body;
  Object? _bodyInputs;
  final _bodyKey = GlobalKey();

  // Keyboard overlap in dp, read from the view directly (the Scaffold strips viewInsets);
  // nothing above ChatBody rebuilds per keyboard tick.
  ui.FlutterView? _boundView;
  ui.FlutterView get _view => _boundView!;
  double _rawH = 0;

  // True from the first keyboard tick until it settles closed; a system-bar change
  // mid-transition snaps the nav pad instead of easing (the Scaffold already moves the body).
  bool _keyboardEngaged = false;

  // Stable identity: metrics compare footerFor by reference, so build closures would republish every frame.
  // ignore: prefer_function_declarations_over_variables
  final double Function(String) _zeroFooter = (_) => 0.0;

  // Keyboard height the decisions read: learned open height first, real once settled, zero when closed.
  double _liftH = 0;

  final _chromeKey = GlobalKey();
  final _composerKey = GlobalKey();
  double _learnedH = 0;
  // A tap after close re-asks before the IME's first tick, so the pending settle must not unfocus.
  bool _retapped = false;
  // Focus holder at close start; a field focused since asked for the keyboard,
  // so that close is no dismiss.
  FocusNode? _focusAtClose;
  // Whether the last tick moved up; only openings learn the real height.
  bool _opening = false;
  double _persistedH = 0;
  Timer? _settleTimer;

  // Keeps a frame requested while the keyboard moves: each inset tick lands inside
  // Android's frame, so requesting only then misses vsync.
  late final _keyboardPump = createTicker((_) {});

  /// The keyboard height in logical pixels.
  double _readRawH() => _view.viewInsets.bottom / _view.devicePixelRatio;

  // Last learned open height, persisted for cold starts and re-learned every session.
  void _loadLearnedHeight() async {
    try {
      final prefs = await Prefs.load();
      final v = prefs.keyboardSettledHeight;
      if (v > 50 && v < 1500 && _learnedH == 0) {
        _learnedH = v;
        _persistedH = v;
      }
    } catch (_) {
      // Prefs unavailable: keep the default height.
    }
  }

  void _saveLearnedHeight(double v) {
    if (v <= 50 || v >= 1500) return;
    if ((v - _persistedH).abs() < 10) return;
    _persistedH = v;
    unawaited(
      Prefs.load()
          .then((prefs) => prefs.setKeyboardSettledHeight(v))
          .catchError((Object _) {}),
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadLearnedHeight();
    // The emote sheet sizes from the island in build.
    _metrics.onSettled = () {
      if (mounted) setState(() {});
    };
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Seeds the keyboard height only when the view binds; re-reading would absorb
    // ticks didChangeMetrics must see.
    final view = View.of(context);
    if (identical(view, _boundView)) return;
    _boundView = view;
    _rawH = _readRawH();
    if (_rawH > 0.5) _keyboardEngaged = true;
    if (_rawH > 0.5 && _liftH == 0) {
      _liftH = _rawH;
      _learnedH = _rawH;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _settleTimer?.cancel();
    _keyboardPump.dispose();
    _bottomPad.dispose();
    _presence.dispose();
    super.dispose();
  }

  @override
  void didChangeMetrics() {
    final raw = _readRawH();
    // Sub-pixel ticks are noise, except crossings into/out of closed (IMEs ease in tiny steps).
    if ((raw - _rawH).abs() < 0.5 && (raw <= 0.5) == (_rawH <= 0.5)) return;
    // The hidden row slides out over the first [_hideSpan]; only those ticks rebuild.
    if ((raw < _rawH ? raw : _rawH) < _hideSpan) setState(() {});
    final wasClosed = _rawH <= 0.5;
    if (raw < _rawH) {
      _focusAtClose ??= FocusManager.instance.primaryFocus;
    } else {
      _focusAtClose = null;
    }
    _opening = raw > _rawH;
    _rawH = raw;
    if (raw > 0.5) _keyboardEngaged = true;
    _settleTimer?.cancel();
    if (!_keyboardPump.isActive) _keyboardPump.start();
    if (raw <= 0.5) {
      _retapped = false;
      if (_liftH != 0) setState(() => _liftH = 0);
    } else if (wasClosed) {
      // Opening commits the learned height at once, so decisions see final geometry from the first tick.
      final target = _learnedH > 0 ? _learnedH : raw;
      if ((_liftH - target).abs() > 0.5) setState(() => _liftH = target);
    }
    // A landed close settles fast for a prompt unfocus, still letting an IME blip reopen first.
    final settle = Duration(milliseconds: raw <= 0.5 ? 40 : 120);
    _settleTimer = Timer(settle, () {
      if (!mounted) return;
      _keyboardPump.stop();
      // Unfocusing mid-animation races the IME, so it waits for the settle; a reopen cancels it.
      if (_rawH <= 0.5) {
        _keyboardEngaged = false;
        final before = _focusAtClose;
        _focusAtClose = null;
        final now = FocusManager.instance.primaryFocus;
        if (!identical(now, before)) {
          // The field's request landed mid-close and the IME dropped it.
          now?.context
              ?.findAncestorStateOfType<EditableTextState>()
              ?.requestKeyboard();
        } else if (!_retapped) {
          widget.onKeyboardDismissed?.call();
        }
        _retapped = false;
        return;
      }
      if (_opening) {
        _learnedH = _rawH;
        _saveLearnedHeight(_rawH);
      }
      if ((_liftH - _rawH).abs() > 0.5) setState(() => _liftH = _rawH);
    });
  }

  /// Room above the composer for keyboard decisions: settled open room while up, [closed] otherwise.
  double _decisionHeight(double closed, double composerH) {
    final full = _closedBodyH;
    if (_liftH <= 0 || full == null) return closed;
    return full - _liftH - composerH;
  }

  // In-pane composer box in the body stack: side insets and top height above the bottom;
  // measured post-layout.
  EdgeInsets _paneInsets = EdgeInsets.zero;

  void _cachePaneInsets() {
    if (!mounted || !widget.composerInPane) return;
    final bar = inputBarKey.currentContext?.findRenderObject();
    final stack = _chromeKey.currentContext?.findRenderObject();
    if (bar is! RenderBox || stack is! RenderBox) return;
    if (!bar.hasSize || !stack.hasSize) return;
    final at = bar.localToGlobal(Offset.zero, ancestor: stack);
    final insets = EdgeInsets.fromLTRB(
      at.dx,
      0,
      stack.size.width - at.dx - bar.size.width,
      stack.size.height - at.dy,
    );
    bool moved(double a, double b) => (a - b).abs() > 0.5;
    if (moved(insets.left, _paneInsets.left) ||
        moved(insets.right, _paneInsets.right) ||
        moved(insets.bottom, _paneInsets.bottom)) {
      setState(() => _paneInsets = insets);
    }
  }

  void _cacheComposerH() {
    if (!mounted || widget.composer == null) return;
    final h = inputBarKey.currentContext?.size?.height;
    if (h == null) return;
    // inputBarKey sits on the padded wrapper: cache content height alone, re-adding safe
    // area live so clearance never lags the keyboard.
    final wrapper = inputBarKey.currentWidget;
    final padBottom = wrapper is Padding
        ? wrapper.padding.resolve(TextDirection.ltr).bottom
        : 0.0;
    final contentH = h - padBottom;
    if ((contentH - _composerH).abs() > 0.5) {
      setState(() => _composerH = contentH);
    }
  }

  @override
  Widget build(BuildContext context) {
    final layout = _layoutFor(context);
    final size = MediaQuery.sizeOf(context);
    final composer = widget.composer;
    // Cache the settled composer height after layout; converges one frame after changes.
    if (composer != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _cacheComposerH();
        _cachePaneInsets();
      });
    }
    // Rebuilt only when inputs change, so keyboard ticks reuse it and skip rebuilding.
    // The body reads content height sans safe area; clearance reaches lists via IslandScope.
    // Bodies ignoring keyboard numbers get constants, keeping the cache intact.
    final keyed = widget.bodyReadsKeyboard && !widget.isInPip;
    final inputs = (
      widget.bodyBuilder,
      widget.isInPip ? false : layout.collapseChrome,
      size.width,
      keyed ? layout.decisionH : 0.0,
      keyed ? layout.keyboardH : 0.0,
      !keyed || composer == null ? 0.0 : _composerH,
    );
    if (inputs != _bodyInputs) {
      _bodyInputs = inputs;
      final (builder, hide, width, height, kb, bodyComposerH) = inputs;
      // Its own context, so MediaQuery reads inside the body stay fresh. The key carries
      // it across the PiP reparent; a remount would strand cached pages on a dead one.
      _body = Builder(
        key: _bodyKey,
        builder: (context) => builder(
          context,
          hideChromeForKeyboard: hide,
          maxWidth: width,
          maxHeight: height,
          keyboardH: kb,
          composerH: bodyComposerH,
        ),
      );
    }
    final body = _body!;
    // Overlays anchor above the island: its laid-out top, or the pane's measured composer box.
    final anchor = layout.pane ? _paneInsets : EdgeInsets.zero;
    final anchorBottom = layout.pane ? _paneInsets.bottom : null;
    final sideGap = layout.pane ? 0.0 : kComposerIslandMargin;
    final reply = _IslandPositioned(
      key: const ValueKey('reply_header'),
      role: _IslandRole.reply,
      left: anchor.left + sideGap - 4,
      right: anchor.right + sideGap - 4,
      bottom: anchorBottom,
      child: widget.replyHeader ?? const SizedBox.shrink(),
    );
    // Autocomplete dropdown above the message input, 60% width like DankChat's popup.
    final anchorW = size.width - anchor.left - anchor.right;
    final autocomplete = _IslandPositioned(
      key: const ValueKey('autocomplete'),
      role: _IslandRole.above,
      left: anchor.left,
      bottom: anchorBottom,
      child: SizedBox(
        width: (anchorW * 0.6).clamp(0.0, 340.0),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: size.height * 0.25),
          child: widget.autocomplete,
        ),
      ),
    );
    // Chat notice over the chat above the composer; an overlay, so showing it never resizes chat.
    final notice = widget.notice == null
        ? null
        : _IslandPositioned(
            key: const ValueKey('chat_notice'),
            role: _IslandRole.above,
            left: anchor.left,
            right: anchor.right,
            bottom: anchorBottom,
            child: widget.notice!,
          );
    // The composer field. One shared inputBarKey keeps the FocusNode alive across paths.
    // The size notifier re-measures inner resizes without a ChatBody rebuild; the slot
    // reports the grow animation to the row clip.
    final flowComposer = _Report(
      slot: _flowH,
      child: AnimatedSize(
        duration: Motion.normal,
        curve: Motion.move,
        alignment: Alignment.bottomCenter,
        child: composer == null
            ? const SizedBox.shrink()
            : Padding(
                key: inputBarKey,
                padding: EdgeInsets.zero,
                child: NotificationListener<SizeChangedLayoutNotification>(
                  onNotification: (_) {
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      _cacheComposerH();
                      _cachePaneInsets();
                    });
                    return true;
                  },
                  child: SizeChangedLayoutNotifier(
                    child: _composerSlot(composer),
                  ),
                ),
              ),
      ),
    );
    // One island: field and button row in one shell; hidden mode shortens it from below
    // as the keyboard rises, reshaping rim and corners instead of cutting off.
    // Variable status lines resize the island and report their height to its layout;
    // they stay in the row so the keyboard retract clips them with the buttons.
    // With the keyboard up it leaves the page clearance, so no channel carries a splash offset.
    final hideFooter = _keyboardEngaged && widget.hideFooterOnKeyboard;
    final status = _Report(
      slot: _statusH,
      child: widget.islandStatus ?? const SizedBox.shrink(),
    );
    final footer = _Report(
      slot: _footerH,
      child: widget.islandFooter ?? const SizedBox.shrink(),
    );
    // Classic draws busy motion inside the field; edge-to-edge keeps the separate line.
    final busyLine = layout.classic ? null : _busyLine(layout);
    final island = _outer(
      layout: layout,
      child: _islandShell(
        layout: layout,
        child: _RowClip(
          keyboard: layout.rowKeyboard,
          flow: _flowH,
          row: _rowH,
          child: Align(
            alignment: Alignment.topCenter,
            heightFactor: 1,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.sideAction == null) ...[
                  flowComposer,
                  status,
                  ?busyLine,
                  ?widget.bottomBar,
                  footer,
                ] else
                  // The side action fills the island's full height so its ink reaches the rim
                  // (no intrinsic pass: the field's LayoutBuilder cannot answer one); the footer
                  // spans full width beneath it.
                  Stack(
                    children: [
                      Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(
                              right: ChatBody.sideActionWidth,
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                flowComposer,
                                status,
                                ?busyLine,
                                ?widget.bottomBar,
                              ],
                            ),
                          ),
                          footer,
                        ],
                      ),
                      Positioned(
                        top: 0,
                        bottom: 0,
                        right: 0,
                        width: ChatBody.sideActionWidth,
                        child: widget.sideAction!,
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    final islandPad = EdgeInsets.fromLTRB(
      kComposerIslandMargin,
      kComposerGap - kOpaqueComposerGap,
      kComposerIslandMargin,
      kComposerIslandMargin + layout.bottomPad,
    );
    // The composer docked under the chat pane.
    final paneSlot = !layout.pane
        ? null
        : Padding(
            padding: islandPad,
            child: _ringed(layout: layout, island: island),
          );
    // Floating island; hidden mode holds it a margin over the keyboard while the row clip shortens it.
    final floatingIsland = !layout.floating
        ? null
        : _IslandPositioned(
            key: const ValueKey('composer_island'),
            role: _IslandRole.island,
            left: layout.flush ? 0 : kComposerIslandMargin,
            right: layout.flush ? 0 : kComposerIslandMargin,
            bottom: layout.islandBottom,
            child: _ringed(layout: layout, island: island),
          );
    final lone = widget.loneAction == null || layout.showIsland || layout.pane
        ? null
        : Positioned(
            right: 8,
            bottom: 8,
            height: 40,
            child: DecoratedBox(
              decoration: ShapeDecoration(
                color: Theme.of(context).colorScheme.surfaceContainerHigh,
                shape: const StadiumBorder(),
              ),
              child: Center(child: widget.loneAction),
            ),
          );
    // Nothing to show: keep the safe area so chat never runs under the nav bar.
    final emptyPad = (widget.isInPip || layout.pane || layout.showIsland)
        ? null
        : Padding(
            padding: EdgeInsets.only(bottom: layout.bottomPad),
            child: const SizedBox.shrink(),
          );
    // No manual lift: the Scaffold shrank the body, so the composer sits above the
    // keyboard with no second animator; the key stays for post-layout measuring.
    final column = Column(
      children: [
        Expanded(
          child: widget.isInPip
              ? body
              : IslandScope(
                  metrics: _metrics,
                  child: RepaintBoundary(
                    key: _chromeKey,
                    child: ColoredBox(
                      color: Theme.of(context).scaffoldBackgroundColor,
                      // Per keyboard tick only this builder reruns; every child but the picker is prebuilt.
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final statusBarH = statusBarHeight(context);
                          if (_rawH <= 0.5) {
                            _fullBoxHeight = constraints.maxHeight;
                          }
                          // The floating island sits inside this box, so sizing measures it as if in flow,
                          // then anchors the picker above the island without moving its top.
                          final inFlowH = layout.floating
                              ? _metrics.height + layout.bottomPad
                              : layout.pane
                              ? _paneInsets.bottom
                              : 0.0;
                          final fullBoxH =
                              (_fullBoxHeight ?? constraints.maxHeight) -
                              statusBarH -
                              inFlowH;
                          // Full-box canvas for the sheet: the Positioned box may run past the shrunk
                          // Stack's top (clipped, harmless) so fractions measure the full box and the sheet
                          // anchors to the bottom above the keyboard.
                          final maxFitBoxH =
                              (constraints.maxHeight - statusBarH - inFlowH) /
                              widget.emoteMaxFraction;
                          final fitH = fullBoxH < maxFitBoxH
                              ? fullBoxH
                              : maxFitBoxH;
                          final sheetBoxHeight = layout.floating
                              ? fitH -
                                    (layout.clearance - inFlowH) /
                                        widget.emoteMaxFraction
                              : fitH;
                          // Tight, so the island lays out at the stack's width before the body does.
                          return SizedBox.fromSize(
                            size: constraints.biggest,
                            child: _IslandStack(
                              metrics: _metrics,
                              presence: layout.presence,
                              // The classic field's label room already counts toward the list's gap.
                              trim: layout.classic ? MessageInput.labelRoom : 0,
                              // Pages add their own channel's footer so a switch moves only the island;
                              // with the keyboard up every page predicts zero.
                              footerFor: hideFooter
                                  ? _zeroFooter
                                  : widget.islandFooterHeightFor,
                              // The footer clips away with the row, so its laid-out height must not reach
                              // page clearance while the keyboard is up.
                              footer: hideFooter || widget.islandFooter == null
                                  ? null
                                  : _footerH,
                              status: hideFooter || widget.islandStatus == null
                                  ? null
                                  : _statusH,
                              children: [
                                ComposerPaneScope(slot: paneSlot, child: body),
                                reply,
                                widget.threadPanel,
                                widget.mentionsPanel,
                                widget.modViewPanel,
                                widget.emotePickerBuilder(
                                  context,
                                  sheetBoxHeight: sheetBoxHeight,
                                  inset: layout.pane
                                      ? _paneInsets
                                      : EdgeInsets.only(
                                          bottom: layout.floating
                                              ? layout.clearance
                                              : 0,
                                        ),
                                ),
                                autocomplete,
                                ?notice,
                                ?floatingIsland,
                                ?lone,
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
        ),
        // Bare safe-area spacer with no island; the island lives above so chat scrolls under it.
        ?emptyPad,
      ],
    );
    // Per keyboard tick this reruns and returns the same prebuilt column.
    return ChatPagesScope(
      pagesKey: widget.pagesKey,
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (_rawH <= 0.5) _closedBodyH = constraints.maxHeight;
          return column;
        },
      ),
    );
  }

  /// Derives this frame's layout decisions once and publishes the state metrics
  /// callbacks read back, so [build] only assembles.
  _Layout _layoutFor(BuildContext context) {
    // Settled decisions read _liftH; the hidden clip reads raw per-frame height to slide under the rising keyboard.
    final keyboardH = _liftH;
    final frameKb = _rawH;
    // Only viewPadding changes mean system bars moved: ease those, follow the keyboard.
    // While a keyboard transition flies, snap instead: the Scaffold already moves the body.
    final viewPadBottom = MediaQuery.viewPaddingOf(context).bottom;
    final barsMoved =
        !_keyboardEngaged &&
        _lastViewPadBottom != null &&
        viewPadBottom != _lastViewPadBottom;
    _lastViewPadBottom = viewPadBottom;
    final bottomPad = _bottomPad.resolve(
      MediaQuery.paddingOf(context).bottom,
      animate: barsMoved,
    );
    final composer = widget.composer;
    final decisionH = _decisionHeight(
      _fullBoxHeight ?? MediaQuery.sizeOf(context).height,
      composer == null ? 0 : _composerH,
    );
    final collapseChrome = collapseChromeForKeyboard(
      keyboardH: keyboardH,
      maxHeight: decisionH,
    );
    // The pane docks the composer inside the chat pane; the island covers full-width paths.
    final pane = widget.composerInPane && composer != null && !widget.isInPip;
    // The bottom bar owns the safe area when present and the island pays it outside its shell, so the composer never pays twice.
    final hasBar = widget.bottomBar != null && !widget.isInPip;
    // Hidden-by-keyboard applies to the full-width island and edge-to-edge bar.
    final classic = widget.classic && !pane && !widget.isInPip;
    final flush = (widget.islandFlush || classic) && !pane && !widget.isInPip;
    final hidden = widget.keyboardHidesButtons && !pane && !widget.isInPip;
    final showIsland = !widget.isInPip && !pane && (composer != null || hasBar);
    // The island floats over the chat in every style, so rows scroll behind it.
    final floating = showIsland;
    // Hidden mode pins the island a margin above the nav bar while the row clip hides
    // the row from below as the keyboard rises; then the field rides too. Offsets are
    // from the body's bottom, and the nav bar height comes from the view.
    final view = View.of(context);
    final navPad = frameKb > 0.5
        ? view.viewPadding.bottom / view.devicePixelRatio
        : bottomPad;
    final islandBottom = _resolveIslandBottom(
      flush: flush,
      hidden: hidden,
      navPad: navPad,
      frameKb: frameKb,
      bottomPad: bottomPad,
    );
    _hideSpan = hidden && floating ? navPad + _rowH.value : 0;
    // Rows under the island ease with its space; composer growth and keyboard ticks move directly.
    final floatingFlipped = _lastFloating != null && floating != _lastFloating;
    _lastFloating = floating;
    final presence = _presence.resolve(
      floating ? 1.0 : 0.0,
      animate: floatingFlipped,
    );
    return _Layout(
      keyboardH: keyboardH,
      bottomPad: bottomPad,
      decisionH: decisionH,
      collapseChrome: collapseChrome,
      pane: pane,
      classic: classic,
      flush: flush,
      showIsland: showIsland,
      floating: floating,
      islandBottom: islandBottom,
      presence: presence,
      // The last layout's footprint; build-time sizers and island children read it live.
      clearance: _metrics.top,
      rowKeyboard: hidden ? frameKb - navPad : 0.0,
      radius: _islandRadius(classic: classic, flush: flush),
    );
  }

  /// The island's bottom offset from the body's bottom.
  double _resolveIslandBottom({
    required bool flush,
    required bool hidden,
    required double navPad,
    required double frameKb,
    required double bottomPad,
  }) {
    if (flush) return 0.0;
    if (hidden) {
      // A margin over the nav bar: padding shrinks under the keyboard, the nav bar does not.
      return kComposerIslandMargin + (navPad - frameKb).clamp(0.0, navPad);
    }
    return kComposerIslandMargin + bottomPad;
  }

  /// Edge to edge rounds only the top corners; classic is square, floating rounds all four.
  BorderRadius _islandRadius({required bool classic, required bool flush}) {
    const corner = Radius.circular(kComposerIslandRadius);
    if (classic) return BorderRadius.zero;
    if (flush) return const BorderRadius.vertical(top: corner);
    return const BorderRadius.all(corner);
  }

  /// The composer, keyed so the field moves intact between docked and floating paths
  /// (a rebuild closes the input connection and iOS drops the keyboard).
  Widget _composerSlot(Widget? field) {
    if (field == null) return const SizedBox.shrink();
    return KeyedSubtree(
      key: _composerKey,
      child: Listener(onPointerDown: (_) => _retapped = true, child: field),
    );
  }

  /// Focus glow paints the fill one tone above the chat plane; this clear Material only clips and carries ink.
  Widget _islandShell({required _Layout layout, required Widget child}) {
    // Flush, the island pays the nav bar inside its own fill.
    final body = layout.flush
        ? Padding(
            padding: EdgeInsets.only(bottom: layout.bottomPad),
            child: child,
          )
        : child;
    return Material(
      type: MaterialType.transparency,
      borderRadius: layout.radius,
      clipBehavior: Clip.antiAlias,
      child: body,
    );
  }

  /// A floating island runs loading around its outline; edge to edge uses a line between field and row.
  Widget _ringed({required _Layout layout, required Widget island}) {
    if (layout.flush || layout.classic) return island;
    final busyListenable = widget.busyListenable;
    final isBusy = widget.isBusy;
    final progress = widget.progress;
    final busy = busyListenable == null || isBusy == null
        ? island
        : IslandBusyRing(
            listenable: busyListenable,
            busy: isBusy,
            child: island,
          );
    if (progress == null) return busy;
    // A run with a share traces the outline itself; busy motion steps aside until it settles.
    return ValueListenableBuilder<double?>(
      valueListenable: progress,
      builder: (context, value, _) => IslandProgressRing(
        progress: progress,
        child: value == null ? busy : island,
      ),
    );
  }

  /// Classic is the outlined field on the chat background; its own outline shows focus.
  Widget _outer({required _Layout layout, required Widget child}) {
    if (layout.classic) {
      // The floated label's room is not composer surface: chat shows behind it, so the
      // last rows reach the outline and the label sits over them.
      return Stack(
        children: [
          Positioned.fill(
            top: MessageInput.labelRoom,
            child: ColoredBox(color: Theme.of(context).scaffoldBackgroundColor),
          ),
          child,
        ],
      );
    }
    return ComposerFocusGlow(
      shape: RoundedRectangleBorder(borderRadius: layout.radius),
      surface: Theme.of(context).colorScheme.surfaceContainer,
      child: child,
    );
  }

  /// Edge to edge, one line carries both: upload progress while running, busy motion
  /// otherwise; floating rings its outline instead, classic shades the field.
  Widget? _busyLine(_Layout layout) {
    if (!layout.flush && !layout.classic) return null;
    final busyListenable = widget.busyListenable;
    final isBusy = widget.isBusy;
    final showsBusy = busyListenable != null && isBusy != null;
    final lineUpload = layout.classic ? null : widget.progress;
    if (!showsBusy && lineUpload == null) return null;
    if (busyListenable == null) return _busyLineBody(lineUpload, isBusy);
    return ListenableBuilder(
      listenable: busyListenable,
      builder: (_, _) => _busyLineBody(lineUpload, isBusy),
    );
  }

  /// What the busy line draws, re-read every busy tick so line and ring agree.
  Widget _busyLineBody(
    ValueListenable<double?>? lineUpload,
    bool Function()? isBusy,
  ) {
    final joining = isBusy?.call() ?? false;
    Widget line(double? value, bool shown) => AnimatedSize(
      duration: Motion.normal,
      curve: Motion.move,
      alignment: Alignment.bottomCenter,
      child: SizedBox(
        height: shown ? 2 : 0,
        child: AnimatedOpacity(
          opacity: shown ? 1 : 0,
          duration: Motion.normal,
          child: TickerMode(
            enabled: shown,
            child: LinearProgressIndicator(
              value: value,
              minHeight: 2,
              backgroundColor: Colors.transparent,
            ),
          ),
        ),
      ),
    );
    if (lineUpload == null) return line(null, joining);
    return EasedProgress(
      progress: lineUpload,
      builder: (_, sent, uploading) {
        if (uploading) {
          _lineShowedUpload = true;
        } else if (joining) {
          _lineShowedUpload = false;
        }
        // A finished upload fades out full, not as the busy motion.
        final showsUpload = uploading || (!joining && _lineShowedUpload);
        return line(showsUpload ? sent : null, uploading || joining);
      },
    );
  }
}

/// One frame's layout decisions, derived once so the assembly reads names
/// instead of re-deriving geometry per widget.
class _Layout {
  const _Layout({
    required this.keyboardH,
    required this.bottomPad,
    required this.decisionH,
    required this.collapseChrome,
    required this.pane,
    required this.classic,
    required this.flush,
    required this.showIsland,
    required this.floating,
    required this.islandBottom,
    required this.presence,
    required this.clearance,
    required this.rowKeyboard,
    required this.radius,
  });

  /// Settled keyboard height: the learned open height while it is up.
  final double keyboardH;

  /// The bottom safe area, eased when the system bars move.
  final double bottomPad;

  /// Room above the composer the keyboard decisions read.
  final double decisionH;

  /// Whether the app bar and channel tabs collapse for the keyboard.
  final bool collapseChrome;

  /// Whether the composer docks inside the chat pane.
  final bool pane;

  /// Whether the field sits on the chat's own background, with no shell.
  final bool classic;

  /// Whether the island runs edge to edge and under the nav bar.
  final bool flush;

  /// Whether anything (island, bar or lone action) shows at the bottom.
  final bool showIsland;

  /// Whether the island floats over the chat.
  final bool floating;

  /// The island's bottom offset from the body's bottom.
  final double islandBottom;

  /// How much of the island's footprint the lists clear.
  final double presence;

  /// The island footprint the last layout published.
  final double clearance;

  /// How far the keyboard has risen past the hidden row.
  final double rowKeyboard;

  /// The island's corner radius.
  final BorderRadius radius;
}

/// A number easing to a new target over 220ms, or snapping when told to; [onTick]
/// rebuilds while it runs.
class _Eased {
  _Eased(TickerProvider vsync, VoidCallback onTick)
    : _ctrl = AnimationController(vsync: vsync, duration: Motion.normal)
        ..addListener(onTick);

  final AnimationController _ctrl;
  bool _seeded = false;
  double _from = 0;
  double _to = 0;

  /// The controller starts after the frame (starting notifies, which would rebuild mid-build).
  bool _startPending = false;

  double get value {
    if (_startPending) return _from;
    if (!_ctrl.isAnimating) return _to;
    return ui.lerpDouble(_from, _to, Motion.move.transform(_ctrl.value))!;
  }

  double resolve(double target, {required bool animate}) {
    if (!_seeded) {
      _seeded = true;
      _to = target;
    }
    if (target == _to) return value;
    if (animate) {
      _from = value;
      _to = target;
      if (!_startPending) {
        _startPending = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!_startPending) return;
          _startPending = false;
          _ctrl.forward(from: 0);
        });
      }
    } else {
      _startPending = false;
      _ctrl.stop();
      _to = target;
    }
    return value;
  }

  void dispose() {
    _startPending = false;
    _ctrl.dispose();
  }
}

/// Carries the docked composer from [ChatBody] down to the chat pane.
class ComposerPaneScope extends InheritedWidget {
  const ComposerPaneScope({
    super.key,
    required this.slot,
    required super.child,
  });

  final Widget? slot;

  @override
  bool updateShouldNotify(ComposerPaneScope oldWidget) =>
      slot != oldWidget.slot;
}

/// Where a side pane shows the docked composer; only this rebuilds with it, not the pane.
class ComposerPaneSlot extends StatelessWidget {
  const ComposerPaneSlot({super.key});

  @override
  Widget build(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ComposerPaneScope>()?.slot ??
      const SizedBox.shrink();
}

/// A laid-out height one island part reports for another in the same layout.
class _Slot {
  double value = 0;
}

/// Writes its child's laid-out height to [slot].
class _Report extends SingleChildRenderObjectWidget {
  const _Report({required this.slot, super.child});

  final _Slot slot;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderReport(slot);

  @override
  void updateRenderObject(BuildContext context, _RenderReport r) =>
      r.slot = slot;
}

class _RenderReport extends RenderProxyBox {
  _RenderReport(this.slot);

  _Slot slot;

  @override
  void performLayout() {
    super.performLayout();
    slot.value = size.height;
  }
}

/// Hides the island's row from below by [keyboard], up to the whole row, and writes
/// its height to [row].
class _RowClip extends SingleChildRenderObjectWidget {
  const _RowClip({
    required this.keyboard,
    required this.flow,
    required this.row,
    super.child,
  });

  final double keyboard;
  final _Slot flow;
  final _Slot row;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderRowClip(keyboard, flow, row);

  @override
  void updateRenderObject(BuildContext context, _RenderRowClip r) {
    r
      ..keyboard = keyboard
      ..flow = flow
      ..row = row;
  }
}

class _RenderRowClip extends RenderProxyBox {
  _RenderRowClip(this._keyboard, this.flow, this.row);

  _Slot flow;
  _Slot row;
  double _clip = 0;

  double _keyboard;
  set keyboard(double value) {
    if (value == _keyboard) return;
    _keyboard = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    final child = this.child!;
    child.layout(constraints, parentUsesSize: true);
    final h = child.size.height;
    row.value = (h - flow.value).clamp(0.0, h);
    _clip = _keyboard.clamp(0.0, row.value);
    size = constraints.constrain(Size(child.size.width, h - _clip));
  }

  final _clipLayer = LayerHandle<ClipRectLayer>();

  @override
  void paint(PaintingContext context, Offset offset) {
    if (_clip <= 0) {
      _clipLayer.layer = null;
      super.paint(context, offset);
      return;
    }
    _clipLayer.layer = context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      super.paint,
      oldLayer: _clipLayer.layer,
    );
  }

  @override
  void dispose() {
    _clipLayer.layer = null;
    super.dispose();
  }
}

/// What a child of [_IslandStack] is to the island.
enum _IslandRole { island, reply, above }

class _IslandStackParentData extends StackParentData {
  _IslandRole? role;

  /// A fixed bottom for an overlay, or null to sit on the island's top.
  double? anchor;
}

/// Places an [_IslandStack] child by [role]: the island at [bottom], overlays on
/// its top unless [bottom] pins them.
class _IslandPositioned extends ParentDataWidget<_IslandStackParentData> {
  const _IslandPositioned({
    super.key,
    required this.role,
    this.left,
    this.right,
    this.bottom,
    required super.child,
  });

  final _IslandRole role;
  final double? left;
  final double? right;
  final double? bottom;

  @override
  void applyParentData(RenderObject renderObject) {
    final data = renderObject.parentData! as _IslandStackParentData;
    if (data.role == role &&
        data.left == left &&
        data.right == right &&
        data.anchor == bottom) {
      return;
    }
    data
      ..role = role
      ..left = left
      ..right = right
      ..anchor = bottom
      ..bottom = bottom ?? 0;
    renderObject.parent?.markNeedsLayout();
  }

  @override
  Type get debugTypicalAncestorWidgetClass => _IslandStack;
}

/// The body stack: lays out island and reply header first, publishes the footprint
/// to [metrics], then lays out the body whose lists read it in their layout.
class _IslandStack extends Stack {
  const _IslandStack({
    required this.metrics,
    required this.presence,
    required this.trim,
    required this.footerFor,
    required this.footer,
    required this.status,
    super.children,
  }) : super(clipBehavior: Clip.hardEdge);

  final IslandMetrics metrics;

  /// How much of the island's footprint the lists clear, eased as it comes and goes.
  final double presence;
  final double trim;
  final double Function(String channel)? footerFor;

  /// The island footer's laid-out height, or null without a footer.
  final _Slot? footer;

  /// The status line between the field and row, or null without one.
  final _Slot? status;

  @override
  RenderStack createRenderObject(BuildContext context) => _RenderIslandStack(
    presence,
    trim,
    footerFor,
    metrics: metrics,
    footer: footer,
    status: status,
    textDirection: Directionality.of(context),
    clipBehavior: clipBehavior,
  );

  @override
  void updateRenderObject(BuildContext context, RenderStack renderObject) {
    super.updateRenderObject(context, renderObject);
    (renderObject as _RenderIslandStack)
      ..metrics = metrics
      ..presence = presence
      ..trim = trim
      ..footerFor = footerFor
      ..footer = footer
      ..status = status;
  }
}

class _RenderIslandStack extends RenderStack {
  _RenderIslandStack(
    this._presence,
    this._trim,
    this._footerFor, {
    required this.metrics,
    required this.footer,
    required this.status,
    super.textDirection,
    super.clipBehavior,
  });

  IslandMetrics metrics;
  _Slot? footer;
  _Slot? status;

  // The last island top, which the lists ease away from once it is gone.
  double _lastTop = 0;

  double _presence;
  set presence(double value) {
    if (value == _presence) return;
    _presence = value;
    markNeedsLayout();
  }

  double _trim;
  set trim(double value) {
    if (value == _trim) return;
    _trim = value;
    markNeedsLayout();
  }

  double Function(String channel)? _footerFor;
  set footerFor(double Function(String channel)? value) {
    if (value == _footerFor) return;
    _footerFor = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _IslandStackParentData) {
      child.parentData = _IslandStackParentData();
    }
  }

  @override
  void performLayout() {
    final box = constraints.biggest;
    final align = alignment.resolve(textDirection);
    double? islandH;
    double? islandTop;
    var extra = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      final data = child.parentData! as _IslandStackParentData;
      switch (data.role) {
        case _IslandRole.island:
          RenderStack.layoutPositionedChild(child, data, box, align);
          islandH = child.size.height;
          islandTop = (data.anchor ?? 0) + islandH;
        case _IslandRole.reply:
          RenderStack.layoutPositionedChild(child, data, box, align);
          extra = child.size.height;
        case _IslandRole.above || null:
          break;
      }
    }
    if (islandTop != null) _lastTop = islandTop;
    final top = _lastTop * _presence;
    invokeLayoutCallback<BoxConstraints>(
      (_) => metrics.publish(
        top: top,
        height: islandH ?? 0,
        footer: islandH == null
            ? 0
            : (footer?.value ?? 0) + (status?.value ?? 0),
        extra: extra,
        trim: _trim,
        footerFor: _footerFor,
      ),
    );
    for (var child = firstChild; child != null; child = childAfter(child)) {
      final data = child.parentData! as _IslandStackParentData;
      if (data.role == _IslandRole.reply || data.role == _IslandRole.above) {
        data.bottom = data.anchor ?? top;
      }
    }
    super.performLayout();
  }
}
