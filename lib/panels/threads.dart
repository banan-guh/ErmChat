import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../chat/channel/threads.dart';
import '../chat/chat.dart';
import '../composer/composer_controller.dart';
import '../l10n/l10n.dart';
import '../models/twitch_message.dart';
import '../services/archive_reader.dart';
import '../services/archive_store.dart';
import '../services/saved_threads_store.dart';
import '../util/log.dart';
import '../util/settings.dart';
import '../widgets/tabbed_layout.dart';
import '../widgets/seven_tv_paint_service.dart';
import '../sheets/message_menu.dart';
import '../sheets/user_sheet.dart';
import '../util/thread_utils.dart';
import '../util/timestamp_formatter.dart';
import '../widgets/chat_view.dart';
import '../widgets/message_builder.dart';
import '../widgets/panel_manager.dart';
import '../widgets/tab_drag_focus.dart';
import '../widgets/thread_graph.dart' as thread_graph;
import '../widgets/island_metrics.dart';

// Thread view, dashboard, saved threads: data, verbs, panel builders.
class ThreadPanels {
  ThreadPanels({
    required this.panelManager,
    required this.chat,
    required this.threadsTab,
    required this.composer,
    required this.messageBuilder,
    required this.userSheets,
    required this.menus,
    required this.selectedChannel,
    required this.isMounted,
    required this.markDirty,
    required this.switchChannelTo,
    required this.showNotice,
    required this.showTimestamps,
    required this.timestampFormat,
    required this.chatFontSize,
    required this.checkeredMessages,
    required this.highlightOpacity,
    required this.lineSeparator,
    required this.sharedChatMode,
    required this.namePaintService,
    required this.copyMessage,
    required this.strings,
    this.archiveReader,
    this.emotesVersion,
    Future<ArchiveStore?>? archiveStore,
  }) : savedThreads = SavedThreadsStore(store: archiveStore) {
    panelManager.onOpenThreadChanged = syncPinnedThread;
  }

  final PanelManager panelManager;
  final Chat chat;
  final TabController Function() threadsTab;
  final ComposerController composer;
  final MessageBuilder messageBuilder;
  final UserSheets userSheets;
  final MessageMenus menus;
  final String? Function() selectedChannel;
  final bool Function() isMounted;
  final VoidCallback markDirty;
  final void Function(int index) switchChannelTo;
  final void Function(String text) showNotice;
  final bool Function() showTimestamps;
  final String Function() timestampFormat;
  final double Function() chatFontSize;
  final bool Function() checkeredMessages;
  final double Function() highlightOpacity;
  final bool Function() lineSeparator;
  final String Function() sharedChatMode;
  final SevenTvPaintService? Function() namePaintService;
  final void Function(TwitchMessage msg) copyMessage;

  /// Strings in the app language for notices raised outside a build.
  final AppLocalizations Function() strings;

  final SavedThreadsStore savedThreads;

  /// The archive's thread index, when the archive opened.
  final ArchiveReader? archiveReader;

  /// Emote catalog version, forwarded to the Thread tab for partial healing.
  final ValueListenable<int>? emotesVersion;

  /// Active threads read from the archive, with the channel they cover.
  List<ArchivedThreadRow> _archiveActive = const [];
  String? _archiveActiveChannel;
  bool _archiveActiveLoading = false;
  bool _archiveActiveReady = false;
  bool _archiveActiveDirty = false;

  /// Open thread's archived replies, oldest first, keyed by channel and root.
  String? _archivedThreadKey;
  List<TwitchMessage> _archivedThreadRows = const [];
  int _archivedThreadLoad = 0;

  static const activeThreadWindow = threadReplyWindow;
  static const activeThreadLimit = 50;

  final threadLastSeen = <String, DateTime>{};
  final threadsListVersion = ValueNotifier(0);
  final threadMsgCount = ValueNotifier(0);
  final threadAtBottom = ValueNotifier(true);
  final threadPanelScrollCtrl = ScrollController();

  /// Thread tab's root. Outlives [PanelManager.openThreadRoot], which closes
  /// and switches clear so sends never reply into a thread.
  TwitchMessage? _lastThreadRoot;

  /// Bumped when a show verb reopens the sheet; the tab view stays built
  /// while closed, so it remounts instead of sliding.
  int _openCount = 0;

  /// Half-drag focus: crossings report at 50%, settle syncs on tab change.
  late final tabDragFocus = TabDragFocus(tab: threadsTab, onFocusChanged: _onThreadsFocus);

  /// Composer gating reads this so reply unlocks at the 50% crossing.
  int get effectiveThreadsTab => tabDragFocus.effectiveIndex;

  /// Panel close hook: drop a stranded drag focus.
  void onThreadsClosed() => tabDragFocus.reset();

  void dispose() {
    tabDragFocus.dispose();
    threadsListVersion.dispose();
    threadMsgCount.dispose();
    threadAtBottom.dispose();
    threadPanelScrollCtrl.dispose();
  }

  // Walk the reply-parent chain to the root, with cycle detection.
  TwitchMessage? findThreadRoot(TwitchMessage msg) {
    return thread_graph.findThreadRoot(msg, messagesFor: (c) => chat.channelFor(c)?.messages.items);
  }

  // Clear the open thread without touching the panel.
  void clearOpenThread() => panelManager.openThreadRoot = null;

  // Hold the on-screen thread in the store; release when none is open.
  void syncPinnedThread() {
    for (final name in chat.names) {
      chat.channelFor(name)?.threads.clearPinned();
    }
    final root = panelManager.openThreadRoot;
    final channel = root?.channel;
    final id = root == null ? null : (root.replyThreadRootId ?? root.messageId);
    if (channel != null && id != null) {
      chat.channelFor(channel)?.threads.pin(id);
    }
  }

  // Drop thread state for a departed channel; saved bookmarks survive.
  void forgetChannel(String channel) {
    threadLastSeen.removeWhere((k, _) => k.startsWith('$channel:'));
    _syncedHead.remove(channel);
    if (panelManager.openThreadRoot?.channel == channel) {
      panelManager.openThreadRoot = null;
    }
    if (_lastThreadRoot?.channel == channel) _lastThreadRoot = null;
    if (_lastThreadRoot == null) {
      _setThreadRows(const []);
    }
    if (panelManager.threadChannel == channel) {
      panelManager.threadChannel = null;
    }
  }

  Future<void> showThreadView(TwitchMessage rootMsg, {bool switchChannel = true}) async {
    final channel = rootMsg.channel;
    if (channel == null) return;
    // The picked row may be a reply; follow the real root when held.
    final askedId = rootMsg.replyThreadRootId ?? rootMsg.messageId;
    final root = askedId == null ? rootMsg : (resolveThreadRootMessage(channel, askedId) ?? rootMsg);
    // Dashboard picks swap in place; reopen only when closed or moved.
    final inPlace =
        panelManager.activePanel == OverlayPanel.thread &&
        !panelManager.emoteSheetOpen &&
        (!switchChannel || selectedChannel() == channel);
    if (!inPlace) {
      await panelManager.closePanel();
      if (!isMounted()) return;
    }
    tabDragFocus.reset();
    if (switchChannel && selectedChannel() != channel) {
      final idx = chat.names.indexOf(channel);
      if (idx >= 0) switchChannelTo(idx);
    }
    if (!isMounted()) return;
    final rootId = root.replyThreadRootId ?? root.messageId;
    if (rootId != null) {
      // Saved log reads on open; sheet stays hidden until it lands.
      await savedThreads.ensureMessages(channel, rootId);
      if (!isMounted()) return;
    }
    panelManager.activePanel = OverlayPanel.thread;
    panelManager.openThreadRoot = root;
    _lastThreadRoot = root;
    markDirty();
    panelManager.threadChannel = channel;
    _setThreadRows(computeThreadMessages());
    threadMsgCount.value++;
    unawaited(_loadArchivedThread(force: true));
    if (rootId != null) {
      threadLastSeen['$channel:$rootId'] = DateTime.now();
      threadsListVersion.value++;
    }
    // Jump, don't animate: the panel opens on the Thread tab, so animateTo
    // would flash the strip; jumpTo swallows travel updates.
    if (!inPlace) _openCount++;
    tabDragFocus.jumpTo(0);
    if (inPlace) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (isMounted()) {
        panelManager.animateRatio(
          panelManager.threadSheetRatio,
          0.0,
          PanelManager.fullHeightFraction,
          PanelManager.sheetAnimDuration,
        );
      }
    });
  }

  // Open the dashboard without dropping the open thread; Thread keeps rows.
  Future<void> showThreadsDashboard({int tab = 1}) async {
    // A closed panel dropped its root; the last thread still owns the rows.
    final wasOpen = panelManager.openThreadRoot != null;
    final prevRoot = panelManager.openThreadRoot ?? _lastThreadRoot;
    final prevMsgs = List.of(panelManager.threadMessages);
    final prevChannel = panelManager.threadChannel;
    await panelManager.closePanel();
    if (!isMounted()) return;
    tabDragFocus.reset();
    composer.unfocus();
    panelManager.activePanel = OverlayPanel.thread;
    // closePanel clears the root; restore it so the Thread tab survives.
    // Active stays per selected channel.
    panelManager.openThreadRoot = prevRoot;
    _setThreadRows(prevMsgs);
    if (!wasOpen && prevRoot != null) {
      // Rows froze while closed; catch up, keeping old rows if forgotten.
      final fresh = computeThreadMessages();
      if (fresh.isNotEmpty) _setThreadRows(fresh);
    }
    panelManager.threadChannel = prevRoot?.channel ?? prevChannel ?? selectedChannel();
    if (prevRoot != null && prevRoot.channel != null) {
      unawaited(_loadArchivedThread());
    }
    if (tab.clamp(0, 2) == 1) _loadActiveThreads();
    // Same no-flash jump as showThreadView; jumpTo swallows travel updates.
    _openCount++;
    tabDragFocus.jumpTo(tab.clamp(0, 2));
    threadsListVersion.value++;
    markDirty();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (isMounted()) {
        panelManager.animateRatio(
          panelManager.threadSheetRatio,
          0.0,
          PanelManager.fullHeightFraction,
          PanelManager.sheetAnimDuration,
        );
      }
    });
  }

  Future<void> loadSaved() async {
    try {
      await savedThreads.load();
      syncSavedKeys();
      if (isMounted()) threadsListVersion.value++;
    } catch (_) {
      // Corrupt storage never blocks startup; dashboard just starts empty.
    }
  }

  Future<void> persistSaved() async {
    try {
      await savedThreads.flush();
    } catch (_) {
      // Best effort; the in-memory list still works for the session.
    }
  }

  void syncSavedKeys() {
    final globalKeys = savedThreads.keys;
    for (final name in chat.names) {
      chat.channelFor(name)?.threads.syncSavedKeys(name, globalKeys);
    }
  }

  /// Newest mirrored buffer row per channel; live bumps walk only above it.
  final Map<String, TwitchMessage> _syncedHead = {};

  // Mirror fresh rows into saved threads. [newOnly] stops at the head for
  // live inserts; history merges pass false for a full pass.
  void syncSavedWithChannel(String channel, {bool newOnly = false}) {
    if (!savedThreads.hasChannel(channel)) {
      _syncedHead.remove(channel);
      return;
    }
    final msgs = chat.channelFor(channel)?.messages.items;
    if (msgs == null || msgs.isEmpty) return;
    final head = newOnly ? _syncedHead[channel] : null;
    _syncedHead[channel] = msgs.first;
    var appended = false;
    for (final m in msgs) {
      if (identical(m, head)) break;
      if (m.isSystem) continue;
      if (savedThreads.appendMessage(m)) appended = true;
    }
    if (appended) {
      unawaited(persistSaved());
      // Dashboard lists are the only readers; closed panels take no bumps.
      if (panelManager.activePanel == OverlayPanel.thread) {
        threadsListVersion.value++;
      }
    }
  }

  /// Active roots from the archive, merged with live. In-flight reads keep
  /// the request pending, so a burst costs one more query.
  void _loadActiveThreads() {
    final channel = selectedChannel() ?? panelManager.threadChannel;
    if (channel == null) return;
    final reader = archiveReader;
    if (reader == null) {
      _archiveActive = const [];
      _archiveActiveChannel = channel;
      _archiveActiveReady = true;
      threadsListVersion.value++;
      return;
    }
    if (_archiveActiveLoading) {
      _archiveActiveDirty = true;
      return;
    }
    _archiveActiveLoading = true;
    _archiveActiveReady = false;
    _archiveActiveChannel = channel;
    threadsListVersion.value++;
    unawaited(_fetchActiveThreads(channel, reader));
  }

  Future<void> _fetchActiveThreads(String channel, ArchiveReader reader) async {
    var threads = <ArchivedThreadRow>[];
    try {
      threads = await reader.recentThreads(
        channel,
        DateTime.now().subtract(activeThreadWindow),
        limit: activeThreadLimit,
      );
    } catch (e) {
      logDebug('[Threads] archive active list failed: $e');
    }
    if (!isMounted()) return;
    _archiveActiveLoading = false;
    _archiveActiveReady = true;
    _archiveActive = threads;
    _archiveActiveChannel = channel;
    threadsListVersion.value++;
    if (_archiveActiveDirty) {
      _archiveActiveDirty = false;
      _loadActiveThreads();
    }
  }

  /// Open thread's archived replies, rebuilding from live, saved, archive.
  Future<void> _loadArchivedThread({bool force = false}) async {
    final root = panelManager.openThreadRoot ?? _lastThreadRoot;
    final channel = root?.channel;
    final rootId = root?.replyThreadRootId ?? root?.messageId;
    final reader = archiveReader;
    if (reader == null || channel == null || rootId == null) return;
    final key = '$channel:$rootId';
    if (!force && _archivedThreadKey == key) {
      _showThreadRows(key);
      return;
    }
    final token = ++_archivedThreadLoad;
    var rows = const <TwitchMessage>[];
    try {
      rows = await reader.threadRows(channel, rootId);
    } catch (e) {
      logDebug('[Threads] archive thread failed: $e');
    }
    if (token != _archivedThreadLoad || !isMounted()) return;
    _archivedThreadKey = key;
    _archivedThreadRows = rows;
    await _adoptArchivedRoot(rows);
    if (token != _archivedThreadLoad || !isMounted()) return;
    _showThreadRows(key);
  }

  /// Open on the archive's root row when no buffer or saved row holds it.
  Future<void> _adoptArchivedRoot(List<TwitchMessage> rows) async {
    final open = panelManager.openThreadRoot;
    final channel = open?.channel;
    final rootId = open?.replyThreadRootId ?? open?.messageId;
    if (open == null || channel == null || rootId == null) return;
    if (resolveThreadRootMessage(channel, rootId) != null) return;
    final real = rows.where((m) => m.messageId == rootId).firstOrNull;
    if (real != null) {
      panelManager.openThreadRoot = real;
      _lastThreadRoot = real;
      return;
    }
    // A stub already carries the root id, so keep it over a reply header and
    // borrow the archived color when it has none.
    if (open.messageId == rootId) {
      open.color ??= await _archivedColor(channel, open.login);
      return;
    }
    final header = _archivedRoot(channel, rootId, rows);
    if (header == null) return;
    header.color = await _archivedColor(channel, header.login);
    panelManager.openThreadRoot = header;
    _lastThreadRoot = header;
  }

  /// The archived name color of [login], when the archive opened and knows it.
  Future<String?> _archivedColor(String channel, String login) async {
    final reader = archiveReader;
    if (reader == null || login.isEmpty) return null;
    try {
      return await reader.colorForLogin(channel, login);
    } catch (e) {
      logDebug('[Threads] archive color failed: $e');
      return null;
    }
  }

  /// ChatView keeps its built list, so new rows go into it, not a copy.
  void _setThreadRows(List<TwitchMessage> rows) {
    panelManager.threadMessages
      ..clear()
      ..addAll(rows);
  }

  void _showThreadRows(String key) {
    final root = panelManager.openThreadRoot;
    if (root == null) return;
    final openKey = '${root.channel}:${root.replyThreadRootId ?? root.messageId}';
    if (openKey != key) return;
    _setThreadRows(computeThreadMessages());
    threadMsgCount.value++;
    threadsListVersion.value++;
  }

  /// Root row from the archive when its block holds a reply, else a header
  /// from the first reply for roots lost to eviction.
  TwitchMessage? _archivedRoot(String channel, String rootId, List<TwitchMessage> rows) {
    final real = rows.where((m) => m.messageId == rootId).firstOrNull;
    if (real != null) return real;
    if (rows.isEmpty) return null;
    final first = rows.first;
    return TwitchMessage(
      login: first.replyToUser ?? '',
      displayName: first.replyToUser ?? '',
      text: first.replyToText ?? '',
      messageId: rootId,
      channel: channel,
      timestamp: first.timestamp.subtract(const Duration(milliseconds: 1)),
    );
  }

  // Refresh the open thread or, with none selected, tick the Active list.
  void refreshOnData(String? changedChannel) {
    if (panelManager.activePanel != OverlayPanel.thread) return;
    final openRoot = panelManager.openThreadRoot;
    if (openRoot != null) {
      // Skip unless the message belongs to the open thread's channel.
      if (changedChannel != null && changedChannel != openRoot.channel) return;
      panelManager.threadChannel = openRoot.channel;
      _setThreadRows(computeThreadMessages());
      threadMsgCount.value++;
      // Watching the Thread tab marks it seen, clearing the unread row.
      if (effectiveThreadsTab == 0) {
        final channel = openRoot.channel;
        final rootId = openRoot.replyThreadRootId ?? openRoot.messageId;
        if (channel != null && rootId != null) {
          threadLastSeen['$channel:$rootId'] = DateTime.now();
        }
      }
      threadsListVersion.value++;
    } else {
      // Dashboard open without a thread selected: Active still moves.
      if (changedChannel != null &&
          changedChannel != selectedChannel() &&
          changedChannel != panelManager.threadChannel) {
        return;
      }
      if (effectiveThreadsTab == 1) {
        _loadActiveThreads();
      } else {
        threadsListVersion.value++;
      }
    }
  }

  String? threadRootIdOf(TwitchMessage msg) => msg.replyThreadRootId ?? msg.messageId;

  // Resolve the root so bookmarks snapshot root author/text, not the reply.
  TwitchMessage? resolveThreadRootMessage(String channel, String rootId) {
    final indexed = chat.channelFor(channel)?.threads.threadFor(rootId);
    if (indexed != null) {
      for (final m in indexed) {
        if (m.messageId == rootId) return m;
      }
    }
    final buffered = chat.channelFor(channel)?.messages.items;
    if (buffered != null) {
      for (final m in buffered) {
        if (m.messageId == rootId) return m;
      }
    }
    final logged = savedThreads.messagesFor(channel, rootId);
    for (final m in logged) {
      if (m.messageId == rootId) return m;
    }
    return null;
  }

  // Newest message by timestamp; insertion order is not a sort contract.
  TwitchMessage? newestThreadMessage(List<TwitchMessage> msgs) {
    if (msgs.isEmpty) return null;
    var best = msgs.first;
    for (final m in msgs.skip(1)) {
      if (m.timestamp.isAfter(best.timestamp)) best = m;
    }
    return best;
  }

  void toggleSaveThread(TwitchMessage rootMsg) {
    final channel = rootMsg.channel?.toLowerCase();
    final rootId = threadRootIdOf(rootMsg);
    if (channel == null || rootId == null) return;
    final resolved = resolveThreadRootMessage(channel, rootId) ?? rootMsg;
    final willEvict = !savedThreads.isSaved(channel, rootId) && savedThreads.threads.length >= maxSavedThreads;
    final fullLog = computeThreadMessagesFor(channel, rootId);
    final saved = savedThreads.toggle(
      SavedThread.fromMessage(resolved, rootId),
      fullLog.isEmpty ? [resolved] : fullLog,
    );
    syncSavedKeys();
    unawaited(persistSaved());
    threadsListVersion.value++;
    if (isMounted()) {
      markDirty();
      showNotice(saved ? (willEvict ? strings().threadSavedEvicted : strings().threadSaved) : strings().threadUnsaved);
    }
  }

  // Full log for a thread key: live first, then the persisted log for saved
  // threads (dedup by id). Used at save time and offline.
  List<TwitchMessage> computeThreadMessagesFor(String channel, String rootId) {
    final seen = <String>{};
    final out = <TwitchMessage>[];
    void add(TwitchMessage m) {
      final id = m.messageId;
      if (id != null) {
        if (!seen.add(id)) return;
      }
      out.add(m);
    }

    final live = chat.channelFor(channel)?.threads.threadFor(rootId);
    if (live != null) {
      for (final m in live) {
        add(m);
      }
    } else {
      final buffered = chat.channelFor(channel)?.messages.items;
      if (buffered != null) {
        final parentOf = <String, String>{};
        for (final m in buffered) {
          if (m.replyToParentId != null && m.messageId != null) {
            parentOf[m.messageId!] = m.replyToParentId!;
          }
        }
        for (final m in buffered) {
          if (threadKeyFor(m, parentOf) == rootId) add(m);
        }
      }
    }
    if (savedThreads.isSaved(channel, rootId)) {
      for (final m in savedThreads.messagesFor(channel, rootId)) {
        add(m);
      }
    }
    if (_archivedThreadKey == '$channel:$rootId') {
      for (final m in _archivedThreadRows) {
        add(m);
      }
    }
    out.sort((a, b) => b.timestamp.compareTo(a.timestamp));
    return out;
  }

  Future<void> openActiveThread(ThreadSummary summary, String channel) async {
    final msgs = chat.channelFor(channel)?.threads.threadFor(summary.rootId);
    var target = summary.root;
    target ??= msgs?.firstOrNull;
    target ??= resolveThreadRootMessage(channel, summary.rootId);
    if (target == null) {
      // Root left the buffers; replies still carry its author and text.
      final reader = archiveReader;
      if (reader == null) {
        showNotice(strings().threadUnavailable);
        return;
      }
      try {
        final rows = await reader.threadRows(channel, summary.rootId);
        if (!isMounted()) return;
        target = _archivedRoot(channel, summary.rootId, rows);
      } catch (e) {
        logDebug('[Threads] archive open failed: $e');
      }
      if (target == null) {
        showNotice(strings().threadUnavailable);
        return;
      }
    }
    await showThreadView(target);
  }

  void openSavedThread(SavedThread entry) {
    // Saved threads open offline, with no switch when the channel is gone.
    final joined = chat.contains(entry.channel);
    final target =
        resolveThreadRootMessage(entry.channel, entry.rootId) ??
        TwitchMessage(
          login: entry.login.isNotEmpty ? entry.login : 'thread',
          displayName: entry.author.isNotEmpty ? entry.author : entry.login,
          text: '',
          messageId: entry.rootId,
          channel: entry.channel,
        );
    unawaited(showThreadView(target, switchChannel: joined));
  }

  List<TwitchMessage> computeThreadMessages() {
    final root = panelManager.openThreadRoot;
    final channel = root?.channel;
    final rootId = root == null ? null : (root.replyThreadRootId ?? root.messageId);
    final live = thread_graph.computeThreadMessages(
      openThreadRoot: root,
      messagesFor: (c) => chat.channelFor(c)?.messages.items,
      threadFor: (ch, rootId) => chat.channelFor(ch)?.threads.threadFor(rootId),
    );
    // Saved threads merge the persisted log so the view survives eviction.
    // Live rows win id conflicts.
    final saved = channel != null && rootId != null && savedThreads.isSaved(channel, rootId)
        ? savedThreads.messagesFor(channel, rootId)
        : const <TwitchMessage>[];
    final archived = channel != null && rootId != null && _archivedThreadKey == '$channel:$rootId'
        ? _archivedThreadRows
        : const <TwitchMessage>[];
    return mergeThreadMessages(live: live, saved: saved, archived: archived, root: root);
  }

  void onThreadsTabChanged() {
    if (threadsTab().indexIsChanging) return;
    tabDragFocus.syncFromController();
  }

  void _onThreadsFocus(int index) {
    if (index == 1) _loadActiveThreads();
    if (index == 0) unawaited(_loadArchivedThread());
    // Returning to the Thread tab marks the open thread seen.
    if (index == 0 && panelManager.openThreadRoot != null) {
      final channel = panelManager.openThreadRoot!.channel;
      final rootId = panelManager.openThreadRoot!.replyThreadRootId ?? panelManager.openThreadRoot!.messageId;
      if (channel != null && rootId != null) {
        threadLastSeen['$channel:$rootId'] = DateTime.now();
        threadsListVersion.value++;
      }
    }
    // Crossings rebuild through notifiers; settle keeps the full rebuild.
    if (tabDragFocus.dragFocus.value == null) markDirty();
  }

  bool isThreadUnread(String channel, ThreadSummary summary) {
    final seen = threadLastSeen['$channel:${summary.rootId}'];
    if (seen == null) return true;
    return summary.lastActivity.isAfter(seen);
  }

  Widget threadPanel(
    BuildContext context, {
    required Widget Function({
      required bool offstage,
      required ValueNotifier<double> ratio,
      required Widget header,
      required Widget body,
    })
    overlaySheet,
    required VoidCallback closePanel,
  }) {
    return overlaySheet(
      offstage: panelManager.activePanel != OverlayPanel.thread,
      ratio: panelManager.threadSheetRatio,
      header: panelHeader(
        leading: IconButton(icon: const Icon(Icons.arrow_back), tooltip: context.l10n.back, onPressed: closePanel),
        tabs: TabBar(
          controller: threadsTab(),
          // Offsets the leading button so the tabs center on the screen.
          padding: const EdgeInsets.only(right: 40),
          // Three tabs in the mentions-width island: center the strip and
          // scroll instead of clipping on narrow phones.
          isScrollable: true,
          tabAlignment: TabAlignment.center,
          dividerHeight: 0,
          tabs: [
            Tab(text: context.l10n.tabThread),
            Tab(text: context.l10n.tabActive),
            Tab(text: context.l10n.tabSaved),
          ],
        ),
      ),
      body: NotificationListener<ScrollNotification>(
        onNotification: tabDragFocus.onNotification,
        child: TabBarView(
          key: ValueKey(_openCount),
          controller: threadsTab(),
          physics: panelPagePhysics(Settings.fastChannelSnap.value),
          children: [
            ChatView(
              key: const ValueKey('thread_panel'),
              hides: chat.filter.hides,
              channel: panelManager.threadChannel ?? '',
              messages: panelManager.threadMessages,
              emotesVersion: emotesVersion,
              atBottomNotifier: threadAtBottom,
              messageNotifier: threadMsgCount,
              scrollController: threadPanelScrollCtrl,
              messageBuilder: messageBuilder,
              showTimestamp: showTimestamps(),
              timestampFormat: timestampFormat(),
              chatFontScale: chatFontSize() / 14.0,
              checkeredMessages: checkeredMessages(),
              highlightOpacity: highlightOpacity(),
              lineSeparator: lineSeparator(),
              sharedChatMode: sharedChatMode(),
              paintService: namePaintService(),
              onShowUserProfile: (ctx, login, userId, {displayName}) =>
                  userSheets.showUserProfile(ctx, login, userId, displayName: displayName),
              onShowMessageMenu: (ctx, msg) => menus.showPanelMessageMenu(ctx, msg),
              onCopyMessage: copyMessage,
              onInsertMention: (text) {
                composer.insertTextAtCursor(text);
                composer.focus();
              },
              showReplyIndicators: false,
              emptyText: context.l10n.noMessagesFound,
            ),
            _activeThreadsList(context),
            _savedThreadsList(context),
          ],
        ),
      ),
    );
  }

  Widget _activeThreadsList(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: threadsListVersion,
      builder: (context, _, _) {
        final channel = selectedChannel() ?? panelManager.threadChannel;
        if (channel == null) {
          return Center(child: Text(context.l10n.joinChannelForThreads));
        }
        final liveThreads = chat.channelFor(channel)?.threads.activeThreads() ?? const <ThreadSummary>[];
        final archived = _archiveActiveReady && _archiveActiveChannel == channel ? _archiveActive : null;
        if (archived == null && _archiveActiveLoading) {
          return const Center(child: CircularProgressIndicator());
        }
        final threads = mergeActiveThreads(liveThreads, archived ?? const [], DateTime.now());
        if (threads.isEmpty) {
          return Center(child: Text(context.l10n.noActiveThreads));
        }
        final theme = Theme.of(context);
        return ListView.builder(
          padding: EdgeInsets.zero,
          itemCount: threads.length + 1,
          itemBuilder: (context, i) {
            if (i == threads.length) return const IslandSpacer();
            final summary = threads[i];
            final unread = isThreadUnread(channel, summary);
            // Orphans have no root; show the newest reply to name the thread.
            final live = chat.channelFor(channel)?.threads.threadFor(summary.rootId);
            final display = summary.root ?? (live == null ? null : newestThreadMessage(live));
            final author = display != null
                ? (display.displayName.isNotEmpty ? display.displayName : display.login)
                : summary.previewAuthor.isNotEmpty
                ? summary.previewAuthor
                : context.l10n.thread;
            final preview = display != null ? display.text : summary.previewText;
            final saved = savedThreads.isSaved(channel, summary.rootId);
            // Archive-preview roots save without opening the thread.
            final saveTarget =
                display ??
                (summary.previewText.isEmpty
                    ? null
                    : TwitchMessage(
                        login: summary.previewAuthor,
                        displayName: summary.previewAuthor,
                        text: summary.previewText,
                        messageId: summary.rootId,
                        channel: channel,
                        timestamp: summary.lastActivity,
                      ));
            return ListTile(
              leading: const Icon(Icons.forum),
              title: Text(
                preview.isEmpty ? author : '$author: $preview',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: unread ? FontWeight.w600 : FontWeight.normal,
                  color: unread ? theme.colorScheme.onSurface : null,
                ),
              ),
              subtitle: Text(
                '${context.l10n.replyCount(summary.replyCount)}'
                ' · ${formatTimestamp(summary.lastActivity, timestampFormat())}',
              ),
              trailing: saveTarget == null
                  ? null
                  : IconButton(
                      icon: Icon(saved ? Icons.bookmark : Icons.bookmark_border),
                      tooltip: saved ? context.l10n.unsaveThread : context.l10n.saveThread,
                      onPressed: () => toggleSaveThread(saveTarget),
                    ),
              onTap: () => openActiveThread(summary, channel),
            );
          },
        );
      },
    );
  }

  Widget _savedThreadsList(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: threadsListVersion,
      builder: (context, _, _) {
        final saved = savedThreads.threads;
        if (saved.isEmpty) {
          return Center(child: Text(context.l10n.noSavedThreads));
        }
        return ListView.builder(
          padding: EdgeInsets.zero,
          itemCount: saved.length + 1,
          itemBuilder: (context, i) {
            if (i == saved.length) return const IslandSpacer();
            final entry = saved[i];
            return ListTile(
              leading: const Icon(Icons.bookmark),
              title: Text(
                entry.preview.isEmpty ? entry.author : '${entry.author}: ${entry.preview}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text('#${entry.channel}'),
              trailing: IconButton(
                icon: const Icon(Icons.bookmark),
                tooltip: context.l10n.unsaveThread,
                onPressed: () => unsaveThread(entry),
              ),
              onTap: () => openSavedThread(entry),
            );
          },
        );
      },
    );
  }

  void unsaveThread(SavedThread entry) {
    savedThreads.remove(entry.channel, entry.rootId);
    syncSavedKeys();
    unawaited(persistSaved());
    threadsListVersion.value++;
    if (isMounted()) {
      markDirty();
      showNotice(strings().threadUnsaved);
    }
  }
}

/// Archive roots plus unsealed live roots. Past-window roots drop even with
/// a newer reply; rootless rows keep the window from last activity.
/// Longest first, then newest.
List<ThreadSummary> mergeActiveThreads(
  List<ThreadSummary> live,
  List<ArchivedThreadRow> archived,
  DateTime now, {
  Duration window = ThreadPanels.activeThreadWindow,
  int limit = ThreadPanels.activeThreadLimit,
}) {
  final since = now.subtract(window);
  final liveById = {for (final l in live) l.rootId: l};
  final archivedIds = {for (final a in archived) a.rootId};
  bool isOpen(TwitchMessage? root, DateTime lastActivity) =>
      root == null ? !lastActivity.isBefore(since) : threadRepliesOpen(root, now);
  final out = <ThreadSummary>[];
  for (final a in archived) {
    final held = liveById[a.rootId];
    final last = held == null || held.lastActivity.isBefore(a.lastActivity) ? a.lastActivity : held.lastActivity;
    if (!isOpen(held?.root, last)) continue;
    out.add(
      ThreadSummary(
        rootId: a.rootId,
        root: held?.root,
        lastActivity: last,
        // Archive counts sealed replies exactly; live counts may hold more.
        replyCount: held == null || a.replyCount >= held.replyCount ? a.replyCount : held.replyCount,
        previewAuthor: held?.previewAuthor.isNotEmpty ?? false ? held!.previewAuthor : a.author,
        previewText: held?.previewText.isNotEmpty ?? false ? held!.previewText : a.preview,
      ),
    );
  }
  for (final l in live) {
    if (archivedIds.contains(l.rootId) || !isOpen(l.root, l.lastActivity)) {
      continue;
    }
    out.add(l);
  }
  out.sort((a, b) {
    final byReplies = b.replyCount.compareTo(a.replyCount);
    if (byReplies != 0) return byReplies;
    final byTime = b.lastActivity.compareTo(a.lastActivity);
    return byTime != 0 ? byTime : a.rootId.compareTo(b.rootId);
  });
  return out.length > limit ? out.sublist(0, limit) : out;
}

/// One thread's rows: live and saved newest first, plus archived, deduped
/// by id. Root joins when no archived row carries it.
List<TwitchMessage> mergeThreadMessages({
  required List<TwitchMessage> live,
  required List<TwitchMessage> saved,
  required List<TwitchMessage> archived,
  required TwitchMessage? root,
}) {
  final seen = <String>{};
  final out = <TwitchMessage>[];
  void add(TwitchMessage m) {
    final id = m.messageId;
    if (id != null && !seen.add(id)) return;
    out.add(m);
  }

  for (final m in live) {
    add(m);
  }
  for (final m in saved) {
    add(m);
  }
  for (final m in archived) {
    add(m);
  }
  if (root != null && archived.isNotEmpty) add(root);
  out.sort((a, b) => b.timestamp.compareTo(a.timestamp));
  return out;
}
