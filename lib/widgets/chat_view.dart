import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart'
    show PointerScrollEvent, PointerSignalEvent;
import 'package:flutter/material.dart';
import '../l10n/l10n.dart';
import 'package:flutter/rendering.dart';
import '../chat/channel/messages.dart';
import '../models/twitch_message.dart';
import 'chat_list.dart';
import 'chat_rows.dart';
import 'island_metrics.dart';
import 'row_gate.dart';
import 'seven_tv_paint_service.dart';
import '../util/timestamp_formatter.dart';
import '../widgets/chat_message_tile.dart';
import '../widgets/message_builder.dart';
import '../services/link_whitelist.dart';

class ChatView extends StatefulWidget {
  // Per-channel cache bound; high enough to survive message insertions.
  static const int _maxCachedTiles = 300;

  /// Global counter for checkered mode: stripes alternate and stay glued to messages.
  static int _checkerSeq = 0;

  final String channel;

  /// PageStorage slot for the reading position. Defaults to [channel]'s page.
  final String? storageId;

  /// Whether this is [channel]'s page, clearing its island not the one on screen.
  final bool channelPage;
  final List<TwitchMessage> messages;

  /// Per-channel tile cache. Null builds fresh per tick (panels).
  final Map<String, Map<String?, Widget>>? tileCache;
  final ValueNotifier<bool> atBottomNotifier;
  final ValueNotifier<int> messageNotifier;
  final ScrollController scrollController;
  final MessageBuilder messageBuilder;

  /// Opens the user profile sheet from the row's live context.
  final void Function(
    BuildContext context,
    String login,
    String? userId, {
    String? displayName,
  })
  onShowUserProfile;

  /// Null disables the long-press message menu.
  final void Function(BuildContext context, TwitchMessage)? onShowMessageMenu;

  /// Null disables copy-on-double-tap for chat messages.
  final void Function(TwitchMessage)? onCopyMessage;

  /// Puts a name mention into the composer. Null falls back to copying.
  final void Function(String mention)? onInsertMention;

  /// Notified on scroll-state flips (main chat unread/jump bookkeeping).
  final void Function(String)? onScrollActivity;
  final TwitchMessage? Function(TwitchMessage)? onFindThreadRoot;
  final void Function(TwitchMessage)? onShowThreadView;

  /// Off when thread callbacks are absent or every row is already a reply.
  final bool showReplyIndicators;
  final String? emptyText;
  final ScrollPhysics? physics;

  /// Clearance above the oldest row, below a floating header.
  final double topPadding;

  /// Whether this list clears the floating composer island; split panes off it turn this off.
  final bool clearsIsland;

  /// Off in the mentions tab so deleted rows stay readable.
  final bool fadeDeleted;

  /// Prefixes rows with their source channel (mentions inbox).
  final bool showChannel;

  /// True keeps the list alive when it scrolls out of a pager; channel pages pass false
  /// so background channels unmount, restoring offset through PageStorage.
  final bool keepAlive;

  /// Holds the reading position when rows arrive while scrolled up; off for filtered views (search).
  final bool keepPosition;

  /// Hero tag for the scroll-down FAB. Defaults to [channel]-keyed.
  final String? scrollFabHeroTag;
  final bool showTimestamp;
  final String timestampFormat;
  final double chatFontScale;
  final bool checkeredMessages;
  final double highlightOpacity;
  final bool lineSeparator;
  final String sharedChatMode;
  final SevenTvPaintService? paintService;
  final ScrollViewKeyboardDismissBehavior keyboardDismissBehavior;

  /// Emote catalog version; each bump clears baked tokens of partial rows so they parse
  /// against the fuller catalog. Null skips it.
  final ValueListenable<int>? emotesVersion;

  /// Link whitelist for system-message parser. Null = use messageBuilder's.
  final LinkWhitelist? linkWhitelist;

  /// Null = no dimming; true fades the row (search dim mode).
  final bool Function(TwitchMessage)? isDimmed;

  /// Rows the chat filter hides draw as nothing.
  final bool Function(TwitchMessage)? hides;

  /// Pulses the row at [FlashRequest.time] after a jump.
  final ValueListenable<FlashRequest?>? flashRequest;

  const ChatView({
    super.key,
    required this.channel,
    this.channelPage = false,
    this.storageId,
    required this.messages,
    this.tileCache,
    required this.atBottomNotifier,
    required this.messageNotifier,
    required this.scrollController,
    required this.messageBuilder,
    required this.onShowUserProfile,
    this.onShowMessageMenu,
    this.onCopyMessage,
    this.onInsertMention,
    this.onScrollActivity,
    this.onFindThreadRoot,
    this.onShowThreadView,
    this.showReplyIndicators = true,
    this.emptyText,
    this.physics,
    this.topPadding = 0,
    this.clearsIsland = true,
    this.fadeDeleted = true,
    this.showChannel = false,
    this.keepAlive = true,
    this.keepPosition = true,
    this.scrollFabHeroTag,
    this.showTimestamp = true,
    this.timestampFormat = kDefaultTimestampFormat,
    this.chatFontScale = 1.0,
    this.checkeredMessages = false,
    this.highlightOpacity = 0.6,
    this.lineSeparator = false,
    this.sharedChatMode = 'spotlight',
    this.paintService,
    this.emotesVersion,
    this.keyboardDismissBehavior = ScrollViewKeyboardDismissBehavior.manual,
    this.linkWhitelist,
    this.isDimmed,
    this.hides,
    this.flashRequest,
  });

  @override
  State<ChatView> createState() => _ChatViewState();
}

/// Reading position held while scrolled away from the newest row; the physics calls
/// [resolve] during layout, so the correction lands in the same frame as the content change.
class _ChatHold {
  bool paused = false;

  /// True from a content build until the correction layout consumes it.
  bool pending = false;

  String? anchorId;

  /// The anchor's content-space layout offset at the last settled layout; dropped when rows change off-hold.
  double anchorOffset = 0;

  List<TwitchMessage>? msgs;

  /// New pixels that keep the anchor on screen, or null to leave it alone.
  double? Function(ScrollMetrics) resolve = (_) => null;
}

class _ChatViewState extends State<ChatView>
    with AutomaticKeepAliveClientMixin {
  /// Pixels from the newest row above which the reader counts as scrolled up.
  static const double _followEps = 0.5;

  @override
  bool get wantKeepAlive => widget.keepAlive;
  double _cachedSystemScale = 1.0;
  int _lastMsgLen = -1;
  Map<String, int> _idToIndex = {};

  /// The end rows of the last index build, held by identity so a shifted buffer costs no key strings.
  TwitchMessage? _endsFirst;
  TwitchMessage? _endsLast;

  // The sliver's materialized range at the last build start, plus the range being filled;
  // [_findChildIndex] gates moves on the former, falling back to the latter pre-layout.
  int? _prevBuiltMin;
  int? _prevBuiltMax;
  int? _builtMin;
  int? _builtMax;

  // Rows the current build renders, and slots already handed out, so two elements never share one.
  List<TwitchMessage> _listMsgs = const [];
  final Set<int> _claimedSlots = {};

  /// Live row gates, re-checked against the viewport after each layout.
  final Set<RowGateState> _gates = {};
  bool _gateSyncScheduled = false;

  // Metrics of the last gate sync; a repeat for the same layout skips the second pass.
  double? _lastGateExtentBefore;
  double? _lastGateExtentInside;
  double? _lastGateExtentAfter;
  AxisDirection? _lastGateAxis;

  // Hold state shared with the physics; the physics corrects during layout so a prepended row never flashes misplaced.
  final _ChatHold _hold = _ChatHold();
  bool _refreshScheduled = false;


  // Follow intent, separate from raw offset: only a user drag or wheel leaves follow,
  // so far-jump transients never re-arm the hold.
  bool _follow = true;

  // True while a wheel or trackpad scroll applies; it carries no drag details.
  bool _pointerScroll = false;

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    _pointerScroll = true;
    // The list applies the scroll before this event's task ends.
    scheduleMicrotask(() => _pointerScroll = false);
  }

  bool _followSnapScheduled = false;
  int _followSnapTries = 0;

  // Bumped by a far jump to the newest row to mount a fresh list.
  int _listGen = 0;

  /// The channel whose island this list clears ahead of a switch ([IslandMetrics.clearance]).
  String? get _islandPage => widget.channelPage ? widget.channel : null;

  @override
  void initState() {
    super.initState();
    _hold.resolve = _resolveCorrection;
    widget.emotesVersion?.addListener(_onEmotesVersion);
    // A pane can mount scrolled up; adopt its last at-bottom state so the first arrival does not snap newest.
    _follow = widget.atBottomNotifier.value;
  }

  @override
  void dispose() {
    widget.emotesVersion?.removeListener(_onEmotesVersion);
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant ChatView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.emotesVersion != oldWidget.emotesVersion) {
      oldWidget.emotesVersion?.removeListener(_onEmotesVersion);
      widget.emotesVersion?.addListener(_onEmotesVersion);
      setState(() {});
    }
    if (widget.chatFontScale != oldWidget.chatFontScale) {
      setState(() {});
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final newScale = MediaQuery.textScalerOf(context).scale(1.0);
    if (newScale != _cachedSystemScale) {
      _cachedSystemScale = newScale;
      // Pixel-sized tiles would otherwise survive the scale change.
      widget.tileCache?.clear();
    }
  }

  /// Token healing is the kernel's: catalog commits run the restamp verbs, rebuilding this
  /// list and dropping healed tiles. This only rebuilds, never mutating rows here.
  void _onEmotesVersion() {
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final surface = Theme.of(context).scaffoldBackgroundColor;
    final s = widget.chatFontScale * _cachedSystemScale;
    return NotificationListener<ScrollMetricsNotification>(
      // A viewport resize (keyboard) moves rows without a scroll or build; it arrives post-frame,
      // so sync now: a deferred sync could wait for a frame that never comes.
      onNotification: (notification) {
        // A scheduled post-frame sync already covers this layout; a repeat for the same metrics is a no-op.
        final m = notification.metrics;
        if (m.extentBefore != _lastGateExtentBefore ||
            m.extentInside != _lastGateExtentInside ||
            m.extentAfter != _lastGateExtentAfter ||
            m.axisDirection != _lastGateAxis) {
          _syncRowGates();
        }
        return false;
      },
      child: ScrollbarTheme(
        data: const ScrollbarThemeData(thickness: WidgetStatePropertyAll(0)),
        child: ValueListenableBuilder<int>(
          valueListenable: widget.messageNotifier,
          builder: (_, _, _) {
            final msgs = widget.messages;
            _syncHold(msgs);
            return _buildList(context, msgs, surface, s);
          },
        ),
      ),
    );
  }

  bool _onScrollNotification(ScrollNotification notification) {
    _scheduleGateSync();
    if (notification is ScrollStartNotification) {
      if (notification.dragDetails != null || _pointerScroll) {
        _follow = false;
      }
      _applyScrollState(notification.metrics);
    } else if (notification is ScrollUpdateNotification) {
      if (notification.dragDetails != null || _pointerScroll) {
        _follow = false;
      }
      _applyScrollState(notification.metrics);
    } else if (notification is ScrollEndNotification) {
      if (notification.metrics.pixels <= _followEps) _follow = true;
      _applyScrollState(notification.metrics);
    }
    return false;
  }

  Widget _buildList(
    BuildContext context,
    List<TwitchMessage> msgs,
    Color surface,
    double s,
  ) {
    _beginBuiltRange();
    final empty = msgs.isEmpty;
    // The newest rows rest above the island; the spacer sizes in layout.
    final bottom = SliverToBoxAdapter(
      child: widget.clearsIsland
          ? IslandSpacer(page: _islandPage, chat: !empty)
          : const SizedBox(height: kComposerGap),
    );
    // Reversed: the last sliver tops the list under the floating bubbles; only the oldest row clears them.
    final top = SliverToBoxAdapter(child: SizedBox(height: widget.topPadding));
    if (!empty) {
      final cache = widget.tileCache?.putIfAbsent(
        widget.channel,
        () => <String?, Widget>{},
      );
      _refreshIndexMap(msgs, cache);
      _listMsgs = msgs;
      final list = _shell(
        // PageStorage key restores the offset after the channel page unmounts; kept-alive lists need no key.
        key: widget.keepAlive
            ? ValueKey<String>(widget.channel)
            : PageStorageKey<String>(
                '${widget.storageId ?? widget.channel}:chat',
              ),
        semanticChildCount: msgs.length,
        slivers: [
          bottom,
          SliverList(
            delegate: SliverChildBuilderDelegate(
              (ctx, i) {
                _noteBuiltIndex(i);
                _scheduleGateSync();
                return RowGate(
                  key: _messageKey(msgs[i]),
                  gates: _gates,
                  child: _buildTile(
                    msgs,
                    cache,
                    _idToIndex,
                    i,
                    surface,
                    s,
                    ctx,
                    widget.checkeredMessages,
                  ),
                );
              },
              childCount: msgs.length,
              findChildIndexCallback: _findChildIndex,
              addAutomaticKeepAlives: false,
              addRepaintBoundaries: false,
            ),
          ),
          if (widget.topPadding > 0) top,
        ],
      );
      return KeyedSubtree(key: ValueKey<int>(_listGen), child: list);
    }
    // Distinct key from the content list, so swapping item sets cannot graft a stale row onto empty state.
    final emptyMsg = TwitchMessage(
      login: '',
      text: widget.emptyText ?? context.l10n.noMessagesYet,
      isSystem: true,
      channel: widget.channel,
    );
    _refreshIndexMap(const [], null);
    return _shell(
      key: ValueKey<String>('${widget.channel}:empty'),
      slivers: [
        bottom,
        SliverToBoxAdapter(
          child: Builder(
            builder: (ctx) => _buildTile(
              [emptyMsg],
              null,
              const {},
              0,
              surface,
              s,
              ctx,
              widget.checkeredMessages,
            ),
          ),
        ),
        if (widget.topPadding > 0) top,
      ],
    );
  }

  /// The shared scroll surface for row list and empty state: same controller, physics,
  /// reporting and FAB chrome; only key, slivers and semantics count differ.
  ChatListShell _shell({
    required List<Widget> slivers,
    required Key key,
    int? semanticChildCount,
  }) {
    return ChatListShell(
      scrollViewKey: key,
      controller: widget.scrollController,
      physics: widget.physics,
      resolve: (m, _) => _hold.resolve(m),
      onScrollNotification: _onScrollNotification,
      onPointerSignal: _onPointerSignal,
      atBottom: widget.atBottomNotifier,
      onJumpToBottom: _jumpToBottom,
      heroTag: widget.scrollFabHeroTag ?? 'scroll_down_${widget.channel}',
      islandPage: widget.clearsIsland ? _islandPage : null,
      clearsIsland: widget.clearsIsland,
      semanticChildCount: semanticChildCount,
      keyboardDismissBehavior: widget.keyboardDismissBehavior,
      slivers: slivers,
    );
  }

  /// Jumps to the newest row. Follow is claimed before the jump so a transient offset cannot
  /// re-arm the hold, and re-asserted after so the list settles on the newest row.
  void _jumpToBottom() {
    _follow = true;
    _followSnapTries = 0;
    final pos = _position;
    if (pos != null && pos.hasPixels) {
      if (pos.pixels > pos.viewportDimension * 4) {
        // jumpTo lays out every row between here and the newest in one frame, so a fresh list starts at the newest.
        final storage = pos.context.storageContext;
        PageStorage.maybeOf(storage)?.writeState(storage, 0.0);
        setState(() => _listGen++);
      } else {
        pos.jumpTo(0);
      }
    }
    widget.atBottomNotifier.value = true;
    widget.onScrollActivity?.call(widget.channel);
    _scheduleFollowSnap();
  }

  /// Rebuilds the live-id to index map for evicting rows that left the buffer; reused
  /// across arrivals so a shifting buffer allocates nothing fresh.
  void _refreshIndexMap(List<TwitchMessage> msgs, Map<String?, Widget>? cache) {
    if (msgs.isEmpty) {
      _lastMsgLen = 0;
      _idToIndex = {};
      _endsFirst = null;
      _endsLast = null;
      return;
    }
    if (msgs.length == _lastMsgLen &&
        identical(msgs.first, _endsFirst) &&
        identical(msgs.last, _endsLast)) {
      return;
    }
    _lastMsgLen = msgs.length;
    _endsFirst = msgs.first;
    _endsLast = msgs.last;
    final idToIndex = _idToIndex..clear();
    if (cache != null) {
      // Stop once every cached row is located, without materializing the cached id set per message.
      final cached = cache.length;
      for (var i = 0; i < msgs.length && idToIndex.length < cached; i++) {
        final id = msgs[i].messageId;
        if (id != null && !idToIndex.containsKey(id) && cache.containsKey(id)) {
          idToIndex[id] = i;
        }
      }
    }
    _idToIndex = idToIndex;
  }

  /// Opens a build frame: the sliver's materialized range from the previous layout anchors
  /// [_findChildIndex]; pre-layout, the last build's range stands in.
  void _beginBuiltRange() {
    _claimedSlots.clear();
    final sliver = _findSliver();
    if (sliver == null) {
      _prevBuiltMin = _builtMin;
      _prevBuiltMax = _builtMax;
    } else {
      final range = _materializedRange(sliver);
      _prevBuiltMin = range?.$1;
      _prevBuiltMax = range?.$2;
    }
    _builtMin = null;
    _builtMax = null;
  }

  /// Lowest and highest child index the sliver holds from the last layout: the only slots a moved row can adopt.
  (int, int)? _materializedRange(RenderSliverMultiBoxAdaptor sliver) {
    int? min;
    int? max;
    for (
      RenderBox? child = sliver.firstChild;
      child != null;
      child = sliver.childAfter(child)
    ) {
      final index =
          (child.parentData as SliverMultiBoxAdaptorParentData?)?.index;
      if (index == null) continue;
      if (min == null || index < min) min = index;
      if (max == null || index > max) max = index;
    }
    return min == null || max == null ? null : (min, max);
  }

  void _noteBuiltIndex(int index) {
    if (_builtMin == null || index < _builtMin!) _builtMin = index;
    if (_builtMax == null || index > _builtMax!) _builtMax = index;
  }

  /// Maps a row's key to its index so the sliver can move the row instead of rebuilding
  /// it. Moves only land in slots from the last layout: a slot with no occupant leaves a
  /// null offset, which crashes hit testing (flutter#153922). Each slot is claimed once;
  /// null rebuilds that one row in place.
  int? _findChildIndex(Key key) {
    if (key is! ValueKey<String>) return null;
    final index = _idToIndex[key.value];
    if (index == null) return null;
    final min = _prevBuiltMin;
    final max = _prevBuiltMax;
    if (min == null || max == null) return null;
    if (index < min || index > max) return null;
    if (index >= _listMsgs.length || _listMsgs[index].messageId != key.value) {
      return null;
    }
    if (!_claimedSlots.add(index)) return null;
    return index;
  }

  /// Re-checks row visibility once this frame's layout settles.
  void _scheduleGateSync() {
    if (_gateSyncScheduled) return;
    _gateSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _gateSyncScheduled = false;
      if (mounted) _syncRowGates();
    });
  }

  /// Freezes emotes in rows laid out beyond the viewport but never painted, where animation is pure waste.
  void _syncRowGates() {
    final pos = _position;
    final viewport = pos?.context.notificationContext?.findRenderObject();
    if (pos == null || viewport is! RenderBox || !viewport.hasSize) return;
    _lastGateExtentBefore = pos.extentBefore;
    _lastGateExtentInside = pos.extentInside;
    _lastGateExtentAfter = pos.extentAfter;
    _lastGateAxis = pos.axisDirection;
    syncRowGates(_gates, pos);
  }

  /// Applies the scroll state for a user or ballistic update, mirroring to [atBottomNotifier];
  /// only a user drag clears [_follow].
  void _applyScrollState(ScrollMetrics metrics) {
    final atBottom = metrics.pixels <= _followEps;
    if (atBottom && !widget.atBottomNotifier.value) {
      widget.atBottomNotifier.value = true;
      widget.onScrollActivity?.call(widget.channel);
    } else if (!atBottom && widget.atBottomNotifier.value) {
      widget.atBottomNotifier.value = false;
      widget.onScrollActivity?.call(widget.channel);
    }
    final paused = !_follow && metrics.pixels > _followEps;
    _hold.paused = paused;
    if (paused && widget.keepPosition) {
      _scheduleAnchorRefresh();
    } else if (!paused) {
      _hold.pending = false;
      if (atBottom) _followSnapTries = 0;
    }
  }

  /// Re-asserts the bottom while following; a far jump's transient offset would otherwise
  /// read as a pause and never resume.
  void _scheduleFollowSnap() {
    if (_followSnapScheduled) return;
    _followSnapScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _followSnapScheduled = false;
      if (!mounted || !_follow) return;
      final pos = _position;
      if (pos == null || !pos.hasPixels || pos.pixels <= _followEps) return;
      pos.jumpTo(0);
      if (_followSnapTries++ < 4) _scheduleFollowSnap();
    });
  }

  ScrollPosition? get _position => widget.scrollController.hasClients
      ? widget.scrollController.position
      : null;

  /// Flags a content build so the physics can hold the reader's row: it re-reads the
  /// anchor's offset once new rows lay out and shifts the scroll, handling any number
  /// of inserts, evicts or middle deletes without counting them.
  void _syncHold(List<TwitchMessage> msgs) {
    _hold.msgs = msgs;
    final pos = _position;
    if (pos == null || !pos.hasPixels) {
      _hold.paused = false;
      _hold.pending = false;
      _hold.anchorId = null;
      return;
    }
    if (_follow) {
      // Following: a far jump or sliver rebuild can leave a transient offset; snap back instead.
      if (pos.pixels > _followEps) _scheduleFollowSnap();
      _hold.paused = false;
      _hold.pending = false;
      _hold.anchorId = null;
      return;
    }
    final paused = pos.pixels > _followEps;
    _hold.paused = paused;
    if (!paused) {
      _hold.pending = false;
      _hold.anchorId = null;
      return;
    }
    if (widget.keepPosition && _hold.anchorId != null) {
      _hold.pending = true;
      // Equal-height churn leaves extents unchanged, so force the physics to evaluate even when min/max did not move.
      pos.correctBy(0);
    }
    if (widget.keepPosition) _scheduleAnchorRefresh();
  }

  /// Physics hook: the pixels that keep the anchor at its captured position, or null with nothing to hold.
  double? _resolveCorrection(ScrollMetrics newPosition) {
    if (!_hold.paused || !_hold.pending || _hold.anchorId == null) return null;
    _hold.pending = false;
    final sliver = _findSliver();
    final msgs = _hold.msgs;
    if (sliver == null || msgs == null) return null;
    double? newOffset;
    for (
      RenderBox? child = sliver.firstChild;
      child != null;
      child = sliver.childAfter(child)
    ) {
      final pd = child.parentData as SliverMultiBoxAdaptorParentData?;
      final index = pd?.index;
      final offset = pd?.layoutOffset;
      if (index == null ||
          offset == null ||
          index < 0 ||
          index >= msgs.length) {
        continue;
      }
      if (_rowKey(msgs[index]) == _hold.anchorId) {
        newOffset = offset;
        break;
      }
    }
    if (newOffset == null) return null;
    final target = newPosition.pixels + (newOffset - _hold.anchorOffset);
    return target.clamp(
      newPosition.minScrollExtent,
      newPosition.maxScrollExtent,
    );
  }

  /// The list's sliver, so child offsets can be read during layout.
  RenderSliverMultiBoxAdaptor? _findSliver() {
    final context = _position?.context.notificationContext;
    if (context == null || context is! Element || !context.debugIsActive) {
      return null;
    }
    final root = context.findRenderObject();
    if (root == null) return null;
    final viewport = _findDescendant<RenderViewport>(root);
    // The island spacer comes first; the rows are the one list sliver.
    for (var s = viewport?.firstChild; s != null; s = viewport!.childAfter(s)) {
      if (s is RenderSliverMultiBoxAdaptor) return s;
    }
    return null;
  }

  T? _findDescendant<T extends RenderObject>(RenderObject node) {
    if (node is T) return node;
    T? found;
    node.visitChildren((child) {
      found ??= _findDescendant<T>(child);
    });
    return found;
  }

  /// Captures the reader's anchor once the frame settles, so the next content change has a stable hold.
  void _scheduleAnchorRefresh() {
    if (_refreshScheduled) return;
    _refreshScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refreshScheduled = false;
      if (!mounted || !_hold.paused || !widget.keepPosition) return;
      _refreshAnchor();
    });
  }

  void _refreshAnchor() {
    final sliver = _findSliver();
    final msgs = _hold.msgs;
    final pos = _position;
    if (sliver == null || msgs == null || pos == null || !pos.hasPixels) return;
    final pixels = pos.pixels;
    RenderBox? first;
    for (
      RenderBox? child = sliver.firstChild;
      child != null;
      child = sliver.childAfter(child)
    ) {
      final pd = child.parentData as SliverMultiBoxAdaptorParentData?;
      final offset = pd?.layoutOffset;
      final index = pd?.index;
      if (offset == null ||
          index == null ||
          index < 0 ||
          index >= msgs.length) {
        continue;
      }
      if (offset + child.size.height > pixels) {
        first = child;
        break;
      }
    }
    if (first == null) {
      _hold.anchorId = null;
      return;
    }
    final pd = first.parentData! as SliverMultiBoxAdaptorParentData;
    _hold.anchorId = _rowKey(msgs[pd.index!]);
    _hold.anchorOffset = pd.layoutOffset!;
  }

  Widget _buildTile(
    List<TwitchMessage> msgs,
    Map<String?, Widget>? cache,
    Map<String, int> idToIndex,
    int i,
    Color surface,
    double s,
    BuildContext context,
    bool doCheckered,
  ) {
    final msg = msgs[i];

    // DankChat-style: parity assigned once per message via global counter, cached.
    // Cache holds the undimmed tile; dim wraps per build so queries never poison it.
    final cached = cache?[msg.messageId];
    if (cached != null) {
      final id = msg.messageId;
      if (id != null && cache != null) {
        // Touch on use: keep the window on screen so eviction drops scrolled-away rows, not visible ones.
        cache.remove(id);
        cache[id] = cached;
      }
      return _maybeDim(cached, msg, surface);
    }
    final parity = doCheckered ? (++ChatView._checkerSeq).isEven : i.isEven;
    final tile = ChatRows(
      channel: widget.channel,
      messageBuilder: widget.messageBuilder,
      onShowUserProfile: widget.onShowUserProfile,
      onShowMessageMenu: widget.onShowMessageMenu,
      onCopyMessage: widget.onCopyMessage,
      onInsertMention: widget.onInsertMention,
      onFindThreadRoot: widget.onFindThreadRoot,
      onShowThreadView: widget.onShowThreadView,
      showReplyIndicators: widget.showReplyIndicators,
      fadeDeleted: widget.fadeDeleted,
      showChannel: widget.showChannel,
      showTimestamp: widget.showTimestamp,
      timestampFormat: widget.timestampFormat,
      checkeredMessages: widget.checkeredMessages,
      highlightOpacity: widget.highlightOpacity,
      lineSeparator: widget.lineSeparator,
      sharedChatMode: widget.sharedChatMode,
      paintService: widget.paintService,
      linkWhitelist: widget.linkWhitelist,
      hides: widget.hides,
      flashRequest: widget.flashRequest,
    ).tile(context, msg, alternate: parity, scale: s, surface: surface);

    // Key by messageId for rematch on index shifts; account and locale system rows rebuild instead.
    if (cache != null &&
        msg.messageId != null &&
        !Messages.rowNeedsRebuild(msg)) {
      cache[msg.messageId!] = tile;
      // Mark the freshly cached row live for this frame; the eviction check reads a pre-frame
      // snapshot that lacks it, or it would look stale and be evicted at once.
      idToIndex[msg.messageId!] = i;
      if (cache.length > ChatView._maxCachedTiles) {
        // Evict a row that left the buffer first, then the least recently used.
        String? stale;
        for (final k in cache.keys) {
          if (k != null && !idToIndex.containsKey(k)) {
            stale = k;
            break;
          }
        }
        cache.remove(stale ?? cache.keys.first);
      }
    }
    return _maybeDim(tile, msg, surface);
  }

  // Search dim mode only; same alpha as the shared-chat fade.
  Widget _maybeDim(Widget tile, TwitchMessage msg, Color surface) {
    if (widget.isDimmed?.call(msg) ?? false) {
      return fadeOver(tile, surface, 0.55);
    }
    return tile;
  }

  // Key by messageId; falls back to an identity key from immutable fields.
  Key _messageKey(TwitchMessage msg) =>
      ValueKey<String>(msg.messageId ?? _anonKey(msg));

  // Stable row identity for end markers and the hold anchor, so a steady capped buffer
  // still refreshes its eviction index as ends turn over.
  String _rowKey(TwitchMessage msg) {
    final id = msg.messageId;
    return id != null ? 'msg-$id' : _anonKey(msg);
  }

  static String _anonKey(TwitchMessage msg) =>
      'anon-${msg.timestamp.microsecondsSinceEpoch}-${msg.login}-${msg.text.hashCode}';
}
