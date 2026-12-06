import 'dart:ui' show Color;

import 'package:flutter/foundation.dart';

import '../models/twitch_message.dart';
import 'channel/channel.dart';
import 'channel/messages.dart' show MergeOutcome, SystemLine;
import 'chat_filter.dart';
import 'mentions.dart';

/// Cross-channel chat root: registry and aggregate totals. Per-channel laws
/// live in [Channel]; this owns ordering and drop paths. Identity lives in
/// `Session`, outside the kernel.
class Chat {
  Chat({
    String mentionsChannel = '@mentions',
    DateTime Function()? now,
    this.systemText,
  }) : _now = now ?? DateTime.now,
       mentions = Mentions(channel: mentionsChannel, now: now) {
    filter.changed.add(_recountAll);
  }

  final DateTime Function() _now;

  /// Display text for kernel-authored system rows in every channel.
  final String Function(SystemLine line)? systemText;

  final Map<String, Channel> _channels = {};
  final List<String> _order = [];

  final Mentions mentions;

  /// Rows every channel hides; they are kept, never counted.
  final filter = ChatFilter();

  int _unreadMentions = 0;
  int _unreadWhispers = 0;

  /// Unread mention total across all channels.
  int get unreadMentions => _unreadMentions;

  /// Unseen whispers, the subset of the bell count the whispers tab clears.
  /// Single owner: panels read this instead of keeping their own counter.
  int get whisperUnread => _unreadWhispers;
  final ValueNotifier<int> mentionsBump = ValueNotifier(0);
  final ValueNotifier<int> unreadVersion = ValueNotifier(0);

  final ValueNotifier<Set<String>> loadFailedChannels = ValueNotifier(const {});

  List<String> get names => List.unmodifiable(_order);
  int get length => _order.length;
  bool contains(String name) => _channels.containsKey(name);
  Channel? channelFor(String name) => _channels[name];

  void recordLoadFailure(String channel, String kind) {
    _channels[channel]?.info.recordLoadFailure(kind);
    rebuildLoadFailures();
  }

  void clearLoadFailure(String channel, [String? kind]) {
    _channels[channel]?.info.clearLoadFailure(kind);
    rebuildLoadFailures();
  }

  void reorder(List<String> reordered) {
    _order
      ..clear()
      ..addAll(reordered.where(_channels.containsKey));
  }

  Channel ensure(String name) {
    final existing = _channels[name];
    if (existing != null) return existing;
    final channel = Channel(name: name, now: _now, systemText: systemText);
    _channels[name] = channel;
    _order.add(name);
    return channel;
  }

  // ---- Ingest --------------------------------------------------------------

  /// One live message: the channel verb plus the root-owned cross-channel
  /// writes. The root mirrors mention rows into the @mentions buffer and moves
  /// the totals, so callers never perform those writes and the two ingest paths
  /// cannot drift apart.
  ReceiveResult receive(
    String channel,
    TwitchMessage msg, {
    required int maxMessages,
    required bool isSelected,
    required String? ownLogin,
  }) {
    final target = _channels[channel];
    if (target == null) {
      return const ReceiveResult(
        inserted: false,
        mentioned: false,
        countMention: false,
      );
    }
    final result = target.receive(
      msg,
      maxMessages: maxMessages,
      isSelected: isSelected,
      ownLogin: ownLogin,
      hidden: filter.hides(msg),
      hides: filter.hides,
    );
    if (!result.inserted) return result;
    if (result.mentioned) {
      mirrorMentions([msg], maxMessages: maxMessages);
    }
    if (result.countMention) {
      noteMention();
    } else if (result.unreadFlipped) {
      // A dot already on renders the same, so repeat rows skip the tab rebuild.
      noteUnread();
    }
    _dropRootMentions(result.evictedMentions);
    return result;
  }

  /// One history batch: the channel verb plus the root-owned mention mirror.
  /// Backfill never counts unread, and own rows are not mirrored, so live and
  /// history share one mention predicate. Trims drop counted mentions from
  /// both the channel and the root total.
  MergeOutcome receiveHistory(
    String channel,
    List<TwitchMessage> prepared, {
    required Iterable<TwitchMessage> rawHistory,
    required int maxMessages,
    required String? ownLogin,
  }) {
    final target = ensure(channel);
    final (outcome: merge, droppedMentions: dropped) = target.receiveHistory(
      prepared,
      rawHistory: rawHistory,
      maxMessages: maxMessages,
      hides: filter.hides,
    );
    List<TwitchMessage>? mirrored;
    for (final m in merge.inserted) {
      if (isMentionRow(m, ownLogin)) (mirrored ??= []).add(m);
    }
    if (mirrored != null) {
      mirrorMentions(mirrored, maxMessages: maxMessages);
    }
    _dropRootMentions(dropped);
    return merge;
  }

  /// A live batch: the channel verb per row plus the root-owned cross-channel
  /// writes once. Mention rows mirror in one call and the totals move once,
  /// so a burst rebuilds the bell and the inbox a single time. [receive]
  /// stays the single-row wrapper.
  ({int inserted, int mentioned, int counted}) receiveAll(
    String channel,
    List<TwitchMessage> msgs, {
    required int maxMessages,
    required bool isSelected,
    required String? ownLogin,
  }) {
    final target = _channels[channel];
    if (target == null || msgs.isEmpty) {
      return (inserted: 0, mentioned: 0, counted: 0);
    }
    final mirrored = <TwitchMessage>[];
    var inserted = 0;
    var counted = 0;
    var dropped = 0;
    var flipped = false;
    for (final msg in msgs) {
      final result = target.receive(
        msg,
        maxMessages: maxMessages,
        isSelected: isSelected,
        ownLogin: ownLogin,
        hidden: filter.hides(msg),
        hides: filter.hides,
      );
      if (!result.inserted) continue;
      inserted++;
      if (result.mentioned) mirrored.add(msg);
      if (result.countMention) {
        counted++;
      } else if (result.unreadFlipped) {
        flipped = true;
      }
      dropped += result.evictedMentions;
    }
    if (mirrored.isNotEmpty) {
      mirrorMentions(mirrored, maxMessages: maxMessages);
    }
    if (counted > 0 || dropped > 0) {
      _setUnreadMentions(_unreadMentions + counted - dropped);
      unreadVersion.value++;
    } else if (flipped) {
      noteUnread();
    }
    return (inserted: inserted, mentioned: mirrored.length, counted: counted);
  }

  /// A held AutoMod row: channel-local inline review only. Deliberately not
  /// [receive], so the root's mention mirror, unread totals, and the ingest
  /// pipeline's archive, analytics, TTS and notification hooks never see it.
  void receiveHeld(String channel, TwitchMessage msg) {
    _channels[channel]?.receiveHeld(msg);
  }

  /// Drops a held row after approval, denial, or expiry.
  void removeHeld(String channel, String messageId) {
    _channels[channel]?.removeHeld(messageId);
  }

  /// Single writer for the @mentions mirror. Live ingest, history backfill, and
  /// the retroactive scan all route through it.
  void mirrorMentions(List<TwitchMessage> rows, {required int maxMessages}) {
    mentions.add(rows, maxMessages: maxMessages);
  }

  void _recountAll() {
    for (final c in _channels.values) {
      _recountUnread(c);
    }
  }

  /// Recomputes a channel's unread mention count from the rows it still
  /// shows after a rule change. Dots survive only while a countable mention
  /// row remains.
  void _recountUnread(Channel c) {
    final dropped = c.reconcileMentions(filter.hides);
    if (dropped == 0) return;
    _setUnreadMentions(_unreadMentions - dropped);
    unreadVersion.value++;
  }

  /// Whether [m] is a mirror-worthy mention row: mention-tier, shown, and
  /// from someone else. Live ingest, history backfill, and the retroactive
  /// scan share this, so the three can never drift apart.
  bool isMentionRow(TwitchMessage m, String? ownLogin) {
    if (!(m.highlight?.hasMention ?? false) || filter.hides(m)) return false;
    return ownLogin == null || m.login.toLowerCase() != ownLogin.toLowerCase();
  }

  // ---- Aggregates ----------------------------------------------------------

  /// Single writer for [unreadMentions]. Every real change bumps [mentionsBump]
  /// so the bell can never go stale; callers that also move channel dots bump
  /// [unreadVersion] themselves.
  void _setUnreadMentions(int value) {
    final next = value < 0 ? 0 : value;
    if (next == _unreadMentions) return;
    _unreadMentions = next;
    mentionsBump.value++;
  }

  void noteMention() {
    _setUnreadMentions(_unreadMentions + 1);
    unreadVersion.value++;
  }

  void noteUnread() {
    unreadVersion.value++;
  }

  /// A whisper arrived while its tab was hidden.
  void noteWhisper() {
    _unreadWhispers++;
    _setUnreadMentions(_unreadMentions + 1);
  }

  /// Whisper traffic that carries no unread (system lines, own sends,
  /// bell-tap clears still refresh the badge).
  void touchMentions() {
    mentionsBump.value++;
  }

  /// The whispers tab consumed [count] unseen whispers. Clamped to what is
  /// still unseen, so a stale count after a bell clear cannot eat mentions.
  void markWhispersSeen(int count) {
    var seen = count;
    if (seen < 0) {
      seen = 0;
    } else if (seen > _unreadWhispers) {
      seen = _unreadWhispers;
    }
    if (seen == 0) return;
    _unreadWhispers -= seen;
    _setUnreadMentions(_unreadMentions - seen);
  }

  /// Selection cleared one channel's dots. Returns cleared mention count.
  int clearUnread(String channel) {
    final c = _channels[channel];
    if (c == null) return 0;
    final unread = c.unread;
    if (!unread.hasUnread && !unread.hasMention) return 0;
    final cleared = unread.clear();
    if (cleared > 0) {
      _setUnreadMentions(_unreadMentions - cleared);
    }
    unreadVersion.value++;
    return cleared;
  }

  void clearAllUnread() {
    for (final c in _channels.values) {
      c.unread.clear();
    }
    _unreadWhispers = 0;
    _setUnreadMentions(0);
    unreadVersion.value++;
  }

  /// An in-place edit of a row mirrored into @mentions (a moderation delete
  /// or edit): the mirror drops its cached tile so the inbox never shows a
  /// stale copy. Skipped when the row is not mirrored.
  void touchMentionRow(String? id) => mentions.touchRow(id);

  /// A mass in-place edit of mirrored rows (a timeout or clear): the mirror
  /// drops every cached tile.
  void touchAllMentions() => mentions.touchAll();

  /// Marks the row [messageId] in [channel] deleted. The single writer for
  /// moderation deletes: the channel verb reconciles its count and the root
  /// moves its total by the same, so evicted mentions cannot linger. The
  /// mirror drops its cached tile in the same step.
  bool markDeleted(String channel, String messageId) {
    final c = _channels[channel];
    if (c == null) return false;
    final (:marked, :droppedMentions) = c.markDeleted(
      messageId,
      hides: filter.hides,
    );
    _dropRootMentions(droppedMentions);
    if (marked) touchMentionRow(messageId);
    return marked;
  }

  /// Marks every row from [user] in [channel] deleted. See [markDeleted].
  bool markUserDeleted(String channel, String user) {
    final c = _channels[channel];
    if (c == null) return false;
    final (:changed, :droppedMentions) = c.markUserDeleted(
      user,
      hides: filter.hides,
    );
    _dropRootMentions(droppedMentions);
    if (changed) touchAllMentions();
    return changed;
  }

  /// Marks every row in [channel] deleted. See [markDeleted].
  void markAllDeleted(String channel) {
    final c = _channels[channel];
    if (c == null) return;
    _dropRootMentions(c.markAllDeleted(hides: filter.hides));
    touchAllMentions();
  }

  /// Prunes [channel] to [maxMessages] rows outside ingest. See [markDeleted].
  void truncateChannel(String channel, int maxMessages) {
    final c = _channels[channel];
    if (c == null) return;
    _dropRootMentions(c.truncate(maxMessages, filter.hides));
  }

  /// Writes a kernel system row and moves the root total by any counted
  /// mentions the trim dropped.
  bool addSystemMessage(
    String channel,
    String text, {
    Color? accent,
    String? messageId,
    required int maxMessages,
  }) {
    final target = _channels[channel];
    if (target == null) return false;
    final result = target.addSystemMessage(
      text,
      accent: accent,
      messageId: messageId,
      maxMessages: maxMessages,
    );
    _dropRootMentions(result.droppedMentions);
    return result.added;
  }

  /// Positioned variant of [addSystemMessage], for stream and status rows.
  bool addSystemMessageAt(
    String channel,
    String text, {
    required String messageId,
    required DateTime at,
    required int maxMessages,
    Color? accent,
  }) {
    final target = _channels[channel];
    if (target == null) return false;
    final result = target.addSystemMessageAt(
      text,
      messageId: messageId,
      at: at,
      maxMessages: maxMessages,
      accent: accent,
    );
    _dropRootMentions(result.droppedMentions);
    return result.added;
  }

  /// Writes a connect-state row and moves the root total by any counted
  /// mentions the trim dropped.
  bool addConnStatus(
    String channel,
    SystemLine status, {
    required int maxMessages,
  }) {
    final target = _channels[channel];
    if (target == null) return false;
    final result = target.addConnStatus(status, maxMessages: maxMessages);
    _dropRootMentions(result.droppedMentions);
    return result.added;
  }

  /// Retro-inserts a redemption header and moves the root total by any
  /// counted mentions the trim dropped.
  bool insertHeaderAbove(
    String channel,
    String targetMessageId,
    TwitchMessage header, {
    required int maxMessages,
  }) {
    final target = _channels[channel];
    if (target == null) return false;
    final result = target.insertHeaderAbove(
      targetMessageId,
      header,
      maxMessages: maxMessages,
    );
    _dropRootMentions(result.droppedMentions);
    return result.inserted;
  }

  /// Moves the root total down by [dropped] counted mentions a channel verb
  /// already dropped from its own count.
  void _dropRootMentions(int dropped) {
    if (dropped == 0) return;
    _setUnreadMentions(_unreadMentions - dropped);
    unreadVersion.value++;
  }

  /// Rebuilds the load-failure aggregate from per-channel info. Skips the
  /// notifier when the set is unchanged, so a tracked load that was already
  /// fine does not rebuild every listening tile.
  void rebuildLoadFailures() {
    final next = <String>{};
    for (final entry in _channels.entries) {
      if (entry.value.info.hasLoadFailure) next.add(entry.key);
    }
    final current = loadFailedChannels.value;
    if (current.length == next.length && current.containsAll(next)) return;
    loadFailedChannels.value = next;
  }

  /// Drops account-scoped per-channel state on an account switch. Keeps
  /// messages, threads, and saved bookmarks; identity lives in `Session`.
  void clearAccountScopedState() {
    for (final c in _channels.values) {
      c.clearForAccountSwitch();
    }
    mentions.clearForAccountSwitch();
    _unreadWhispers = 0;
    _setUnreadMentions(0);
    unreadVersion.value++;
    rebuildLoadFailures();
  }

  /// The only way to remove a channel. Frees all per-channel state.
  void remove(String name) {
    final channel = _channels.remove(name);
    if (channel == null) return;
    _order.remove(name);
    final droppedMentions = channel.unread.mentionCount;
    if (droppedMentions > 0) {
      _setUnreadMentions(_unreadMentions - droppedMentions);
    }
    channel.dispose();
    mentions.removeWhere((m) => m.channel == name);
    unreadVersion.value++;
    rebuildLoadFailures();
  }

  void dispose() {
    for (final c in _channels.values) {
      c.dispose();
    }
    _channels.clear();
    _order.clear();
    mentions.dispose();
    filter.changed.clear();
    mentionsBump.dispose();
    unreadVersion.dispose();
    loadFailedChannels.dispose();
  }
}
