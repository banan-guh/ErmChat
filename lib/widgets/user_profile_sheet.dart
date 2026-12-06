import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:url_launcher/url_launcher.dart';

import '../chat/channel/moderation.dart';
import '../l10n/l10n.dart';
import '../models/twitch_badge.dart';
import '../models/twitch_message.dart';
import '../services/mod_actions.dart';
import '../services/twitch_api.dart';
import '../services/twitch_auth.dart';
import '../util/date_format.dart';
import '../util/friendly_error.dart';
import '../util/layout_density.dart';
import '../util/mention.dart';
import '../util/prefs.dart';
import '../util/settings.dart';
import 'app_snack.dart';
import 'badge_chip.dart';
import 'badge_image.dart';
import 'mod_view.dart';
import 'row_gate.dart';
import 'sheet_action_row.dart';
import 'design_tokens.dart';
import 'dialogs.dart';

class UserProfileSheet extends StatefulWidget {
  final String username;
  final String? userId;
  final String displayName;
  final TwitchApi twitchApi;
  final TwitchAuth twitchAuth;
  final TextEditingController messageController;
  final FocusNode focusNode;
  final VoidCallback onClose;
  final void Function(String login)? onUserBlocked;
  final VoidCallback? onWhisperUser;

  /// Joins the channel and shows it, from the More menu. Null hides the row.
  final VoidCallback? onOpenChannel;

  /// Mod action executor plus the channel they apply to. Null (or
  /// [canModerate] false) hides the Timeout/Ban/Unban/Warn rows. The opener
  /// gates [canModerate] on live plus moderator status.
  final ModActions? modActions;
  final String? channel;
  final bool canModerate;

  /// Broadcaster user id for the follow-age lookup. Null hides the row.
  final String? broadcasterUserId;

  /// Channel moderation record (warn log, ban/timeout, suspicious flag) read
  /// live for this user. Null hides the record rows.
  final Moderation? moderation;

  /// True for your own card; mod rows never apply to yourself.
  final bool isSelf;

  /// Scroll controller for the history list. Kept separate from [anchor] so
  /// list drags scroll only the list and never resize the sheet. A local one
  /// is used when null (tests embedding the sheet directly).
  final ScrollController? scrollController;

  /// Controller handed over by the wrapping DraggableScrollableSheet. It is
  /// attached to a zero-size, non-scrolling anchor so the sheet's programmatic
  /// controller keeps working while the list scrolls independently.
  final ScrollController? anchor;

  /// Sheet controller for the wrapping DraggableScrollableSheet. Card drags
  /// resize the sheet through it; null in tests, where the card is static.
  final DraggableScrollableController? sheetController;

  /// Target of the in-flight measurement-driven sheet resize, null when idle.
  /// The history stays hidden while the sheet animates to it, so a card whose
  /// height changed cannot flash its list before the divider settles.
  final ValueListenable<double?>? autoSeek;

  /// Minimum sheet extent. Card drags clamp here; releasing at it dismisses.
  final double sheetMinExtent;

  /// Card natural height in logical px, reported post-frame whenever it
  /// changes. The sheet sizes its detents off it.
  final ValueChanged<double>? onCardMeasured;

  /// Badges active in this channel, resolved by the opener from buffered
  /// messages. Empty hides the row.
  final List<CardBadge> cardBadges;

  /// Snapshot of this user's buffered messages, oldest first. Rendered
  /// read-only below the fold; empty shows a placeholder row instead.
  final List<TwitchMessage> userMessages;

  /// Builds one history row with full chat styling. Null hides the section.
  final Widget Function(BuildContext context, TwitchMessage message)?
  messageRowBuilder;

  /// Called when the history nears its oldest row, so older rows can page in.
  final VoidCallback? onLoadOlder;

  /// Releases the sheet-owning controllers when the widget unmounts. The
  /// route's future completes before its exit animation, so disposing there
  /// would hit a disposed controller while the sheet still lays out.
  final VoidCallback? onDispose;

  const UserProfileSheet({
    super.key,
    required this.username,
    this.userId,
    required this.displayName,
    required this.twitchApi,
    required this.twitchAuth,
    required this.messageController,
    required this.focusNode,
    required this.onClose,
    this.onUserBlocked,
    this.onWhisperUser,
    this.onOpenChannel,
    this.modActions,
    this.channel,
    this.canModerate = false,
    this.broadcasterUserId,
    this.moderation,
    this.isSelf = false,
    this.scrollController,
    this.anchor,
    this.sheetController,
    this.autoSeek,
    this.sheetMinExtent = 0.25,
    this.onCardMeasured,
    this.cardBadges = const [],
    this.userMessages = const [],
    this.messageRowBuilder,
    this.onLoadOlder,
    this.onDispose,
  });

  @override
  State<UserProfileSheet> createState() => UserProfileSheetState();
}

class UserProfileSheetState extends State<UserProfileSheet> {
  Map<String, dynamic>? _profile;
  bool _loading = true;
  String? _error;
  String? _followDate;
  bool _anonymous = false;
  bool _arrowVisible = false;
  final Set<RowGateState> _gates = {};
  bool _gateSyncScheduled = false;

  /// Whether the mod actions overlay the user actions.
  ScrollController? _fallbackController;
  // Natural card height from the offstage measure copy. Null until the
  // first post-frame read; _measureDirty forces a re-read after content or
  // text-scale changes.
  double? _naturalCardH;
  bool _measureDirty = true;
  // Set once the sheet first rises past the card detent; see _sheetBody.
  bool _historyBuilt = false;
  final _cardMeasureKey = GlobalKey();
  ScrollController get _scrollController =>
      widget.scrollController ?? (_fallbackController ??= ScrollController());

  bool get _hasHistory =>
      widget.messageRowBuilder != null && widget.userMessages.isNotEmpty;

  // Rebuilds on sheet size changes and on auto-seek start/stop.
  Listenable get _sheetTicker {
    final controller = widget.sheetController;
    if (controller == null) return _scrollController;
    final auto = widget.autoSeek;
    return auto == null ? controller : Listenable.merge([controller, auto]);
  }

  // True while the sheet is animating to a measured card height. Also true
  // before the list controller attaches, where a seek is still pending.
  bool get _autoSeeking {
    final target = widget.autoSeek?.value;
    final controller = widget.sheetController;
    if (target == null || controller == null) return false;
    if (!controller.isAttached) return true;
    return (controller.size - target).abs() > 0.005;
  }

  @override
  void initState() {
    super.initState();
    widget.moderation?.modActivityVersion.addListener(_onRecordChanged);
    _fetchProfile();
  }

  @override
  void didUpdateWidget(UserProfileSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.moderation != widget.moderation) {
      oldWidget.moderation?.modActivityVersion.removeListener(_onRecordChanged);
      widget.moderation?.modActivityVersion.addListener(_onRecordChanged);
      _onRecordChanged();
    }
  }

  void _onRecordChanged() {
    if (!mounted) return;
    _measureDirty = true;
    setState(() {});
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _measureDirty = true;
  }

  @override
  void dispose() {
    widget.moderation?.modActivityVersion.removeListener(_onRecordChanged);
    _fallbackController?.dispose();
    widget.onDispose?.call();
    super.dispose();
  }

  /// History height the scroll-down arrow needs to show.
  static const double _arrowRoom = 96;

  /// Distance from the oldest row at which the next history page loads.
  static const double _pageAhead = 600;

  // Reversed history with the latest at offset 0: the arrow shows
  // only while scrolled up toward older messages.
  void _onScrollPixels(double pixels) {
    final away = pixels > 4;
    if (away != _arrowVisible && mounted) {
      setState(() => _arrowVisible = away);
    }
  }

  /// Bumped to start the history list at the newest row without laying out
  /// every row between here and there. See [_onArrowTap].
  int _historyGen = 0;

  /// Freezes emotes in rows outside the viewport once layout settles.
  void _scheduleGateSync() {
    if (_gateSyncScheduled) return;
    _gateSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _gateSyncScheduled = false;
      if (!mounted || !_scrollController.hasClients) return;
      syncRowGates(_gates, _scrollController.position);
    });
  }

  void _onArrowTap() {
    final controller = _scrollController;
    if (!controller.hasClients) return;
    final pos = controller.position;
    if (pos.pixels > pos.viewportDimension * 4) {
      // A far jump lays out every row between here and the newest. A fresh
      // list starts at it instead, so no archive pages stream in on the way.
      setState(() {
        _historyGen++;
        _arrowVisible = false;
      });
      // The shared controller can attach the fresh list at the old offset;
      // put it on the newest row once the new list lays out.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !controller.hasClients) return;
        if (controller.position.pixels != 0) controller.jumpTo(0);
        if (_arrowVisible) setState(() => _arrowVisible = false);
      });
      return;
    }
    setState(() => _arrowVisible = false);
    controller.jumpTo(pos.minScrollExtent);
  }

  // Card drags resize the sheet; release settles via the sheet detents.
  // The card holds no scrollable, so its touches never reach the history.
  void _onCardDrag(DragUpdateDetails details) {
    final controller = widget.sheetController;
    if (controller == null || !controller.isAttached) return;
    final dy = details.primaryDelta;
    if (dy == null || dy == 0) return;
    // The sheet's own viewport height, which excludes system insets.
    final fullH = controller.size > 0
        ? controller.pixels / controller.size
        : MediaQuery.sizeOf(context).height;
    if (fullH <= 0) return;
    controller.jumpTo(
      (controller.size - dy / fullH)
          .clamp(widget.sheetMinExtent, 1.0)
          .toDouble(),
    );
  }

  // Reads the offstage card height and reports it, so a resize that leaves the
  // height unchanged still refreshes the detent; rebuilds only on change.
  void _syncMeasure() {
    if (!_measureDirty) return;
    final h = _cardMeasureKey.currentContext?.size?.height;
    if (h == null) return;
    _measureDirty = false;
    if (!mounted) return;
    if (h != _naturalCardH) setState(() => _naturalCardH = h);
    widget.onCardMeasured?.call(h);
  }

  String get _formattedDisplayName {
    final display = _profile?['display_name'] as String? ?? widget.displayName;
    if (display.toLowerCase() == widget.username.toLowerCase()) return display;
    return '${widget.username}($display)';
  }

  Future<void> _fetchProfile() async {
    // No token = show anonymous profile instead of failing.
    if (!widget.twitchAuth.isConfigured) {
      if (!mounted) return;
      setState(() {
        _anonymous = true;
        _loading = false;
        _measureDirty = true;
      });
      return;
    }
    // With the user id known up front, follow age loads alongside the profile.
    final follow = widget.userId != null ? _fetchFollowAge() : null;
    try {
      // Own error scope: the parallel follow lookup must not clear ours.
      final api = widget.twitchApi;
      final (profile, failure) = await api.isolateErrors(() async {
        final p = await api.getUserProfile(widget.twitchAuth, widget.username);
        // Null with no profile means not found, resolved once mounted.
        final failure = p != null || api.lastErrorStatus == null
            ? null
            : api.friendlyLastError;
        return (p, failure);
      });
      if (!mounted) return;
      if (profile != null) {
        setState(() {
          _profile = profile;
          _loading = false;
          _measureDirty = true;
        });
        await (follow ?? _fetchFollowAge());
      } else {
        setState(() {
          _error = failure ?? context.l10n.userNotFound;
          _loading = false;
          _measureDirty = true;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = friendlyError(e, l: context.l10n);
        _loading = false;
        _measureDirty = true;
      });
    }
  }

  // Follow age is a nicety for mods; a failed lookup leaves the line blank.
  Future<void> _fetchFollowAge() async {
    final broadcasterId = widget.broadcasterUserId;
    final userId = _targetUserId;
    if (!_showFollowLine || broadcasterId == null || userId == null) return;
    try {
      final date = await widget.twitchApi.getFollowDate(
        widget.twitchAuth,
        broadcasterId: broadcasterId,
        userId: userId,
      );
      if (!mounted || date == null) return;
      setState(() {
        _followDate = date;
        _measureDirty = true;
      });
    } catch (_) {
      // Line stays blank.
    }
  }

  bool get _showMod =>
      widget.canModerate &&
      !widget.isSelf &&
      widget.modActions != null &&
      widget.channel != null;

  // Reserved from the first frame so the answer never changes card height.
  bool get _showFollowLine => _showMod && widget.broadcasterUserId != null;

  String _formatDate(String iso) {
    final dt = DateTime.tryParse(iso);
    return dt == null ? iso : formatYmd(dt);
  }

  // Top rounding follows the sheet theme; falls back to the M3 default.
  BorderRadius _topRadius(ThemeData theme) {
    const fallback = BorderRadius.vertical(top: Radius.circular(Radii.large));
    final shape = theme.bottomSheetTheme.shape;
    if (shape is RoundedRectangleBorder) {
      final resolved = shape.borderRadius.resolve(Directionality.of(context));
      return BorderRadius.only(
        topLeft: resolved.topLeft,
        topRight: resolved.topRight,
      );
    }
    return fallback;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // Built while loading too, so the card opens at its final height.
    final actions = _anonymous ? const <Widget>[] : _buildActionTiles();
    final media = MediaQuery.sizeOf(context);
    // Opaque card surface (a Material, so tile ink still renders) with the
    // sheet's top rounding; rows can never bleed through or poke past it.
    final surface =
        theme.bottomSheetTheme.modalBackgroundColor ??
        theme.bottomSheetTheme.backgroundColor ??
        theme.colorScheme.surfaceContainerLow;
    // Built once per state build, outside the sheet ticker: identical
    // instances let drag ticks relayout without rebuilding card or rows.
    final card = Material(
      color: surface,
      borderRadius: _topRadius(theme),
      clipBehavior: Clip.antiAlias,
      child: KeyedSubtree(
        key: _cardMeasureKey,
        child: _buildCard(theme, actions),
      ),
    );
    final history = _buildHistory(theme);
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncMeasure());
    // Ticks with the sheet (or the list standalone) so resizes relayout.
    final sheet = AnimatedBuilder(
      animation: _sheetTicker,
      builder: (_, _) {
        final seeking = _autoSeeking;
        return LayoutBuilder(
          builder: (_, constraints) => _sheetBody(
            constraints.maxHeight.isFinite
                ? constraints.maxHeight
                : media.height,
            seeking: seeking,
            card: card,
            history: history,
          ),
        );
      },
    );
    return Stack(
      children: [
        sheet,
        // Keeps the DraggableScrollableSheet's scroll controller attached so
        // its programmatic controller works, without letting list drags
        // resize the sheet.
        if (widget.anchor != null)
          SizedBox(
            width: 0,
            height: 0,
            child: SingleChildScrollView(
              controller: widget.anchor,
              physics: const NeverScrollableScrollPhysics(),
              child: const SizedBox.shrink(),
            ),
          ),
      ],
    );
  }

  /// The paged history list under the card, the empty placeholder, or null
  /// when the sheet has no history at all. Built once per state build and
  /// handed to [_sheetBody], so sheet ticks relayout it without rebuilding
  /// its rows.
  Widget? _buildHistory(ThemeData theme) {
    if (widget.messageRowBuilder == null) return null;
    // Hidden while loading so no row flashes before the card.
    if (_loading) return const SizedBox.shrink();
    if (widget.userMessages.isEmpty) return _buildHistoryEmpty(theme);
    return NotificationListener<ScrollUpdateNotification>(
      onNotification: (notification) {
        _onScrollPixels(notification.metrics.pixels);
        _scheduleGateSync();
        if (widget.onLoadOlder != null &&
            notification.metrics.extentAfter < _pageAhead) {
          widget.onLoadOlder!();
        }
        return false;
      },
      child: NotificationListener<ScrollMetricsNotification>(
        // A sheet resize moves rows in or out of view without a scroll.
        onNotification: (_) {
          _scheduleGateSync();
          return false;
        },
        child: ListView.builder(
          key: ValueKey(_historyGen),
          controller: _scrollController,
          reverse: true,
          itemCount: widget.userMessages.length,
          itemBuilder: (context, i) {
            _scheduleGateSync();
            return RowGate(
              gates: _gates,
              child: widget.messageRowBuilder!(
                context,
                widget.userMessages[widget.userMessages.length - 1 - i],
              ),
            );
          },
        ),
      ),
    );
  }

  // Card takes its natural height first; the history gets whatever is
  // left (possibly nothing at the card detent) and is revealed by
  // expanding the sheet. The list is reversed (latest at offset 0), so
  // resizes keep the latest glued without any re-pinning. While the sheet
  // auto-seeks, the card fills it so the history cannot flash mid-resize.
  Widget _sheetBody(
    double sheetH, {
    required bool seeking,
    required Widget card,
    required Widget? history,
  }) {
    final avail = sheetH.isFinite ? sheetH : MediaQuery.sizeOf(context).height;
    if (avail <= 0) return const SizedBox.shrink();
    final natural = _naturalCardH;
    final cardH = (seeking || natural == null) ? avail : min(natural, avail);
    // The list builds the first time the sheet rises past the card
    // detent, then stays built; opening at the card never builds rows.
    // Without an anchor the list's controller is what attaches the sheet,
    // so it must build at once.
    if (!_historyBuilt &&
        (widget.anchor == null || (!seeking && avail - cardH > 1))) {
      _historyBuilt = true;
    }
    final shown = _arrowVisible && avail - cardH > _arrowRoom;
    return Column(
      children: [
        SizedBox(
          height: cardH,
          // ClipRect clips hit testing too, so clipped card buttons cannot fire.
          child: ClipRect(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onVerticalDragUpdate: _onCardDrag,
              child: OverflowBox(
                minHeight: 0,
                maxHeight: double.infinity,
                alignment: Alignment.topCenter,
                child: card,
              ),
            ),
          ),
        ),
        if (history != null)
          Expanded(
            child: Stack(
              children: [
                Positioned.fill(
                  child: _historyBuilt ? history : const SizedBox.shrink(),
                ),
                // With the history, so a sheet down at the card hides it.
                if (_hasHistory)
                  Positioned(
                    right: 16,
                    bottom: 16 + MediaQuery.paddingOf(context).bottom,
                    child: AnimatedOpacity(
                      opacity: shown ? 1 : 0,
                      duration: Motion.normal,
                      child: IgnorePointer(
                        ignoring: !shown,
                        child: ExcludeSemantics(
                          excluding: !shown,
                          child: _buildHistoryArrow(Theme.of(context)),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildCard(ThemeData theme, List<Widget> actions) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Center(
            child: Container(
              width: 32,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.grey[400],
                borderRadius: BorderRadius.circular(Radii.small),
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        if (_error != null)
          Center(
            child: Text(
              _error!,
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          )
        else ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _buildProfileHeader(theme),
          ),
          // Inert until the profile lands; the rows already hold their space.
          IgnorePointer(
            ignoring: _loading,
            child: AnimatedOpacity(
              opacity: _loading ? 0.5 : 1,
              duration: Motion.fast,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: actions,
              ),
            ),
          ),
        ],
        // Pins with the card, separating it from the scrolling history.
        const Padding(
          padding: EdgeInsets.only(bottom: 8),
          child: Divider(height: 1),
        ),
      ],
    );
  }

  // Same scroll-down FAB as ChatView: appears when scrolled up, jumps to
  // the latest message. Own hero tag so it never collides with chat FABs.
  Widget _buildHistoryArrow(ThemeData theme) {
    return FloatingActionButton(
      key: const ValueKey('user_history_scroll_down'),
      heroTag: 'user_history_scroll_down',
      tooltip: context.l10n.jumpToLatest,
      onPressed: _onArrowTap,
      child: const Icon(Icons.keyboard_arrow_down),
    );
  }

  Widget _buildHistoryEmpty(ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Text(
        context.l10n.noRecentUserMessages,
        style: TextStyle(
          fontSize: 13,
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }

  Widget _buildProfileHeader(ThemeData theme) {
    if (_anonymous) {
      return Row(
        children: [
          Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(Radii.medium),
            ),
            child: _personIcon(theme),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _cardTitle(theme),
                const SizedBox(height: 2),
                Text(
                  context.l10n.connectToSeeProfile,
                  style: TextStyle(
                    fontSize: 13,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }
    final detailStyle = TextStyle(
      fontSize: 13,
      color: theme.colorScheme.onSurfaceVariant,
    );
    final badges = _latestCardBadges();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(Radii.medium),
              child: _profile == null
                  ? _avatarSlot(theme)
                  : CachedNetworkImage(
                      imageUrl: _profile!['profile_image_url'] as String? ?? '',
                      width: 96,
                      height: 96,
                      fit: BoxFit.cover,
                      memCacheWidth:
                          (96 * MediaQuery.devicePixelRatioOf(context)).round(),
                      fadeInDuration: Duration.zero,
                      fadeOutDuration: Duration.zero,
                      placeholder: (_, _) => _avatarSlot(theme),
                      errorWidget: (_, _, _) => _avatarFallback(theme),
                    ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _cardTitle(theme),
                  const SizedBox(height: 2),
                  // Empty lines while loading still hold their height.
                  Text(
                    _profile == null
                        ? ''
                        : context.l10n.createdOn(
                            _formatDate(
                              _profile!['created_at'] as String? ?? '',
                            ),
                          ),
                    style: detailStyle,
                  ),
                  if (_showFollowLine)
                    Text(
                      _followDate == null
                          ? ''
                          : context.l10n.followingSince(
                              _formatDate(_followDate!),
                            ),
                      style: detailStyle,
                    ),
                  if (badges != null) ...[const SizedBox(height: 8), badges],
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  static const _avatarSize = 96.0;

  /// The display name line, shared by both header layouts.
  Widget _cardTitle(ThemeData theme) => Text(
    _formattedDisplayName,
    style: TextStyle(
      fontSize: 18,
      fontWeight: FontWeight.w600,
      color: theme.colorScheme.onSurface,
    ),
  );

  /// Grey box standing in for the avatar while it loads, and behind the
  /// fallback glyph when it fails.
  Widget _avatarSlot(ThemeData theme, {Widget? child}) => Container(
    width: _avatarSize,
    height: _avatarSize,
    color: theme.colorScheme.surfaceContainerHighest,
    child: child,
  );

  /// The grey box with the person glyph, for an avatar that cannot load.
  Widget _avatarFallback(ThemeData theme) =>
      _avatarSlot(theme, child: _personIcon(theme));

  Widget _personIcon(ThemeData theme) =>
      Icon(Icons.person, size: 32, color: theme.colorScheme.onSurfaceVariant);

  /// The badges active for this user in this channel, resolved by the opener
  /// from buffered messages. Null when there are none, so the name block
  /// holds its height either way.
  Widget? _latestCardBadges() {
    final badges = widget.cardBadges;
    if (badges.isEmpty) return null;
    return Wrap(
      spacing: 4,
      runSpacing: 4,
      children: [
        for (final badge in badges)
          BadgeChip(
            label: badge.months != null && badge.months != badge.versionMonths
                ? context.l10n.badgeSubMonths(badge.label, badge.months!)
                : badge.label.isNotEmpty
                ? badge.label
                : badge.circular
                ? context.l10n.badgeSharedChat
                : context.l10n.badgeThirdParty,
            child: _cardBadgeImage(badge),
          ),
      ],
    );
  }

  static const _cardBadgeSize = 24.0;

  Widget _cardBadgeImage(CardBadge badge) {
    final image = badge.isSvg
        ? SvgPicture.network(
            badge.url,
            width: _cardBadgeSize,
            height: _cardBadgeSize,
            placeholderBuilder: (_) =>
                const SizedBox(width: _cardBadgeSize, height: _cardBadgeSize),
          )
        : BadgeImage(
            url: badge.url,
            size: _cardBadgeSize,
            circular: badge.circular,
          );
    return badge.circular ? ClipOval(child: image) : image;
  }

  String? get _targetUserId => widget.userId ?? _profile?['id'] as String?;

  Future<void> _modTimeout() async {
    final modActions = widget.modActions;
    final channel = widget.channel;
    if (modActions == null || channel == null) return;
    final picked = await showTimeoutDialog(context, widget.username);
    if (picked == null || !mounted) return;
    final result = await modActions.timeoutUser(
      widget.twitchAuth,
      channel,
      login: widget.username,
      userId: _targetUserId,
      duration: picked.seconds,
      reason: picked.reason,
    );
    if (!mounted) return;
    if (result.ok) {
      AppSnack.show(context, context.l10n.timedOutUser(widget.username));
    } else {
      AppSnack.show(
        context,
        modErrorText(result, context.l10n),
        actionLabel: context.l10n.retry,
        onAction: () => unawaited(_modTimeout()),
      );
    }
  }

  Future<void> _modBan({required bool ban}) async {
    final modActions = widget.modActions;
    final channel = widget.channel;
    if (modActions == null || channel == null) return;
    if (ban) {
      final reason = await showTextDialog(
        context,
        title: context.l10n.banUserTitle(widget.username),
        label: context.l10n.reasonOptional,
        confirmLabel: context.l10n.ban,
        allowEmpty: true,
      );
      if (reason == null || !mounted) return;
      final result = await modActions.banUser(
        widget.twitchAuth,
        channel,
        login: widget.username,
        userId: _targetUserId,
        reason: reason.isEmpty ? null : reason,
      );
      if (!mounted) return;
      if (result.ok) {
        AppSnack.show(context, context.l10n.bannedUser(widget.username));
      } else {
        AppSnack.show(
          context,
          modErrorText(result, context.l10n),
          actionLabel: context.l10n.retry,
          onAction: () => unawaited(_modBan(ban: true)),
        );
      }
    } else {
      final result = await modActions.unbanUser(
        widget.twitchAuth,
        channel,
        login: widget.username,
        userId: _targetUserId,
      );
      if (result.ok) widget.moderation?.removeBan(widget.username);
      if (!mounted) return;
      if (result.ok) {
        AppSnack.show(context, context.l10n.unbannedUser(widget.username));
      } else {
        AppSnack.show(
          context,
          modErrorText(result, context.l10n),
          actionLabel: context.l10n.retry,
          onAction: () => unawaited(_modBan(ban: false)),
        );
      }
    }
  }

  Future<void> _modWarn() async {
    final modActions = widget.modActions;
    final channel = widget.channel;
    if (modActions == null || channel == null) return;
    final reason = await showTextDialog(
      context,
      title: context.l10n.warnUserTitle(widget.username),
      label: context.l10n.reasonOptional,
      confirmLabel: context.l10n.warn,
      allowEmpty: true,
    );
    if (reason == null || !mounted) return;
    final result = await modActions.warnUser(
      widget.twitchAuth,
      channel,
      login: widget.username,
      userId: _targetUserId,
      reason: reason.isEmpty ? null : reason,
    );
    if (!mounted) return;
    if (result.ok) {
      AppSnack.show(context, context.l10n.warnedUser(widget.username));
    } else {
      AppSnack.show(
        context,
        modErrorText(result, context.l10n),
        actionLabel: context.l10n.retry,
        onAction: () => unawaited(_modWarn()),
      );
    }
  }

  Future<void> _clearSuspicious() async {
    final modActions = widget.modActions;
    final channel = widget.channel;
    if (modActions == null || channel == null) return;
    final result = await modActions.clearSuspiciousStatus(
      widget.twitchAuth,
      channel,
      login: widget.username,
      userId: _targetUserId,
    );
    if (result.ok) widget.moderation?.removeSuspicious(widget.username);
    if (!mounted) return;
    if (result.ok) {
      AppSnack.show(context, context.l10n.flagClearedFor(widget.displayName));
    } else {
      showModError(context, result);
    }
  }

  String _recordSubtitle(String? reason, String moderator) {
    final by = context.l10n.byModerator(moderator);
    if (reason != null && reason.isNotEmpty) return '"$reason" · $by';
    return by;
  }

  // Display-only moderation record: active ban/timeout, warning history,
  // and suspicious context. Empty hides the whole block.
  List<Widget> _recordTiles() {
    final moderation = widget.moderation;
    final liveBan = moderation?.banFor(widget.username);
    // A lapsed timeout is no longer an active record.
    final ban =
        liveBan != null &&
            (liveBan.expiresAt?.isAfter(moderation!.now()) ?? true)
        ? liveBan
        : null;
    final warnings = moderation?.warningsFor(widget.username) ?? const [];
    final suspicious = moderation?.suspiciousFor(widget.username);
    if (ban == null && warnings.isEmpty && suspicious == null) {
      return const [];
    }
    return [
      if (ban != null)
        ListTile(
          dense: true,
          visualDensity: VisualDensity.compact,
          leading: const Icon(Icons.gavel_outlined),
          title: Text(
            ban.expiresAt == null ? context.l10n.banned : context.l10n.timedOut,
          ),
          subtitle: Text(_recordSubtitle(ban.reason, ban.moderator)),
        ),
      if (warnings.isNotEmpty)
        ListTile(
          dense: true,
          visualDensity: VisualDensity.compact,
          leading: const Icon(Icons.warning_amber_outlined),
          title: Text(context.l10n.warningCount(warnings.length)),
          subtitle: Text(
            _recordSubtitle(warnings.first.reason, warnings.first.moderator),
          ),
        ),
      if (suspicious != null)
        ListTile(
          dense: true,
          visualDensity: VisualDensity.compact,
          leading: const Icon(Icons.shield_outlined),
          title: Text(_suspiciousTitle(suspicious.status)),
          subtitle: Text(_suspiciousSubtitle(suspicious)),
        ),
      const Divider(height: 1),
    ];
  }

  String _suspiciousTitle(String status) {
    final lower = status.toLowerCase();
    if (lower.contains('restrict')) return context.l10n.restrictedUser;
    if (lower.contains('monitor')) return context.l10n.monitoredUser;
    if (lower.isEmpty) return context.l10n.flaggedUser;
    return context.l10n.flaggedUserStatus(status);
  }

  String _suspiciousSubtitle(SuspiciousInfo info) {
    final parts = <String>[];
    final evasion = info.banEvasion;
    if (evasion != null && evasion.isNotEmpty && evasion != 'unknown') {
      parts.add(context.l10n.banEvasion(evasion));
    }
    if (info.sharedBanChannelIds.isNotEmpty) {
      final n = info.sharedBanChannelIds.length;
      parts.add(context.l10n.bannedInShared(n));
    }
    if (info.types.isNotEmpty) {
      parts.add(info.types.map((t) => t.replaceAll('_', ' ')).join(', '));
    }
    if (parts.isEmpty) return context.l10n.flagged;
    return parts.join(' · ');
  }

  Future<void> _mentionUser() async {
    widget.onClose();
    await Prefs.load();
    final username = widget.username;
    // Mention format preference: how name is inserted into compose box.
    final prefix = formatMention(Settings.mentionFormat.value, username);
    final text = widget.messageController.text;
    widget.messageController.text = '$prefix$text';
    widget.messageController.selection = TextSelection.fromPosition(
      TextPosition(offset: widget.messageController.text.length),
    );
    widget.focusNode.requestFocus();
  }

  Future<void> _blockUser() async {
    final userId = widget.userId ?? _profile?['id'] as String?;
    if (userId == null) {
      AppSnack.show(context, context.l10n.cannotBlockNoId);
      return;
    }
    final confirmed = await confirmDialog(
      context,
      title: context.l10n.blockUser,
      message: context.l10n.blockUserMessage(widget.displayName),
      confirmLabel: context.l10n.block,
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    // Offline or timed out, the request throws instead of returning false.
    final ok = await widget.twitchApi
        .blockUser(widget.twitchAuth, userId)
        .catchError((Object _) => false);
    if (!mounted) return;
    AppSnack.show(
      context,
      ok
          ? context.l10n.userBlocked(widget.displayName)
          : context.l10n.couldNotBlock(widget.twitchApi.friendlyLastError),
    );
    if (ok) widget.onUserBlocked?.call(widget.username);
    widget.onClose();
  }

  Future<void> _reportUser() async {
    final url = Uri.parse('https://twitch.tv/${widget.username}/report');
    final ok = await launchUrl(url, mode: LaunchMode.externalApplication);
    if (!ok && mounted) {
      AppSnack.show(context, context.l10n.couldNotOpenReport);
    }
  }

  List<Widget> _buildActionTiles() {
    final compact = layoutOverridesOf(context).horizontalSheetActions;
    final showMod = _showMod;
    final modActions = <SheetAction>[
      SheetAction(
        icon: Icons.timer_outlined,
        label: context.l10n.timeout,
        onTap: _modTimeout,
      ),
      SheetAction(
        icon: Icons.gavel_outlined,
        label: context.l10n.ban,
        onTap: () => _modBan(ban: true),
      ),
      SheetAction(
        icon: Icons.undo_outlined,
        label: context.l10n.unban,
        onTap: () => _modBan(ban: false),
      ),
      SheetAction(
        icon: Icons.warning_amber_outlined,
        label: context.l10n.warn,
        onTap: _modWarn,
      ),
      if (widget.moderation?.suspiciousFor(widget.username) != null)
        SheetAction(
          icon: Icons.visibility_off_outlined,
          label: context.l10n.clearFlag,
          onTap: _clearSuspicious,
        ),
    ];
    final userActions = <SheetAction>[
      SheetAction(
        icon: Icons.alternate_email,
        label: compact ? context.l10n.mention : context.l10n.mentionUser,
        onTap: _mentionUser,
      ),
      SheetAction(
        icon: Icons.chat_bubble_outline,
        label: compact ? context.l10n.whisper : context.l10n.whisperUser,
        onTap: () {
          widget.onClose();
          widget.onWhisperUser?.call();
        },
      ),
      SheetAction(
        icon: Icons.block,
        label: context.l10n.block,
        onTap: _blockUser,
      ),
      SheetAction(
        icon: Icons.flag_outlined,
        label: context.l10n.report,
        onTap: _reportUser,
      ),
    ];
    Widget block(List<SheetAction> actions) => compact
        ? SheetActionRow(actions: actions)
        : Column(
            mainAxisSize: MainAxisSize.min,
            children: _actionTiles(actions),
          );
    // Everything beyond the common actions lives behind More, like a message
    // menu's more sheet, so the card keeps one action block.
    final moreActions = <SheetAction>[
      if (widget.onOpenChannel != null)
        SheetAction(
          icon: Icons.live_tv_outlined,
          label: context.l10n.openChannel,
          onTap: _openChannel,
        ),
      if (showMod) ...modActions,
    ];
    final actions = [
      ...userActions,
      // One extra action gets its own row; a More step for a single tap is
      // just a second tap.
      if (moreActions.length == 1)
        moreActions.single
      else if (moreActions.isNotEmpty)
        SheetAction(
          icon: Icons.more_horiz,
          label: context.l10n.moreEllipsis,
          onTap: () => _showMoreActions(moreActions),
        ),
    ];
    return [if (showMod) ..._recordTiles(), block(actions)];
  }

  /// Closes the card first, then joins the channel on the next frame. A
  /// synchronous switch while the sheet route is popping can lose the focus.
  void _openChannel() {
    final open = widget.onOpenChannel;
    widget.onClose();
    if (open == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => open());
  }

  /// Opens this card's extra actions, the way a message menu's More does.
  void _showMoreActions(List<SheetAction> actions) {
    showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final action in actions)
                ListTile(
                  leading: Icon(action.icon),
                  title: Text(action.label),
                  onTap: () {
                    Navigator.pop(ctx);
                    // Let the More sheet leave first; the action may close
                    // the card, and popping both in one turn hits the wrong
                    // route while the sheet is still on top.
                    WidgetsBinding.instance.addPostFrameCallback(
                      (_) => action.onTap?.call(),
                    );
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  // Full layout keeps the vertical stack of dense list tiles.
  List<Widget> _actionTiles(List<SheetAction> actions) => [
    for (final action in actions)
      ListTile(
        dense: true,
        leading: Icon(action.icon),
        title: Text(action.label),
        onTap: action.onTap,
      ),
  ];
}
