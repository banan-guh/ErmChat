import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart' show FrameTiming, SchedulerBinding;
import 'package:material_ui/material_ui.dart';

import '../composer/composer_controller.dart';
import '../panels/threads.dart';
import '../services/notification_service.dart';
import '../services/recent_messages.dart';
import '../util/log.dart';
import '../widgets/broadcast_widgets.dart';
import 'channel_session.dart';

// UI half of channel membership: the tab list, selection index, tile cache,
// composer focus, and panel/search side effects. The non-UI rules live in
// `ChannelSession`; this adapter reacts to its notifier and never re-implements
// them.
class ChannelManager {
  ChannelManager({
    required this.session,
    required this.composer,
    required this.threads,
    required this.broadcastWidgets,
    required this.tileCache,
    required this.channelNotifier,
    required this.selectedTabIndex,
    required this.isMounted,
    required this.markDirty,
    required this.mutate,
    required this.closePanel,
    required this.atBottomNotifier,
    required this.disposeChannelNotifiers,
    required this.forgetAtBottomNotifier,
    required this.forgetSearch,
    required this.invalidateCaches,
    required this.notificationService,
    required this.mentionPush,
  }) {
    _lastSelectedChannel = session.selectedChannel();
    session.addListener(_onSessionChanged);
  }

  final ChannelSession session;
  final ComposerController composer;
  final ThreadPanels threads;
  final BroadcastWidgets broadcastWidgets;
  final Map<String, Map<String?, Widget>> tileCache;
  final ValueNotifier<List<String>> channelNotifier;
  final ValueNotifier<int> selectedTabIndex;
  final bool Function() isMounted;
  final VoidCallback markDirty;
  final void Function(void Function() fn) mutate;
  final Future<void> Function() closePanel;
  final ValueNotifier<bool> Function(String channel) atBottomNotifier;
  final void Function(String channel) disposeChannelNotifiers;
  final void Function(String channel) forgetAtBottomNotifier;
  final void Function(String channel) forgetSearch;
  final VoidCallback invalidateCaches;
  final NotificationService notificationService;
  final bool Function() mentionPush;

  // A remove that leaves the selection alone must not resync the tab index:
  // the original path leaves it untouched, and the visible highlight already
  // derives from the live channel list.
  bool _suppressSelectionSync = false;
  bool _focusAfterAdd = false;
  String? _lastSelectedChannel;

  void dispose() {
    session.removeListener(_onSessionChanged);
  }

  // Reacts to shell state only. Content and history notifiers repaint their
  // own rows without rebuilding the channel strip.
  void _onSessionChanged() {
    final names = List.of(session.channelNames);
    final previous = channelNotifier.value;
    final namesChanged = !listEquals(names, previous);
    final selected = session.selectedChannel();
    final selectionChanged = selected != _lastSelectedChannel;
    _lastSelectedChannel = selected;
    if (namesChanged) {
      for (final name in names) {
        if (!previous.contains(name)) atBottomNotifier(name).value = true;
      }
      channelNotifier.value = names;
    }
    if ((namesChanged || selectionChanged) && !_suppressSelectionSync) {
      if (selected != null) {
        final index = names.indexOf(selected);
        if (index >= 0) selectedTabIndex.value = index;
      }
    }
    final focusChanged = _focusAfterAdd;
    if (focusChanged) {
      _focusAfterAdd = false;
      composer.focus();
    }
    if (isMounted() && (namesChanged || selectionChanged || focusChanged)) {
      markDirty();
    }
  }

  void reorderChannels(List<String> reordered) {
    session.reorderChannels(reordered);
  }

  /// Joins [channelName]. False when the name is empty, already joined,
  /// mid-leave, or the channel cap is reached.
  Future<bool> addChannel(String channelName, {bool focus = true}) async {
    _focusAfterAdd = focus;
    final added = await session.addChannel(channelName, focus: focus);
    if (!added) _focusAfterAdd = false;
    return added;
  }

  /// Swaps [from] for [to] at the same tab position. False when [to] is
  /// empty, unchanged, or already joined.
  Future<bool> renameChannel(String from, String to) async {
    final name = to.trim().toLowerCase();
    final names = session.channelNames;
    final index = names.indexOf(from);
    if (index < 0 || name.isEmpty || names.contains(name)) return false;
    removeChannel(from);
    // The join registers the channel before its first await, so the reorder
    // lands in the same frame and the tab never shows at the end.
    final joined = session.addChannel(name, focus: true);
    final reordered = List.of(session.channelNames)
      ..remove(name)
      ..insert(index, name);
    session.reorderChannels(reordered);
    return joined;
  }

  void removeChannel(String channel) {
    _suppressSelectionSync = session.selectedChannel() != channel;
    final generation = session.beginRemove(channel);
    _suppressSelectionSync = false;

    broadcastWidgets.clearChannel(channel);
    // Same-frame cache clears first so no stale tile survives the unmount.
    tileCache.remove(channel);
    invalidateCaches();
    threads.forgetChannel(channel);

    // Channel disposal lands after the widgets listening to its notifiers
    // have unmounted. The generation guard skips disposal when a rejoin
    // recreated the channel before this callback ran.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!isMounted()) return;
      if (!session.finalizeRemove(channel, generation)) return;
      // After the next channel is selected, so the search field syncs to it.
      forgetSearch(channel);
      disposeChannelNotifiers(channel);
      forgetAtBottomNotifier(channel);
      // The kernel drops the channel a frame after the strip last rebuilt;
      // without this the tab stays until some unrelated rebuild.
      markDirty();
    });
  }

  // Single selection commit for BOTH entry points (swipe-tick focus and
  // settle/tab-tap). Whichever lands first owns the side effects; the shared
  // guard makes the second one a no-op, so bookkeeping runs exactly once per
  // real switch regardless of gesture timing.
  void commitChannelSelection(int index, {required bool rebuild}) {
    final names = session.channelNames;
    if (index < 0 || index >= names.length) return;
    final channel = names[index];
    if (session.selectedChannel() == channel) return;
    final sync = Stopwatch()..start();
    unawaited(closePanel());
    var clearedUnread = 0;
    void mutate() {
      clearedUnread = session.selectChannel(channel) ?? 0;
      _lastSelectedChannel = channel;
      composer.refreshCooldown();
      threads.clearOpenThread();
      composer.onChannelChanged();
    }

    if (rebuild) {
      this.mutate(mutate);
    } else {
      mutate();
      // Focus changes (swipes) skip the setState path, so bump the bell's
      // notifier directly to refresh the badge color.
      if (clearedUnread > 0) session.touchMentions();
    }
    if (clearedUnread > 0 && mentionPush()) {
      unawaited(notificationService.clearMentionNotifications(channel));
    }
    selectedTabIndex.value = index;
    JankLog.note('switch $channel');
    session.focusChannel(channel);
    _probeSwitchFrames(channel, sync.elapsedMilliseconds);
  }

  // Debug probe for the frames after a switch: a swipe that misses one frame
  // should name whether the cost was UI build, raster, or the settle work.
  // One probe at a time; a newer switch restarts it.
  void Function(List<FrameTiming>)? _switchTimings;
  Timer? _switchProbeTimer;
  int _switchFrames = 0;
  int _switchMiss16 = 0;
  int _switchMiss33 = 0;
  int _switchWorst = 0;
  int _switchWorstBuild = 0;
  int _switchWorstRaster = 0;

  void _probeSwitchFrames(String channel, int syncMs) {
    if (!debugLogEnabled) return;
    final binding = SchedulerBinding.instance;
    final old = _switchTimings;
    if (old != null) binding.removeTimingsCallback(old);
    _switchProbeTimer?.cancel();
    _switchFrames = _switchMiss16 = _switchMiss33 = _switchWorst = _switchWorstBuild = _switchWorstRaster = 0;
    void onTimings(List<FrameTiming> timings) {
      for (final t in timings) {
        final span = t.totalSpan.inMilliseconds;
        final build = t.buildDuration.inMilliseconds;
        final raster = t.rasterDuration.inMilliseconds;
        _switchFrames++;
        if (span > 16) _switchMiss16++;
        if (span > 33) _switchMiss33++;
        if (span > _switchWorst) _switchWorst = span;
        if (build > _switchWorstBuild) _switchWorstBuild = build;
        if (raster > _switchWorstRaster) _switchWorstRaster = raster;
      }
    }

    _switchTimings = onTimings;
    binding.addTimingsCallback(onTimings);
    _switchProbeTimer = Timer(const Duration(milliseconds: 1200), () {
      binding.removeTimingsCallback(onTimings);
      _switchTimings = null;
      _switchProbeTimer = null;
      logDebug(
        '[switch] $channel sync=${syncMs}ms frames=$_switchFrames '
        'miss16=$_switchMiss16 miss33=$_switchMiss33 '
        'worst=${_switchWorst}ms build=$_switchWorstBuild raster=$_switchWorstRaster',
        persist: false,
      );
    });
  }

  // Retroactive mention scan: runs once on login.
  void scanHistoryForMentions() => session.scanHistoryForMentions();

  void rearmMentionScan() => session.rearmMentionScan();

  void truncateChannel(String channel) => session.truncateChannel(channel);

  /// Starts [channel]'s history if its page has not been shown yet.
  void ensureBackfill(String channel) => session.ensureBackfill(channel);

  Future<void> loadChannels() => session.loadChannels();

  Future<void> loadRecentMessagesConfig() => session.loadRecentMessagesConfig();

  void setRecentMessagesMode(RecentMessagesConfig config) {
    session.setRecentMessagesMode(config);
    markDirty();
  }
}
