import 'dart:async';

import 'package:clock/clock.dart';

import '../archive/archive_row.dart';
import '../chat/chat.dart';
import '../client/session.dart';
import '../emotes/emote.dart';
import '../models/twitch_message.dart';
import '../util/data_usage.dart';
import '../util/log.dart';
import '../util/prefs.dart';
import '../util/settings.dart';
import '../util/signal.dart';
import 'archive.dart';
import 'archive_reader.dart' show MinuteCount;
import 'emote_manager.dart';
import 'emote_store.dart';
import 'gap_fill.dart';
import 'ignore_manager.dart';
import 'message_policy.dart';
import 'ping_manager.dart';
import 'recent_messages.dart';
import 'twitch_badge_service.dart';
import 'user_store.dart';

/// History backfill (boot, join, reconnect): filters, user learning, merge.
/// Pipeline-layer only; it bumps kernel notifiers, the UI observes them.
class ChatHistoryController {
  ChatHistoryController({
    required this.chat,
    required this.session,
    required this.recentMessages,
    required this.ignoreManager,
    required this.pingManager,
    required this.userStore,
    required this.emoteManager,
    required this.badgeService,
    required this.maxMessages,
    required this.recentMessagesLimit,
    ChatSignal<bool>? emoteReloading,
    this.archive,
    this.liveSince,
    DateTime Function()? now,
  }) : now = now ?? clock.now,
       _policy = ChatMessagePolicy(
         ignoreManager: ignoreManager,
         pingManager: pingManager,
         userStore: userStore,
         session: session,
       ) {
    emoteManager.store.addListener(_onCatalogChanged);
    emoteManager.addPersonalSendersListener(_onPersonalSendersChanged);
    _removeReloadListener = emoteReloading?.add(_onEmoteReloading);
  }

  final Chat chat;
  final Session session;
  final RecentMessagesService recentMessages;
  final IgnoreManager? ignoreManager;
  final PingManager? pingManager;
  final UserStore userStore;
  final EmoteManager emoteManager;
  final TwitchBadgeService badgeService;
  final int Function() maxMessages;
  final int Function() recentMessagesLimit;

  /// Null when no archive is wired (tests).
  final Archive? archive;

  /// When [channel]'s stream started; splits a gap into offline and live parts.
  final Future<DateTime?> Function(String channel)? liveSince;

  /// Clock for stamping failed-fetch gaps.
  final DateTime Function() now;

  final ChatMessagePolicy _policy;
  final _refetchingChannels = <String>{};
  // Reconnect during first backfill runs when that load settles.
  final _refetchPending = <String>{};
  // Reconnect during a fetch re-runs with the post-outage window.
  final _refetchQueued = <String>{};

  /// Catalog version already restamped; deltas skip the bump so stay off restamp.
  int _restampedVersion = 0;

  /// True during manual reload: every commit heals all rows.
  bool _healAll = false;
  void Function()? _removeReloadListener;

  /// Merges robotty history newest-first via the root verb.
  void mergeHistory(String channel, List<TwitchMessage> history) {
    // Removed channel must not be resurrected by the root verb.
    if (!chat.contains(channel)) return;
    final sw = Stopwatch()..start();
    final prepared = _prepare(channel, history);
    final prepMs = sw.elapsedMilliseconds;
    final outcome = chat.receiveHistory(
      channel,
      prepared,
      rawHistory: history,
      maxMessages: maxMessages(),
      ownLogin: session.login,
    );
    final mergeMs = sw.elapsedMilliseconds - prepMs;
    JankLog.note(
      'history $channel ${history.length} rows '
      'prep=${prepMs}ms merge=${mergeMs}ms '
      'new=${outcome.inserted.length}',
    );
    if (mergeMs + prepMs >= 250) {
      logDebug(
        '[history] merge $channel rows=${history.length} '
        'prep=${prepMs}ms merge=${mergeMs}ms '
        'new=${outcome.inserted.length} '
        'buffer=${chat.channelFor(channel)?.messages.items.length}',
      );
    }
    // Gap rows join the archive; later-bridged notes drop from it too.
    for (final msg in outcome.accepted) {
      archive?.writer.add(channel, msg);
    }
    // Bridged notes left the buffer, so drop them from the archive too.
    final removedIds = [for (final msg in outcome.removed) ?msg.messageId];
    if (removedIds.isNotEmpty) {
      unawaited(archive?.recordEdits(channel, removedIds, ArchiveEdit.remove));
    }
  }

  /// Notes messages before [at] may be missing; archives the note too.
  void noteFetchFailed(String channel, DateTime at) {
    final note = chat.channelFor(channel)?.messages.noteHistoryGap(at);
    if (note != null) archive?.writer.add(channel, note);
  }

  /// Forgets [channel]'s archive state on leave.
  void forgetChannel(String channel) => archive?.writer.forget(channel);

  /// Overlaps the last seen message; robotty filters by receive time.
  static const _gapOverlap = Duration(seconds: 5);

  /// Fills the gap when [newest] falls short and it likely fits the buffer.
  Future<List<TwitchMessage>> fillGap(
    String channel,
    List<TwitchMessage> newest, {
    bool full = false,
  }) async {
    if (full) {
      try {
        await Prefs.load();
        if (!Settings.dynamicFetchOn) return newest;
        return await recentMessages.fetchRecent(channel, limit: robottyBuffer);
      } catch (e) {
        logDebug(
          '[ChatHistoryController] full gap fill failed for $channel: $e',
        );
        return newest;
      }
    }
    final lastSeen = _newestAt(channel);
    final chatRows = [
      for (final m in newest)
        if (!m.isSystem) m.timestamp,
    ];
    // Short fetch means robotty holds nothing older; folded lines shorten pages.
    if (lastSeen == null ||
        chatRows.length < 2 ||
        newest.length < recentMessagesLimit() ~/ 2 ||
        chatRows.any((t) => !t.isAfter(lastSeen))) {
      return newest;
    }
    try {
      await Prefs.load();
      if (!Settings.dynamicFetchOn) return newest;
      final oldest = chatRows.reduce((a, b) => a.isBefore(b) ? a : b);
      final latest = chatRows.reduce((a, b) => a.isAfter(b) ? a : b);
      final span = latest.difference(oldest).inMilliseconds / 1000;
      final expected = expectedGapMessages(
        lastSeen: lastSeen,
        oldestFetched: oldest,
        recentRate: chatRows.length / (span < 1 ? 1 : span),
        archiveRate: await _archiveRate(channel, lastSeen),
        liveSince: await liveSince
            ?.call(channel)
            .then<DateTime?>((t) => t, onError: (_) => null),
      );
      if (!shouldFetchGap(newest.length, expected)) return newest;
      final sw = Stopwatch()..start();
      final gap = await recentMessages.fetchRecent(
        channel,
        limit: robottyBuffer,
        after: lastSeen.subtract(_gapOverlap),
      );
      final filled = gap.any(
        (m) => !m.isSystem && !m.timestamp.isAfter(lastSeen),
      );
      if (sw.elapsedMilliseconds >= 1500) {
        logDebug(
          '[history] gap fetch $channel ${sw.elapsedMilliseconds}ms '
          'rows=${gap.length} filled=$filled',
        );
      }
      DataUsageStats.I.recordGapFetch(filled: filled);
      // Unbridged second page cannot replace the first.
      if (!filled) return newest;
      return [...gap, ...newest];
    } catch (e) {
      logDebug('[ChatHistoryController] gap fill failed for $channel: $e');
      return newest;
    }
  }

  /// Usual messages per second over the day before [until]; null if too little data.
  Future<double?> _archiveRate(String channel, DateTime until) async {
    final reader = archive?.reader;
    if (reader == null) return null;
    final List<MinuteCount> counts;
    try {
      counts = await reader.minuteCounts(
        channel,
        until.subtract(const Duration(days: 1)),
        until,
      );
    } catch (e) {
      logDebug('[history] archive rate failed for $channel: $e');
      return null;
    }
    var rows = 0;
    for (final c in counts) {
      rows += c.count;
    }
    if (counts.length < 10) return null;
    return rows / (counts.length * 60);
  }

  /// Rows a cold start restores per channel; the list reads older from archive.
  static const int restoreRows = 200;

  /// Restores in flight, by channel.
  final _restores = <String, Future<void>>{};

  /// Serial restore queue: one SQLite connection, so reads run one at a time.
  Future<void> _restoreTail = Future<void>.value();

  /// Restores [channel]'s newest rows once; concurrent calls join the read.
  Future<void> restoreOnce(String channel) {
    final existing = _restores[channel];
    if (existing != null) return existing;
    final run = _restoreTail.then((_) => restoreFromArchive(channel));
    _restoreTail = run.catchError((_) {});
    return _restores[channel] = run.whenComplete(() {
      _restores.remove(channel);
    });
  }

  /// Fills the buffer from disk before network history lands.
  Future<void> restoreFromArchive(String channel) async {
    final reader = archive?.reader;
    if (reader == null) return;
    final sw = Stopwatch()..start();
    try {
      final rows = await reader.newestRows(channel, restoreRows);
      final readMs = sw.elapsedMilliseconds;
      if (rows.isEmpty || !chat.contains(channel)) return;
      final prepared = _prepare(channel, rows);
      final prepMs = sw.elapsedMilliseconds - readMs;
      chat.receiveHistory(
        channel,
        prepared,
        rawHistory: rows,
        maxMessages: maxMessages(),
        ownLogin: session.login,
      );
      if (debugLogEnabled) {
        JankLog.note('restore $channel ${rows.length} rows');
      }
      final total = sw.elapsedMilliseconds;
      if (total >= 500) {
        logDebug(
          '[history] restore $channel ${total}ms rows=${rows.length} '
          'read=$readMs prep=$prepMs merge=${total - readMs - prepMs} '
          'buffer=${chat.channelFor(channel)?.messages.items.length}',
        );
      }
    } catch (e) {
      logDebug('[ChatHistoryController] archive restore failed: $e');
    }
  }

  /// [history] with senders learned, mention tint and emotes stamped.
  List<TwitchMessage> _prepare(String channel, List<TwitchMessage> history) {
    final prepared = <TwitchMessage>[];
    for (final msg in history) {
      _policy.applyPingHighlight(msg, mentionOnly: true);
      if (!msg.isSystem && msg.login.isNotEmpty && !chat.filter.hides(msg)) {
        _policy.learnUser(channel, msg);
      }
      _stampEmoteResolution(msg, channel);
      prepared.add(msg);
    }
    return prepared;
  }

  /// Parses [msg]'s emotes once at merge so scrollback renders what arrived.
  void _stampEmoteResolution(TwitchMessage msg, String channel) {
    // Archived rows keep their stored emotes.
    if (msg.isSystem || (msg.emoteTokens != null && !msg.emotesPartial)) {
      return;
    }
    final parsed = _parseForChannel(msg, channel);
    msg.emoteTokens = parsed.tokens;
    msg.emotesPartial = !parsed.complete;
  }

  /// Shared-chat rows resolve against the source channel.
  ({List<EmoteToken>? tokens, bool complete}) _parseForChannel(
    TwitchMessage msg,
    String channel,
  ) {
    final source = msg.sourceBroadcasterId;
    final sourceLogin = source == null
        ? null
        : badgeService.resolveChannelLogin(source);
    final lookupChannel = sourceLogin ?? channel;
    return (
      tokens: emoteManager.parseMessageEmotes(
        msg,
        lookupChannel: lookupChannel,
      ),
      // Unresolved source parses locally and heals once its set lands.
      complete:
          (source == null || sourceLogin != null) &&
          emoteManager.catalogComplete(lookupChannel),
    );
  }

  /// Restamps one channel after a catalog landed; only pre-catalog rows heal.
  int restampChannelEmotes(String channel) {
    final channelState = chat.channelFor(channel);
    if (channelState == null) return 0;
    ({List<EmoteToken>? tokens, bool complete}) resolve(TwitchMessage msg) =>
        _parseForChannel(msg, channel);
    return _healAll
        ? channelState.restampAllEmotes(resolve)
        : channelState.restampPartialEmotes(resolve);
  }

  /// Restamps every joined channel after a global change; an unjoined channel's
  /// rows live mirrored in the joined buffers, so they restamp there.
  int restampAllChannels() {
    var healed = 0;
    for (final name in List.of(chat.names)) {
      healed += restampChannelEmotes(name);
    }
    return healed;
  }

  /// Heals rows baked before their catalog arrived; version skips deltas.
  void _onCatalogChanged(EmoteChange change) {
    final dead = change.deadIds;
    if (dead != null && dead.isNotEmpty) {
      for (final name in List.of(chat.names)) {
        chat.channelFor(name)?.dropEmotes(dead);
      }
      chat.mentions.dropEmotes(dead);
    }
    if (change.version == _restampedVersion) return;
    _restampedVersion = change.version;
    final channel = change.channel;
    // Unjoined source rows heal via their mirrors in joined buffers.
    final healed = channel == null || !chat.names.contains(channel)
        ? restampAllChannels()
        : restampChannelEmotes(channel);
    if (healed > 0) chat.touchAllMentions();
  }

  /// Manual reload heals every row as catalogs land and once more at the end.
  void _onEmoteReloading(bool reloading) {
    if (reloading) {
      _healAll = true;
      return;
    }
    if (restampAllChannels() > 0) chat.touchAllMentions();
    _healAll = false;
  }

  /// Gives recent rows of [twitchIds] their late personal emotes.
  void _onPersonalSendersChanged(Set<String> twitchIds) {
    var healed = 0;
    for (final name in List.of(chat.names)) {
      healed +=
          chat
              .channelFor(name)
              ?.restampSenderEmotes(
                twitchIds,
                (msg) => _parseForChannel(msg, name).tokens,
              ) ??
          0;
    }
    if (healed > 0) chat.touchAllMentions();
  }

  /// Detaches the catalog listener.
  void dispose() {
    emoteManager.store.removeListener(_onCatalogChanged);
    emoteManager.removePersonalSendersListener(_onPersonalSendersChanged);
    _removeReloadListener?.call();
  }

  /// Retroactive mention scan on login; shares the root mention predicate.
  void scanForMentions() {
    if (session.login == null) return;
    final hits = <TwitchMessage>[];
    for (final name in chat.names) {
      final items = chat.channelFor(name)?.messages.items;
      if (items == null) continue;
      for (final msg in items) {
        if (msg.highlight != null) continue;
        _policy.applyPingHighlight(msg, mentionOnly: true);
        if (chat.isMentionRow(msg, session.login)) {
          hits.add(msg);
        }
      }
    }
    if (hits.isNotEmpty) {
      chat.mirrorMentions(hits, maxMessages: maxMessages());
    }
  }

  /// Refetches every joined channel after reconnect; merge dedups known rows.
  void refetchAll() {
    for (final channel in List.of(chat.names)) {
      unawaited(refetchHistory(channel));
    }
  }

  /// Newest non-system row in [channel], null when none.
  DateTime? _newestAt(String channel) {
    for (final m in chat.channelFor(channel)?.messages.items ?? const []) {
      if (!m.isSystem) return m.timestamp;
    }
    return null;
  }

  /// Runs a reconnect refetch deferred by the first load.
  void onHistoryLoaded(String channel) {
    if (_refetchPending.remove(channel)) unawaited(refetchHistory(channel));
  }

  Future<void> refetchHistory(String channel) async {
    if (!chat.contains(channel)) return;
    if (!(chat.channelFor(channel)?.info.historyLoaded ?? false)) {
      _refetchPending.add(channel);
      return;
    }
    if (_refetchingChannels.contains(channel)) {
      _refetchQueued.add(channel);
      return;
    }
    _refetchingChannels.add(channel);
    final at = now();
    try {
      final history = await fillGap(
        channel,
        await recentMessages.fetchRecent(channel, limit: recentMessagesLimit()),
      );
      if (!chat.contains(channel)) return;
      final existing = chat.channelFor(channel)?.messages;
      if (existing == null || history.isEmpty) return;
      // Reconnect backfill renders greyed out, distinct from live chat.
      for (final msg in history) {
        msg.isBackfill = true;
      }
      mergeHistory(channel, history);
    } catch (e) {
      logDebug(
        '[ChatHistoryController] history re-fetch failed for $channel: $e',
      );
      noteFetchFailed(channel, at);
    } finally {
      _refetchingChannels.remove(channel);
      if (_refetchQueued.remove(channel)) unawaited(refetchHistory(channel));
    }
  }
}
