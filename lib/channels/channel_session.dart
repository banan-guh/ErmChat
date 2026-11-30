import 'dart:async';

import 'package:flutter/foundation.dart';

import '../chat/chat.dart';
import '../client/session.dart';
import '../irc/transport/read.dart';
import '../l10n/l10n.dart';
import '../models/twitch_message.dart';
import '../irc/transport/write.dart';
import '../services/analytics_service.dart';
import '../services/chat_connection_manager.dart';
import '../services/chat_history_controller.dart';
import '../services/emote_manager.dart';
import '../services/recent_messages.dart';
import '../services/stream_player_controller.dart';
import '../services/twitch_badge_service.dart';
import '../services/user_store.dart';
import '../util/constants.dart';
import '../util/fake_history.dart';
import '../util/log.dart';
import '../util/prefs.dart';
import '../util/settings.dart';

// Channel membership, history backfill, and selection without any UI
// dependency. The kernel `Chat` owns the registry itself; this session owns
// the join/leave plumbing, robotty history merge, join-queue progress lines,
// and the single selection commit. The UI half wraps this and reacts to the
// notifier.
class ChannelSession extends ChangeNotifier {
  ChannelSession({
    required this.chat,
    required this.session,
    required this.chatConn,
    required this.irc,
    required this.ircRead,
    required this.emoteManager,
    required this.badgeService,
    required this.analytics,
    required this.streamPlayer,
    required this.userStore,
    required this.history,
    required this.recentMessagesService,
    required this.selectedChannel,
    required this.setSelectedChannel,
    required this.maxMessages,
    required this.recentMessagesLimit,
    this.archiveGrace = const Duration(seconds: 4),
    this.startupBackfillStagger = const Duration(milliseconds: 250),
    this.strings = englishStrings,
  });

  final Chat chat;
  final Session session;
  final ChatConnectionManager chatConn;
  final IrcService irc;
  final IrcReadService ircRead;
  final EmoteManager emoteManager;
  final TwitchBadgeService badgeService;
  final AnalyticsService analytics;
  final StreamPlayerController streamPlayer;
  final UserStore userStore;
  final ChatHistoryController history;
  final RecentMessagesService? recentMessagesService;
  final String? Function() selectedChannel;
  final void Function(String? channel) setSelectedChannel;
  final int Function() maxMessages;
  final AppLocalizations Function() strings;
  final int Function() recentMessagesLimit;

  /// How long a history fetch waits for the archive restore before showing
  /// network rows without it. A stuck archive open otherwise holds them.
  final Duration archiveGrace;

  /// Gap between saved-channel backfill starts after the launch channel.
  final Duration startupBackfillStagger;

  bool _disposed = false;
  bool _channelsLoaded = false;
  bool _channelsRestored = false;

  /// Saved channels not yet restored, so the chrome opens compact instead
  /// of showing the welcome bar until they join.
  bool get channelsPending =>
      !_channelsRestored && (Prefs.loaded?.channels.isNotEmpty ?? false);
  final _generations = <String, int>{};
  final _leaving = <String>{};
  bool _mentionScanDone = false;

  /// Channel names as the UI should render them: the registry order minus any
  /// channel pending deferred disposal, so a leaving channel unmounts before
  /// the kernel drops it.
  List<String> get channelNames => _leaving.isEmpty
      ? chat.names
      : List.unmodifiable(chat.names.where((c) => !_leaving.contains(c)));

  late RecentMessagesService recentMessages;
  RecentMessagesConfig recentMessagesConfig = RecentMessagesConfig();
  void Function()? _removeRecentNotices;
  void Function()? _removeRecentRecovery;

  /// Re-arm the once-per-login mention scan after an account switch.
  void rearmMentionScan() => _mentionScanDone = false;

  /// Marks the session disposed so async history continuations skip their
  /// post-await writes. The provider owns the lifecycle.
  @override
  void dispose() {
    _disposed = true;
    _removeRecentNotices?.call();
    _removeRecentRecovery?.call();
    _startupBackfillTimer?.cancel();
    _startupBackfillQueue.clear();
    super.dispose();
  }

  void truncateChannel(String channel) {
    chat.channelFor(channel)?.truncate(maxMessages());
  }

  void touchMentions() => chat.touchMentions();

  Future<void> saveChannels() async {
    final prefs = await Prefs.load();
    // channelNames skips channels mid-leave, which the kernel still holds.
    await prefs.setChannels(List.of(channelNames));
  }

  void reorderChannels(List<String> reordered) {
    chat.reorder(reordered);
    notifyListeners();
    saveChannels();
  }

  Future<void> loadChannels() async {
    if (_channelsLoaded) return;
    _channelsLoaded = true;
    final prefs = await Prefs.load();
    final saved = prefs.channels;
    _channelsRestored = true;
    // Registry files outlive joins; sweep ones whose channel is gone.
    unawaited(emoteManager.pruneStaleChannels(saved.toSet()));
    if (saved.isEmpty) return;
    for (final name in saved) {
      if (chat.contains(name)) continue;
      chat.ensure(name);
    }
    final last = Settings.lastChannel.value;
    setSelectedChannel(
      Settings.reopenLastChannel.value && last != null && chat.contains(last)
          ? last
          : chat.names.first,
    );
    notifyListeners();
    final launch = selectedChannel();
    for (final name in saved) {
      // Lazy mode joins a saved channel the first time its page opens.
      if (!_lazy || name == launch) {
        subscribeChannel(name);
      }
    }
    _startBackfills(saved, launch);
  }

  /// Channels whose history backfill started, so a page's restore and network
  /// history run once, on its first selection.
  final _backfilled = <String>{};

  /// Saved channels waiting to backfill after the launch channel. Two reads
  /// may overlap, with a gap between starts so their merges do not stack.
  static const _startupBackfillConcurrency = 2;
  final _startupBackfillQueue = <String>[];
  int _startupBackfillsRunning = 0;
  Timer? _startupBackfillTimer;

  /// Channels this session joined. In lazy mode that happens when a page is
  /// first opened rather than for every saved channel at launch.
  final _joined = <String>{};

  /// Whether saved channels stay unjoined until their page opens. The archive
  /// needs every channel joined, so it overrides the preference.
  bool get _lazy =>
      Settings.lazyChannels.value && !Settings.archiveEnabled.value;

  /// Starts [channel]'s history the first time its page is shown, joining it
  /// too in lazy mode.
  Future<void> _startBackfillOnce(String channel) async {
    if (!_backfilled.add(channel)) return;
    if (_lazy && !_joined.contains(channel)) await subscribeChannel(channel);
    await _startHistoryBackfill(channel, hasLoadingRow: false);
  }

  /// Starts [channel]'s history if it has not run yet: for a page that becomes
  /// visible without taking the selection (a split pane).
  void ensureBackfill(String channel) {
    if (chat.contains(channel)) unawaited(_startBackfillOnce(channel));
  }

  /// Starts the launch channel's history first. Lazy mode stops there until a
  /// page opens. Otherwise every saved channel follows in a small staggered
  /// queue: its gap fill is what recovers chat from while the app was closed,
  /// so skipping it leaves a hole.
  void _startBackfills(List<String> saved, String? first) {
    final launch = first ?? (saved.isEmpty ? null : saved.first);
    if (launch != null) unawaited(_startBackfillOnce(launch));
    if (_lazy) return;
    if (launch == null) {
      for (final name in saved) {
        unawaited(_startBackfillOnce(name));
      }
      return;
    }
    unawaited(
      history.restoreOnce(launch).then((_) {
        if (_disposed) return;
        for (final name in saved) {
          if (name != launch && chat.contains(name)) {
            _startupBackfillQueue.add(name);
          }
        }
        _scheduleStartupBackfill();
      }),
    );
  }

  void _scheduleStartupBackfill() {
    if (_disposed ||
        _startupBackfillQueue.isEmpty ||
        _startupBackfillTimer != null) {
      return;
    }
    _startupBackfillTimer = Timer(startupBackfillStagger, () {
      _startupBackfillTimer = null;
      _pumpStartupBackfills();
    });
  }

  void _pumpStartupBackfills() {
    if (_disposed) return;
    while (_startupBackfillsRunning < _startupBackfillConcurrency &&
        _startupBackfillQueue.isNotEmpty) {
      final name = _startupBackfillQueue.removeAt(0);
      if (!chat.contains(name) || _leaving.contains(name)) continue;
      _startupBackfillTimer?.cancel();
      _startupBackfillTimer = null;
      _startupBackfillsRunning++;
      final run = _startBackfillOnce(name);
      unawaited(
        run.whenComplete(() {
          _startupBackfillsRunning--;
          _pumpStartupBackfills();
        }),
      );
      _scheduleStartupBackfill();
      return;
    }
    if (_startupBackfillQueue.isEmpty) {
      _startupBackfillTimer?.cancel();
      _startupBackfillTimer = null;
    }
  }

  /// Archived rows first (when an archive is wired), then the network history, which
  /// dedups against them by id.
  Future<List<TwitchMessage>> _fetchHistory(String name) async {
    Future<List<TwitchMessage>> fetch() => recentMessages.fetchRecentPreferWarm(
      name,
      limit: recentMessagesLimit(),
    );
    if (history.archive == null) return fetch();
    final generation = _generations[name] ?? 0;
    // Both start now; the network rows wait for the archived ones only so the
    // merge sees them, and so the gap fill knows the last row held.
    final sw = Stopwatch()..start();
    final network = fetch();
    final restore = history.restoreOnce(name);
    final both = Future.wait<Object?>([restore, network]);
    // A stuck archive open (a lost platform reply on a hot restart) would
    // otherwise hold the first rows for the 30 s open timeout. Give the
    // restore a short grace, then show the network rows; it merges later.
    final reached = Completer<bool>();
    final timer = Timer(archiveGrace, () {
      if (!reached.isCompleted) reached.complete(false);
    });
    try {
      await Future.any<void>([
        both.then((_) {
          if (!reached.isCompleted) reached.complete(true);
        }),
        reached.future,
      ]);
    } finally {
      timer.cancel();
    }
    final usedArchive = await reached.future;
    final newest = await network;
    late final List<TwitchMessage> rows;
    if (usedArchive) {
      rows = await history.fillGap(name, newest);
    } else {
      rows = newest;
      logDebug(
        '[history] $name archive restore still running after '
        '${archiveGrace.inMilliseconds}ms, showing network rows',
      );
      // The restore was too slow to anchor the first gap fill. Fill again once
      // it lands, without holding the network rows behind the grace period.
      unawaited(
        restore
            .then((_) async {
              if (!_isCurrent(name, generation)) return;
              final filled = await history.fillGap(name, newest, full: true);
              if (!_isCurrent(name, generation) || filled.isEmpty) return;
              history.mergeHistory(name, filled);
            })
            .catchError((e) {
              logDebug('[history] $name late restore gap fill failed: $e');
            }),
      );
    }
    if (sw.elapsedMilliseconds >= 2000) {
      logDebug(
        '[history] $name ready ${sw.elapsedMilliseconds}ms '
        'rows=${rows.length} archive=$usedArchive',
        persist: true,
      );
    }
    return rows;
  }

  bool _isCurrent(String name, int generation) =>
      !_disposed &&
      chat.contains(name) &&
      (_generations[name] ?? 0) == generation;

  /// Backfills [name]'s history: merges the rows once they resolve, or notes
  /// the failure. [hasLoadingRow] says [name] shows a loading row that the
  /// result clears; only that caller repaints on failure.
  Future<void> _startHistoryBackfill(
    String name, {
    required bool hasLoadingRow,
  }) {
    final at = history.now();
    final generation = _generations[name] ?? 0;
    return _fetchHistory(name)
        .then((rows) {
          if (!_isCurrent(name, generation)) return;
          chat.channelFor(name)?.setHistoryLoaded(true);
          if (hasLoadingRow) removeLoadingHistoryMessage(name);
          if (rows.isEmpty) {
            _noteEmptyHistory(name);
          } else {
            history.mergeHistory(name, rows);
          }
          history.onHistoryLoaded(name);
          notifyListeners();
          maybeAddConnected(name);
        })
        .catchError((e) {
          if (!_isCurrent(name, generation)) return;
          chat.channelFor(name)?.setHistoryLoaded(true);
          if (hasLoadingRow) removeLoadingHistoryMessage(name);
          history.noteFetchFailed(name, at);
          _addSystemMessage(
            name,
            e is RecentMessagesException
                ? e.message
                : strings().historyLoadFailed,
          );
          history.onHistoryLoaded(name);
          // The load path's failure needs no repaint of its own; the add path
          // does, having just replaced its loading row.
          if (hasLoadingRow) notifyListeners();
          maybeAddConnected(name);
        });
  }

  void maybeAddConnected(String channel) {
    chatConn.maybeAddConnected(channel);
  }

  void removeLoadingHistoryMessage(String channel) {
    chat.channelFor(channel)?.removeLoadingHistory();
  }

  Future<void> subscribeChannel(String channelName) async {
    _joined.add(channelName);
    chatConn.subscribeChannel(channelName);
  }

  void focusChannel(String channel) => chatConn.focusChannel(channel);

  /// Joins [channelName] and starts its history backfill. Returns false when
  /// the name is empty, already joined, or the channel cap is reached.
  Future<bool> addChannel(String channelName) async {
    final name = channelName.trim().toLowerCase();
    if (name.isEmpty || chat.contains(name)) return false;
    // A channel mid-leave still sits in the kernel until its finalize.
    if (channelNames.length >= kMaxChannels) return false;

    _generations[name] = (_generations[name] ?? 0) + 1;
    chat.ensure(name);
    setSelectedChannel(name);
    notifyListeners();
    saveChannels();

    chat.channelFor(name)?.addLoadingHistory();

    _backfilled.add(name);
    unawaited(_startHistoryBackfill(name, hasLoadingRow: true));

    await subscribeChannel(name);
    chatConn.focusChannel(name);
    if (!_disposed) notifyListeners();
    return true;
  }

  /// Non-UI half of leaving [channel]: parts the sockets and tears down the
  /// channel-scoped services. The UI half clears its caches, then calls
  /// [finalizeRemove] post-frame so disposal lands after the widgets that
  /// listen to the channel's notifiers have unmounted. Returns the generation
  /// that [finalizeRemove] must still match, so a rejoin wins the race.
  int beginRemove(String channel) {
    chatConn.stopChatStatusTimer(channel);
    chatConn.forgetChannel(channel);
    analytics.resetChannel(channel);
    if (streamPlayer.currentChannel == channel) streamPlayer.closeStream();
    if (!FakeHistory.isFake(channel)) {
      irc.part(channel);
      ircRead.part(channel);
    }
    emoteManager.evictChannel(channel);
    badgeService.clearChannel(channel);
    chat.channelFor(channel)?.clearHeldModeration();
    _leaving.add(channel);
    final generation = (_generations[channel] ?? 0) + 1;
    _generations[channel] = generation;
    userStore.removeChannel(channel);
    history.forgetChannel(channel);
    _backfilled.remove(channel);
    _startupBackfillQueue.remove(channel);
    if (_startupBackfillQueue.isEmpty) {
      _startupBackfillTimer?.cancel();
      _startupBackfillTimer = null;
    }
    notifyListeners();
    saveChannels();
    return generation;
  }

  /// Drops [channel] from the kernel when no rejoin recreated it. Returns
  /// false when the generation moved on or the channel is already gone.
  bool finalizeRemove(String channel, int generation) {
    if (_generations[channel] != generation) return false;
    _leaving.remove(channel);
    if (!chat.contains(channel)) return false;
    final wasSelected = selectedChannel() == channel;
    final names = chat.names;
    final index = names.indexOf(channel);
    final remaining = names.where((c) => c != channel).toList();
    chat.remove(channel);
    if (wasSelected) {
      // Selecting here, not in beginRemove, keeps the pager from animating
      // toward the leaving tab's old index. Keep the tab position: the next
      // channel slides into the deleted slot, or the previous one when the
      // last tab went.
      final next = remaining.isEmpty
          ? null
          : remaining[index.clamp(0, remaining.length - 1)];
      setSelectedChannel(next);
      if (next != null) unawaited(_startBackfillOnce(next));
      notifyListeners();
    }
    return true;
  }

  /// Commits [channel] as the selected channel and returns the unread mention
  /// count it cleared, or null when [channel] was already selected.
  int? selectChannel(String channel) {
    if (selectedChannel() == channel) return null;
    setSelectedChannel(channel);
    unawaited(_startBackfillOnce(channel));
    return chat.clearUnread(channel);
  }

  // Retroactive mention scan: runs once on login. The history owner evaluates
  // the ping rules and mirrors the hits through the chat root.
  void scanHistoryForMentions() {
    if (_mentionScanDone || session.login == null) return;
    _mentionScanDone = true;
    history.scanForMentions();
  }

  Future<void> loadRecentMessagesConfig() async {
    try {
      final prefs = await Prefs.load();
      recentMessagesConfig = RecentMessagesConfig.fromPrefs(prefs);
    } catch (e) {
      logDebug('Failed to load recent-messages config: $e');
    }
    recentMessages =
        recentMessagesService ??
        RecentMessagesService(strings: strings, ownLogin: () => session.login);
    recentMessages.config = recentMessagesConfig;
    _removeRecentNotices?.call();
    _removeRecentNotices = recentMessages.fallbackNotices.add(
      _onRecentFallback,
    );
    _removeRecentRecovery?.call();
    _removeRecentRecovery = recentMessages.recoveryNotices.add(
      _onRecentRecovery,
    );
  }

  void _onRecentFallback(RecentMessagesFallback notice) {
    if (_disposed || !chat.contains(notice.channel)) return;
    _addSystemMessage(
      notice.channel,
      strings().historyProviderFallback(notice.provider),
    );
  }

  void _onRecentRecovery(RecentMessagesRecovery notice) {
    if (_disposed || !chat.contains(notice.channel)) return;
    _addSystemMessage(
      notice.channel,
      strings().historyProviderRecovering(notice.provider),
    );
  }

  /// Applies a new source setting from the next fetch.
  void setRecentMessagesMode(RecentMessagesConfig config) {
    recentMessagesConfig = config;
    recentMessages.config = config;
    unawaited(Prefs.load().then((prefs) => config.toPrefs(prefs)));
  }

  // Empty fetch: "no history" unless the archive restored chat. Then robotty
  // simply has nothing newer, which is no gap. Partial fetches mark theirs in
  // merge.
  // TODO: mark a likely gap when the newest restored row is older than
  // robotty's retention window, without adding a row on every launch.
  void _noteEmptyHistory(String channel) {
    final restored =
        chat.channelFor(channel)?.messages.items.any((m) => !m.isSystem) ??
        false;
    if (!restored) _addSystemMessage(channel, strings().noChatHistory);
  }

  void _addSystemMessage(String channel, String text) {
    chat
        .channelFor(channel)
        ?.addSystemMessage(text, maxMessages: maxMessages());
  }
}
