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

/// Owns the history backfill paths (boot, join, reconnect): the ignore filter,
/// user learning, self rewrite, mention-only ping tint, and the kernel merge.
/// Pipeline-layer logic only; the UI observes the kernel notifiers it bumps.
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

  /// When [channel]'s current stream started, or null when it is offline
  /// or unknown (logged out). Splits a gap into its offline and live parts.
  final Future<DateTime?> Function(String channel)? liveSince;

  /// Clock for where a failed fetch notes its gap.
  final DateTime Function() now;

  final ChatMessagePolicy _policy;
  final _refetchingChannels = <String>{};
  // A reconnect during the first backfill runs as soon as that load settles.
  final _refetchPending = <String>{};
  // A reconnect during an in-flight fetch must run again with the
  // post-outage window, not be dropped as a duplicate.
  final _refetchQueued = <String>{};

  /// Catalog version already restamped. Version bumps mark full data
  /// changes; live 7TV deltas and config-only updates skip the bump, so
  /// comparing here keeps those off the restamp path by construction.
  int _restampedVersion = 0;

  /// True while a manual emote reload runs: every catalog commit then heals
  /// all rows, not just partial ones.
  bool _healAll = false;
  void Function()? _removeReloadListener;

  /// Merges robotty history into the channel buffer (newest-first). Single
  /// owner for the history checklist: ignore and block filters, user learning,
  /// mention-only ping tint, then the chat root verb which owns the mention
  /// mirror and the channel's dedup, id-less fold, sort, gap note, truncate,
  /// and thread index.
  void mergeHistory(String channel, List<TwitchMessage> history) {
    // A channel removed while its history was in flight must not be
    // resurrected by the root verb's ensure.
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
    // Gap rows from robotty join the archive, trimmed ones too; restored
    // rows were deduped out.
    for (final msg in outcome.accepted) {
      archive?.writer.add(channel, msg);
    }
    // Notes a later fetch bridged left the buffer, so drop them from the
    // archive too or a cold start restores a gap that is no longer there.
    final removedIds = [for (final msg in outcome.removed) ?msg.messageId];
    if (removedIds.isNotEmpty) {
      unawaited(archive?.recordEdits(channel, removedIds, ArchiveEdit.remove));
    }
  }

  /// Notes that messages before [at], when a failed fetch started, may be
  /// missing, once per place, and archives the note like fetched rows.
  void noteFetchFailed(String channel, DateTime at) {
    final note = chat.channelFor(channel)?.messages.noteHistoryGap(at);
    if (note != null) archive?.writer.add(channel, note);
  }

  /// Forgets [channel]'s archive state once it leaves: the writer seals its
  /// tail and drops its tables, which load again if the channel returns.
  void forgetChannel(String channel) => archive?.writer.forget(channel);

  /// Gap from this far before the last seen message, so the fetch overlaps
  /// it: robotty filters by receive time, a little after the send time.
  static const _gapOverlap = Duration(seconds: 5);

  /// [newest], the newest-first fetch, or a fetch reaching back to the last
  /// message held when [newest] falls short, dynamic fetch is on, and the
  /// whole gap likely fits robotty's buffer. What stays missing gets the
  /// kernel's gap note on merge. [full] fetches the whole provider buffer when
  /// a late archive restore left no reliable anchor.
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
    // Nothing held, or the fetch already reaches it. A fetch well short of
    // its limit means robotty holds nothing older, so a bigger one would not
    // help; folded system lines keep a full page a little short.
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
      // A second page that did not bridge cannot replace the first.
      if (!filled) return newest;
      return [...gap, ...newest];
    } catch (e) {
      logDebug('[ChatHistoryController] gap fill failed for $channel: $e');
      return newest;
    }
  }

  /// [channel]'s usual messages a second over the day before [until], from
  /// the archive: rows over the minutes that had any, so time spent away
  /// does not dilute it. Null without enough archived chat.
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

  /// Rows a cold start restores per channel: enough to fill a screen and
  /// overlap robotty's fetch. The list reads anything older from the archive.
  static const int restoreRows = 200;

  /// Restores in flight, by channel (see [restoreOnce]).
  final _restores = <String, Future<void>>{};

  /// The tail of the restore queue. One read at a time: the store has one
  /// SQLite connection, so firing every saved channel at once queues them
  /// behind the visible one and pushes a slow phone into seconds.
  Future<void> _restoreTail = Future<void>.value();

  /// Restores [channel]'s newest archived rows once: a call while the read is
  /// in flight joins it, so the visible channel can be restored ahead of the
  /// rest without reading its rows twice.
  Future<void> restoreOnce(String channel) {
    final existing = _restores[channel];
    if (existing != null) return existing;
    final run = _restoreTail.then((_) => restoreFromArchive(channel));
    _restoreTail = run.catchError((_) {});
    return _restores[channel] = run.whenComplete(() {
      _restores.remove(channel);
    });
  }

  /// Fills the channel buffer with its newest archived rows before the
  /// network history lands, so a cold start shows chat from disk. Rows pass
  /// the same filters as robotty history, and the later robotty merge dedups
  /// them by id. Does nothing without an archive.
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

  /// [history] with senders learned, mention tint applied and emotes
  /// stamped. Rows the chat filter hides are kept.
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

  /// Parses [msg]'s emotes once at merge time and stores them on the
  /// message, so scrolling back renders what history arrived with.
  void _stampEmoteResolution(TwitchMessage msg, String channel) {
    // Archived rows keep the emotes they were stored with.
    if (msg.isSystem || (msg.emoteTokens != null && !msg.emotesPartial)) {
      return;
    }
    final parsed = _parseForChannel(msg, channel);
    msg.emoteTokens = parsed.tokens;
    msg.emotesPartial = !parsed.complete;
  }

  /// Shared lookup: shared-chat rows resolve against the source channel.
  /// [complete] reports whether that channel's catalogs had all landed and
  /// the source login was known.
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
      // An unresolved source parses against the local channel, which is not
      // final: the row heals once the source login and its set land.
      complete:
          (source == null || sourceLogin != null) &&
          emoteManager.catalogComplete(lookupChannel),
    );
  }

  /// Restamps one channel after a catalog landed. Only rows baked before
  /// their catalog was complete are candidates, live or history; the rest
  /// stay frozen. Returns healed rows.
  int restampChannelEmotes(String channel) {
    final channelState = chat.channelFor(channel);
    if (channelState == null) return 0;
    ({List<EmoteToken>? tokens, bool complete}) resolve(TwitchMessage msg) =>
        _parseForChannel(msg, channel);
    return _healAll
        ? channelState.restampAllEmotes(resolve)
        : channelState.restampPartialEmotes(resolve);
  }

  /// Restamps every joined channel after a global catalog change. A change to
  /// a channel that is not joined lands here too: its rows live mirrored in
  /// the joined buffers.
  void restampAllChannels() {
    for (final name in List.of(chat.names)) {
      restampChannelEmotes(name);
    }
  }

  /// Heals history baked before its catalog arrived: a full channel commit
  /// restamps that channel, a full global commit restamps all. Version
  /// comparison skips live deltas and config-only updates, which never
  /// bump, so rendered rows keep their freeze outside real data changes.
  ///
  /// A live delta can also carry [EmoteChange.addedCodes], which rows adopt
  /// additively, and [EmoteChange.deadIds], which rows drop.
  void _onCatalogChanged(EmoteChange change) {
    final dead = change.deadIds;
    if (dead != null && dead.isNotEmpty) {
      for (final name in List.of(chat.names)) {
        chat.channelFor(name)?.dropEmotes(dead);
      }
      chat.mentions.dropEmotes(dead);
    }
    final added = change.addedCodes;
    if (added != null && added.isNotEmpty) {
      final channel = change.channel;
      if (channel != null) {
        chat
            .channelFor(channel)
            ?.restampAdded(added, (msg) => _parseForChannel(msg, channel));
      } else {
        for (final name in List.of(chat.names)) {
          chat
              .channelFor(name)
              ?.restampAdded(added, (msg) => _parseForChannel(msg, name));
        }
      }
    }
    if (change.version == _restampedVersion) return;
    _restampedVersion = change.version;
    final channel = change.channel;
    // A joined channel heals in place. A source channel that is not joined
    // has its rows mirrored into joined buffers, so those partial rows heal
    // even while the source page is offscreen.
    if (channel == null || !chat.names.contains(channel)) {
      restampAllChannels();
    } else {
      restampChannelEmotes(channel);
    }
  }

  /// A manual reload heals every row as each catalog lands, then once more
  /// when it ends, so rows baked while a provider was failing catch up.
  void _onEmoteReloading(bool reloading) {
    if (reloading) {
      _healAll = true;
      return;
    }
    restampAllChannels();
    _healAll = false;
  }

  /// Gives the recent rows of [twitchIds] the personal emotes that landed
  /// after their messages did.
  void _onPersonalSendersChanged(Set<String> twitchIds) {
    for (final name in List.of(chat.names)) {
      chat
          .channelFor(name)
          ?.restampSenderEmotes(
            twitchIds,
            (msg) => _parseForChannel(msg, name).tokens,
          );
    }
  }

  /// Detaches the catalog listener. The provider owns teardown.
  void dispose() {
    emoteManager.store.removeListener(_onCatalogChanged);
    emoteManager.removePersonalSendersListener(_onPersonalSendersChanged);
    _removeReloadListener?.call();
  }

  /// Retroactive mention scan, run once on login: evaluates ping rules against
  /// rows already buffered and mirrors the hits. Does not count unread.
  void scanForMentions() {
    if (session.login == null) return;
    final hits = <TwitchMessage>[];
    for (final name in chat.names) {
      final items = chat.channelFor(name)?.messages.items;
      if (items == null) continue;
      for (final msg in items) {
        if (msg.highlight != null) continue;
        _policy.applyPingHighlight(msg, mentionOnly: true);
        if ((msg.highlight?.hasMention ?? false) && !chat.filter.hides(msg)) {
          hits.add(msg);
        }
      }
    }
    if (hits.isNotEmpty) {
      chat.mirrorMentions(hits, maxMessages: maxMessages());
    }
  }

  /// Refetches the joined channels whose newest row predates [at], the
  /// reconnect: one already holding a row from after it lost nothing to fill.
  /// The kernel version bumps drive the UI, so nothing batches here.
  void refetchAll({DateTime? at}) {
    final since = at ?? now();
    for (final channel in List.of(chat.names)) {
      final newest = _newestAt(channel);
      if (newest != null && !newest.isBefore(since)) continue;
      unawaited(refetchHistory(channel));
    }
  }

  /// [channel]'s newest row that is not a system line, null when it holds
  /// none. Rows arrive newest first.
  DateTime? _newestAt(String channel) {
    for (final m in chat.channelFor(channel)?.messages.items ?? const []) {
      if (!m.isSystem) return m.timestamp;
    }
    return null;
  }

  /// Runs a reconnect refetch that arrived while the first history load was
  /// still in flight.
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
      // Messages recovered from history after a reconnect gap are marked as
      // backfill so they render greyed out, distinct from live chat.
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
