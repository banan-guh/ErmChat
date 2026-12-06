import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../emotes/emote.dart';
import '../l10n/l10n.dart';
import '../emotes/emote_picker.dart';
import '../providers/app_providers.dart';
import '../providers/emote_providers.dart';
import '../services/emote_images.dart';
import '../services/emote_manager.dart';
import '../util/settings.dart';
import '../util/sheet_drag.dart';
import '../widgets/tabbed_layout.dart';
import 'island_metrics.dart' show kComposerIslandMargin;
import 'emote_scale_resolver.dart';
import 'design_tokens.dart';
import 'row_gate.dart';

class EmoteMenuPanelWidget extends ConsumerStatefulWidget {
  final ScrollController scrollController;
  final bool isActive;
  final String? selectedChannel;
  final void Function(Emote) onEmoteSelected;
  final VoidCallback onClose;
  final DraggableScrollableController sheetCtrl;
  final double emoteMaxFraction;

  const EmoteMenuPanelWidget({
    required this.scrollController,
    required this.isActive,
    required this.sheetCtrl,
    required this.selectedChannel,
    required this.onEmoteSelected,
    required this.onClose,
    required this.emoteMaxFraction,
    super.key,
  });

  @override
  ConsumerState<EmoteMenuPanelWidget> createState() =>
      EmoteMenuPanelWidgetState();
}

class EmoteMenuPanelWidgetState extends ConsumerState<EmoteMenuPanelWidget> {
  late final EmoteManager _emoteManager = ref.read(emoteManagerProvider);
  late final EmoteImages _images = ref.read(emoteImagesProvider);

  // Close threshold: 5% of screen height (sheet-size units).
  static const double _emoteCloseFraction = 0.05;

  // Max panel width: keeps emotes phone-sized on tablets.
  static const double _maxPanelWidth = 480;

  int _emoteTabIndex = 0;
  List<Emote> _cachedRecentEmotes = [];
  bool _recentEmotesLoaded = false;
  // Cached grid cells by emote id, validated against URL and padding on each
  // rebuild so a changed asset or cell size rebuilds the cell.
  final Map<String, ({double padding, String code, Widget widget})> _cellCache =
      {};
  double? _lastPanelWidth;

  /// Ordered grids by tab, valid while [_orderedState] and [_orderedOrder]
  /// hold. Live 7TV deltas do not bump the catalog version, so the state
  /// identity is the key: every catalog change emits a new one.
  final Map<String, Map<String, List<Emote>>> _orderedCache = {};
  EmoteState? _orderedState;
  EmoteSortOrder? _orderedOrder;

  /// Live row gates, re-checked against the viewport after each layout, so
  /// cells scrolled out of the panel freeze their emotes like chat rows.
  final Set<RowGateState> _gates = {};
  bool _gateSyncScheduled = false;

  /// Views batched for one post-frame usage mark. Cells queue here while
  /// building; a single callback drains them through the batched
  /// [markEmotesViewed] instead of one post-frame callback per cell.
  final List<Emote> _pendingViews = [];
  bool _viewFlushScheduled = false;

  @override
  void initState() {
    super.initState();
    widget.scrollController.addListener(_scheduleGateSync);
    _loadRecentEmotes();
  }

  @override
  void dispose() {
    widget.scrollController.removeListener(_scheduleGateSync);
    super.dispose();
  }

  /// Re-checks each built cell against the panel viewport after layout.
  void _scheduleGateSync() {
    if (_gateSyncScheduled) return;
    _gateSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _gateSyncScheduled = false;
      if (!mounted) return;
      final pos = widget.scrollController.hasClients
          ? widget.scrollController.position
          : null;
      if (pos != null) syncRowGates(_gates, pos);
    });
  }

  @override
  void didUpdateWidget(covariant EmoteMenuPanelWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.scrollController, oldWidget.scrollController)) {
      oldWidget.scrollController.removeListener(_scheduleGateSync);
      widget.scrollController.addListener(_scheduleGateSync);
    }
    if (widget.isActive && !oldWidget.isActive) {
      _cellCache.clear();
      _loadRecentEmotes();
    } else if (!widget.isActive && oldWidget.isActive) {
      _cellCache.clear();
    } else if (widget.isActive &&
        widget.selectedChannel != oldWidget.selectedChannel) {
      _loadRecentEmotes();
    }
  }

  Future<void> _loadRecentEmotes() async {
    final recent = await _emoteManager.recentsForChannel(
      widget.selectedChannel ?? '',
    );
    if (mounted) {
      setState(() {
        _cachedRecentEmotes = recent;
        _recentEmotesLoaded = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    // Refresh recents while open; reopen handles the closed case.
    ref.listen(emoteStateProvider, (_, _) {
      if (!widget.isActive) return;
      _loadRecentEmotes();
    });
    if (!widget.isActive) return const SizedBox.shrink();
    final width = _panelWidth;
    if (_lastPanelWidth != null && _lastPanelWidth != width) {
      // Cell padding is baked into cached cells; rebuild them on width change.
      _cellCache.clear();
    }
    _lastPanelWidth = width;
    final theme = Theme.of(context);
    // The island's tone, so the panel reads as the same chrome.
    final panelColor = theme.colorScheme.surfaceContainer;
    final radius = BorderRadius.circular(Radii.medium);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: _maxPanelWidth),
        child: Container(
          // Side margins match the island's, so their edges line up.
          margin: const EdgeInsets.symmetric(
            horizontal: kComposerIslandMargin,
            vertical: 4,
          ),
          decoration: BoxDecoration(color: panelColor, borderRadius: radius),
          clipBehavior: Clip.none,
          child: ClipRRect(
            borderRadius: radius,
            child: GestureDetector(
              key: const Key('emote_panel_handle'),
              behavior: HitTestBehavior.opaque,
              onVerticalDragUpdate: (details) {
                final newPixels =
                    widget.sheetCtrl.pixels - details.primaryDelta!;
                final newSize = widget.sheetCtrl
                    .pixelsToSize(newPixels)
                    .clamp(0.0, 1.0);
                if (widget.sheetCtrl.isAttached) {
                  widget.sheetCtrl.jumpTo(newSize);
                }
              },
              // Close on drag-below-threshold or fast flick (shared thresholds).
              onVerticalDragEnd: (details) {
                if (!widget.sheetCtrl.isAttached) return;
                final velocity = details.primaryVelocity ?? 0;
                final fraction =
                    widget.sheetCtrl.size / widget.emoteMaxFraction;
                if (shouldCloseSheet(
                  fraction: fraction,
                  velocity: velocity,
                  closeFraction: _emoteCloseFraction / widget.emoteMaxFraction,
                )) {
                  widget.onClose();
                } else {
                  // Settle duration scales with remaining distance and release speed.
                  final remaining =
                      ((widget.emoteMaxFraction - widget.sheetCtrl.size) /
                              widget.emoteMaxFraction)
                          .clamp(0.0, 1.0);
                  final velocityFactor = (velocity.abs() / 5000).clamp(
                    0.0,
                    0.5,
                  );
                  final duration = Duration(
                    milliseconds: (150 + 200 * remaining * (1 - velocityFactor))
                        .round(),
                  );
                  widget.sheetCtrl.animateTo(
                    widget.emoteMaxFraction,
                    duration: duration,
                    curve: Motion.move,
                  );
                }
              },
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.only(
                      top: 15,
                      bottom: 8,
                    ), // exactly 15 to line up with the other line
                    child: Center(
                      child: SizedBox(
                        width: 32,
                        height: 4,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: Colors.grey.shade400,
                            borderRadius: BorderRadius.circular(Radii.small),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Expanded(
                    child: TabbedLayout(
                      tabAlignment: Alignment.center,
                      tabBarColor: panelColor,
                      tabs: [
                        context.l10n.emoteTabRecent,
                        context.l10n.emoteTabSubs,
                        context.l10n.emoteTabChannel,
                        context.l10n.emoteTabGlobal,
                      ],
                      selectedIndex: _emoteTabIndex,
                      onSelectedIndexChanged: (i) =>
                          setState(() => _emoteTabIndex = i),
                      pageBuilder: (_, i) => _buildEmoteTabPage(
                        i,
                        i == _emoteTabIndex ? widget.scrollController : null,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildEmoteTabPage(int tabIndex, ScrollController? scrollController) {
    switch (tabIndex) {
      case 0:
        return _buildEmoteRecentGrid(scrollController);
      case 1:
        return _buildEmoteSubsGrid(scrollController);
      case 2:
        return _buildEmoteChannelGrid(scrollController);
      default:
        return _buildEmoteGlobalGrid(scrollController);
    }
  }

  Widget _buildEmoteRecentGrid(ScrollController? scrollController) {
    if (!_recentEmotesLoaded) {
      return _buildEmoteEmptyState(
        scrollController,
        const Center(child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }

    if (_cachedRecentEmotes.isEmpty) {
      return _buildEmoteEmptyState(
        scrollController,
        Center(child: Text(context.l10n.noRecentEmotes)),
      );
    }
    return _buildEmoteGrid(_cachedRecentEmotes, scrollController);
  }

  Widget _buildEmoteSubsGrid(ScrollController? scrollController) {
    final byChannel = _emoteManager.subsGrouped(
      pinnedChannel: widget.selectedChannel,
    );
    if (byChannel.isEmpty) {
      // Fetch in flight reads as loading, not as "none". Anything else
      // empty here is genuinely empty (anon, sub-less, post-switch reset).
      if (_emoteManager.subEmoteFetchInFlight) {
        return _buildEmoteEmptyState(
          scrollController,
          const Center(child: CircularProgressIndicator(strokeWidth: 2)),
        );
      }
      return _buildEmoteEmptyState(
        scrollController,
        Center(child: Text(context.l10n.noSubEmotes)),
      );
    }
    return _buildGroupedEmoteGrid(byChannel, scrollController);
  }

  Widget _buildEmoteChannelGrid(ScrollController? scrollController) {
    final channel = widget.selectedChannel ?? '';
    final byProvider = _emoteManager.channelEmotesByProvider(channel);
    if (byProvider.isEmpty) {
      return _buildEmoteEmptyState(
        scrollController,
        Center(child: Text(context.l10n.noChannelEmotes)),
      );
    }
    return _buildGroupedEmoteGrid(
      _orderedGroups('channel:$channel', byProvider),
      scrollController,
    );
  }

  Widget _buildEmoteGlobalGrid(ScrollController? scrollController) {
    final byProvider = _emoteManager.globalEmotesByProvider();
    if (byProvider.isEmpty) {
      return _buildEmoteEmptyState(
        scrollController,
        Center(child: Text(context.l10n.noGlobalEmotes)),
      );
    }
    return _buildGroupedEmoteGrid(
      _orderedGroups('global', byProvider),
      scrollController,
    );
  }

  /// Channel and global grids follow the picker order setting. Lists without
  /// provider dates, like Twitch's, keep their alphabetical order.
  Map<String, List<Emote>> _orderedGroups(
    String slot,
    Map<String, List<Emote>> groups,
  ) {
    final order = enumByName(
      EmoteSortOrder.values,
      Settings.emoteSortOrder.value,
      EmoteSortOrder.name,
    );
    if (order == EmoteSortOrder.name) return groups;
    // Sorting copies and sorts every provider list, tens of thousands of
    // emotes in the global catalog, so the result holds until the catalog or
    // the sort order moves.
    final state = ref.read(emoteStateProvider);
    if (!identical(state, _orderedState) || order != _orderedOrder) {
      _orderedCache.clear();
      _orderedState = state;
      _orderedOrder = order;
    }
    return _orderedCache[slot] ??= {
      for (final entry in groups.entries)
        entry.key: sortedEmotes(entry.value, order),
    };
  }

  // Sectioned grid with group headers (Subs by channel, Channel and Global
  // by provider).
  Widget _buildGroupedEmoteGrid(
    Map<String, List<Emote>> groups,
    ScrollController? scrollController,
  ) {
    final sidePadding = _panelWidth * 0.08;
    return CustomScrollView(
      controller: scrollController,
      slivers: [
        for (final entry in groups.entries) ...[
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(left: 8, top: 8, right: 8),
              child: Text(
                entry.key,
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                ),
              ),
            ),
          ),
          SliverPadding(
            padding: EdgeInsets.symmetric(horizontal: sidePadding),
            sliver: SliverGrid(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 5,
                mainAxisSpacing: 8,
                crossAxisSpacing: 8,
                childAspectRatio: 1,
              ),
              delegate: SliverChildBuilderDelegate(
                (_, i) {
                  final cellPadding = _computeCellPadding();
                  return _buildEmoteGridItem(entry.value[i], cellPadding);
                },
                childCount: entry.value.length,
                findChildIndexCallback: _idToIndexClosure(entry.value),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildEmoteEmptyState(
    ScrollController? scrollController,
    Widget child,
  ) {
    if (scrollController == null) return child;
    return CustomScrollView(
      controller: scrollController,
      slivers: [SliverFillRemaining(child: child)],
    );
  }

  Widget _buildEmoteGrid(
    List<Emote> emotes,
    ScrollController? scrollController,
  ) {
    final sidePadding = _panelWidth * 0.08;
    // CustomScrollView (not GridView): swapping scrollable types mid-open kills the animation.
    return CustomScrollView(
      controller: scrollController,
      slivers: [
        SliverPadding(
          padding: EdgeInsets.symmetric(horizontal: sidePadding, vertical: 4),
          sliver: SliverGrid(
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 5,
              mainAxisSpacing: 8,
              crossAxisSpacing: 8,
              childAspectRatio: 1,
            ),
            delegate: SliverChildBuilderDelegate(
              (_, i) {
                final cellPadding = _computeCellPadding();
                return _buildEmoteGridItem(emotes[i], cellPadding);
              },
              childCount: emotes.length,
              findChildIndexCallback: _idToIndexClosure(emotes),
            ),
          ),
        ),
      ],
    );
  }

  // Maps cached ids to current indices. Keyed reconciliation moves unchanged cells.
  Map<String, int> _idToIndex(List<Emote> emotes) {
    final pending = _cellCache.keys.toSet();
    if (pending.isEmpty) return const {};
    final map = <String, int>{};
    for (var i = 0; i < emotes.length && pending.isNotEmpty; i++) {
      final id = emotes[i].id;
      if (id.isNotEmpty && pending.remove(id)) {
        map[id] = i;
      }
    }
    return map;
  }

  ChildIndexGetter _idToIndexClosure(List<Emote> emotes) {
    final idToIndex = _idToIndex(emotes);
    return (key) {
      if (key is ValueKey<String>) return idToIndex[key.value];
      return null;
    };
  }

  double _computeCellPadding() {
    final sidePadding = _panelWidth * 0.08;
    final cellWidth = (_panelWidth - 2 * sidePadding - 4 * 8) / 5;
    return cellWidth * 0.08;
  }

  double get _panelWidth {
    final w = MediaQuery.of(context).size.width;
    return w > _maxPanelWidth ? _maxPanelWidth : w;
  }

  Widget _buildEmoteGridItem(Emote emote, double cellPadding) {
    // Cells resolve their own scale, so the cache only tracks layout.
    final cached = _cellCache[emote.id];
    if (cached != null &&
        cached.padding == cellPadding &&
        cached.code == emote.code) {
      return cached.widget;
    }
    // Usage marks queue for one post-frame batch (side effects must not run
    // during build): a full grid schedules one callback, not one per cell.
    _pendingViews.add(emote);
    if (!_viewFlushScheduled) {
      _viewFlushScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _viewFlushScheduled = false;
        if (!mounted) {
          _pendingViews.clear();
          return;
        }
        final emotes = _pendingViews.toList();
        _pendingViews.clear();
        _emoteManager.markEmotesViewed(emotes);
      });
    }
    final cell = RowGate(
      key: ValueKey<String>(emote.id),
      gates: _gates,
      child: Material(
        type: MaterialType.transparency,
        clipBehavior: Clip.hardEdge,
        child: InkWell(
          onTap: () => widget.onEmoteSelected(emote),
          child: Padding(
            padding: EdgeInsets.all(cellPadding),
            child: EmoteScaleResolver(
              emote: emote,
              surface: EmoteSurface.grid,
              images: _images,
              width: double.infinity,
              height: double.infinity,
              fit: BoxFit.contain,
              errorWidget: const Icon(Icons.broken_image, size: 20),
            ),
          ),
        ),
      ),
    );
    if (emote.id.isNotEmpty) {
      _cellCache[emote.id] = (
        padding: cellPadding,
        code: emote.code,
        widget: cell,
      );
    }
    return cell;
  }
}
