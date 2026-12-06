import 'dart:ui' show Color;

import '../../emotes/emote.dart';
import '../../models/twitch_message.dart';
import 'info.dart';
import 'messages.dart';
import 'moderation.dart';
import 'points.dart';
import 'threads.dart';
import 'unread.dart';

/// Outcome of one live ingest, computed once inside the verb. The caller
/// drives cross-channel aggregates from these flags instead of re-deciding
/// the same rules, so the two can never drift apart.
class ReceiveResult {
  const ReceiveResult({
    required this.inserted,
    required this.mentioned,
    required this.countMention,
    this.unreadFlipped = false,
    this.evictedMentions = 0,
  });

  final bool inserted;

  /// Mention-tier row from someone else: mirror it and notify.
  final bool mentioned;

  /// Mention aggregate rule: mention, not own, not history, not selected.
  final bool countMention;

  /// Whether this row turned the channel's unread dot on.
  final bool unreadFlipped;

  /// Counted mentions this ingest's eviction already dropped from the
  /// channel count. The root moves its total by the same, so the two
  /// cannot drift apart while the buffer trims under load.
  final int evictedMentions;
}

/// One joined channel: composition root for its single-concern owners.
/// Ingest runs here so dedup, truncate, thread index, and unread stay atomic.
class Channel {
  Channel({
    required this.name,
    DateTime Function()? now,
    String Function(SystemLine line)? systemText,
  }) : messages = Messages(channel: name, now: now, systemText: systemText),
       threads = Threads(now: now),
       unread = Unread(),
       moderation = Moderation(now: now),
       points = Points(),
       info = ChannelInfo();

  final String name;

  /// Read these freely. Mutate only through the [Channel] verbs ([receive],
  /// [receiveHistory], [truncate], [removeMessages], [markDeleted],
  /// [markUserDeleted], [markAllDeleted]); row-scoped moderation edits use
  /// these, not the narrow `Messages` verbs, so unread reconciliation runs.
  /// Mutating a child from outside skips the dedup, decay, index, and unread
  /// steps those verbs guarantee.
  final Messages messages;
  final Threads threads;
  final Unread unread;
  final Moderation moderation;
  final Points points;
  final ChannelInfo info;

  /// Ingest facts the mention reconcile needs after eviction: the account's
  /// own login and the hide rule. System and header paths have neither.
  String? _ownLogin;
  bool Function(TwitchMessage)? _hides;

  /// One live message. Runs children in order: add, decay, index, unread.
  ReceiveResult receive(
    TwitchMessage msg, {
    required int maxMessages,
    required bool isSelected,
    required String? ownLogin,
    bool hidden = false,
    bool Function(TwitchMessage)? hides,
  }) {
    final change = messages.add(
      msg,
      maxMessages: maxMessages,
      buildExemptions: () => threads.exemptions,
    );
    if (ownLogin != null) _ownLogin = ownLogin;
    if (hides != null) _hides = hides;
    if (!change.inserted) {
      return const ReceiveResult(
        inserted: false,
        mentioned: false,
        countMention: false,
      );
    }
    threads.decay(change.evicted);
    final own =
        ownLogin != null && msg.login.toLowerCase() == ownLogin.toLowerCase();
    threads.indexOne(msg, lookupRoot: messages.byId, own: own);
    final mention = msg.highlight?.hasMention ?? false;
    // Own and hidden rows count for nothing.
    if (own || hidden) {
      return ReceiveResult(
        inserted: true,
        mentioned: false,
        countMention: false,
        evictedMentions: change.evicted.isEmpty ? 0 : _reconcileUnread(hides),
      );
    }
    final flipped = unread.note(
      isMention: mention,
      isHistory: msg.isHistory,
      isSystem: msg.isSystem,
      isSelected: isSelected,
    );
    return ReceiveResult(
      inserted: true,
      mentioned: mention,
      countMention: mention && !msg.isHistory && !isSelected,
      unreadFlipped: flipped,
      evictedMentions: change.evicted.isEmpty ? 0 : _reconcileUnread(hides),
    );
  }

  /// A live batch with uniform flags. Loops [receive] so the single-row laws
  /// stay in one place; the root mirrors and counts once afterwards.
  ({
    List<TwitchMessage> inserted,
    List<TwitchMessage> mentioned,
    int counted,
    bool unreadFlipped,
    int evictedMentions,
  })
  receiveAll(
    List<TwitchMessage> msgs, {
    required int maxMessages,
    required bool isSelected,
    required String? ownLogin,
    bool hidden = false,
    bool Function(TwitchMessage)? hides,
  }) {
    final inserted = <TwitchMessage>[];
    final mentioned = <TwitchMessage>[];
    var counted = 0;
    var flipped = false;
    var evicted = 0;
    for (final msg in msgs) {
      final result = receive(
        msg,
        maxMessages: maxMessages,
        isSelected: isSelected,
        ownLogin: ownLogin,
        hidden: hidden,
        hides: hides,
      );
      if (!result.inserted) continue;
      inserted.add(msg);
      if (result.mentioned) mentioned.add(msg);
      if (result.countMention) {
        counted++;
      } else if (result.unreadFlipped) {
        flipped = true;
      }
      evicted += result.evictedMentions;
    }
    return (
      inserted: inserted,
      mentioned: mentioned,
      counted: counted,
      unreadFlipped: flipped,
      evictedMentions: evicted,
    );
  }

  /// A held message from AutoMod: inserts the inline review row only. No
  /// unread, mention, thread, or archive work.
  void receiveHeld(TwitchMessage msg) => messages.addHeld(msg);

  /// Drops a held row when it is approved, denied, or expires.
  bool removeHeld(String messageId) => messages.removeHeld(messageId);

  /// History/backfill batch. No unread or mention counting. Touches activity
  /// and lifts the connect line in the same step, so callers never write
  /// channel children directly. Trims drop counted mentions from the
  /// channel count and report them, so the root can move its total.
  ({MergeOutcome outcome, int droppedMentions}) receiveHistory(
    List<TwitchMessage> prepared, {
    required Iterable<TwitchMessage> rawHistory,
    required int maxMessages,
    bool Function(TwitchMessage)? hides,
  }) {
    final outcome = messages.mergeHistory(
      prepared,
      rawHistory: rawHistory,
      maxMessages: maxMessages,
      buildExemptions: () => threads.exemptions,
    );
    threads.decay(outcome.evicted);
    if (outcome.inserted.isNotEmpty) {
      threads.index(outcome.inserted, lookupRoot: messages.byId);
    }
    if (outcome.inserted.isNotEmpty) {
      info.touch();
      moveConnectedToTop();
    }
    final dropped = outcome.evicted.isEmpty ? 0 : _reconcileUnread(hides);
    return (outcome: outcome, droppedMentions: dropped);
  }

  bool moveConnectedToTop() => messages.moveConnectedToTop();

  /// Heals rows baked before their emote catalog landed. Delegates to the
  /// buffer verb; no order, count, or index changes, so no decay run.
  int restampPartialEmotes(
    ({List<EmoteToken>? tokens, bool complete}) Function(TwitchMessage msg)
    resolve,
  ) => messages.restampPartialEmotes(resolve);

  /// Heals every row after a manual emote reload. Same delegation as
  /// [restampPartialEmotes].
  int restampAllEmotes(
    ({List<EmoteToken>? tokens, bool complete}) Function(TwitchMessage msg)
    resolve,
  ) => messages.restampAllEmotes(resolve);

  /// Drops tokens for emotes 7TV confirmed gone. See [Messages.dropEmotes].
  int dropEmotes(Set<String> ids) => messages.dropEmotes(ids);

  /// Reruns the keyword rules over every row; see [Messages.rewriteRows].
  int rewriteRows(bool Function(TwitchMessage msg) rewrite) =>
      messages.rewriteRows(rewrite);

  /// Heals the recent rows of senders whose personal emotes just landed.
  int restampSenderEmotes(
    Set<String> userIds,
    List<EmoteToken>? Function(TwitchMessage msg) resolve,
  ) => messages.restampSenderEmotes(userIds, resolve);

  /// Retro-inserts a redemption header above an already-buffered chat line.
  /// System rows skip unread counting; a trim drops counted mentions from the
  /// channel count and reports them, so the root can move its total.
  ({bool inserted, int droppedMentions}) insertHeaderAbove(
    String targetMessageId,
    TwitchMessage header, {
    required int maxMessages,
  }) {
    final change = messages.insertAfter(
      targetMessageId,
      header,
      maxMessages: maxMessages,
      buildExemptions: () => threads.exemptions,
    );
    if (!change.inserted) {
      return (inserted: false, droppedMentions: 0);
    }
    threads.decay(change.evicted);
    return (
      inserted: true,
      droppedMentions: change.evicted.isEmpty ? 0 : _reconcileUnread(_hides),
    );
  }

  /// Adds the loading-history line with a stable id so removal is exact.
  void addLoadingHistory() => messages.addSystem(
    messages.systemText(SystemLine.loadingHistory),
    messageId: Messages.loadingHistoryId,
  );

  /// Removes the loading-history line by its stable id.
  bool removeLoadingHistory() => messages.removeLoadingHistory();

  /// Single writer for the history-loaded flag.
  void setHistoryLoaded(bool loaded) => info.setHistoryLoaded(loaded);

  /// Single writer for the held-moderation queue (channel leave, account switch).
  void clearHeldModeration() => moderation.clearHeld();

  /// Removes every row matching [test] plus its thread index entries in one
  /// step. Returns the removed rows and the counted mentions the sweep
  /// dropped from the channel count. Blocked-message sweeps use this so a
  /// caller cannot forget the decay.
  ({List<TwitchMessage> removed, int droppedMentions}) removeMessages(
    bool Function(TwitchMessage) test, {
    bool Function(TwitchMessage)? hides,
  }) {
    final removed = messages.items.where(test).toList();
    if (removed.isEmpty) return (removed: const [], droppedMentions: 0);
    messages.removeWhere(test);
    threads.decay(removed);
    return (removed: removed, droppedMentions: _reconcileUnread(hides));
  }

  /// Standalone prune outside ingest (settings cap change, join progress).
  /// Truncates plus decays in one step; bumps when rows fell off. Counted
  /// mentions trimmed away drop from the channel count; the returned count
  /// lets the root move its total by the same.
  int truncate(int maxMessages, [bool Function(TwitchMessage)? hides]) {
    final evicted = messages.truncate(maxMessages, () => threads.exemptions);
    if (evicted.isEmpty) return 0;
    threads.decay(evicted);
    messages.version.value++;
    return _reconcileUnread(hides);
  }

  /// Marks the non-system row with [messageId] deleted. Counted mentions
  /// deleted away drop from the channel count; the returned count lets the
  /// root move its total by the same.
  ({bool marked, int droppedMentions}) markDeleted(
    String messageId, {
    bool Function(TwitchMessage)? hides,
  }) {
    final marked = messages.markDeleted(messageId);
    if (!marked) return (marked: false, droppedMentions: 0);
    return (marked: true, droppedMentions: _reconcileUnread(hides));
  }

  /// Marks every non-system row from [login] deleted, with the same unread
  /// reconciliation as [markDeleted].
  ({bool changed, int droppedMentions}) markUserDeleted(
    String login, {
    bool Function(TwitchMessage)? hides,
  }) {
    final changed = messages.markUserDeleted(login);
    if (!changed) return (changed: false, droppedMentions: 0);
    return (changed: true, droppedMentions: _reconcileUnread(hides));
  }

  /// Marks every non-system message deleted, with the same unread
  /// reconciliation as [markDeleted]. The channel count falls to zero.
  int markAllDeleted({bool Function(TwitchMessage)? hides}) {
    messages.markAllDeleted();
    return _reconcileUnread(hides);
  }

  /// Lowers the channel mention count to what the buffer still shows. The
  /// predicate is the caller-owned hide rule; own rows, history, system and
  /// deleted rows count for nothing. Returns the dropped count so the root
  /// can move its total by the same.
  int _reconcileUnread(bool Function(TwitchMessage)? hides) {
    final before = unread.mentionCount;
    if (before == 0) return 0;
    final hide = hides ?? _hides ?? _showAll;
    final own = _ownLogin?.toLowerCase();
    var remaining = 0;
    for (final m in messages.items) {
      if (m.isSystem || m.isHistory || m.deleted) continue;
      if (!(m.highlight?.hasMention ?? false)) continue;
      if (own != null && m.login.toLowerCase() == own) continue;
      if (!hide(m)) remaining++;
    }
    return unread.dropMentions(remaining);
  }

  /// Applies the current hide rule to the channel count, for a rule change
  /// that did not touch the buffer. Returns the dropped count.
  int reconcileMentions(bool Function(TwitchMessage)? hides) =>
      _reconcileUnread(hides);

  static bool _showAll(TwitchMessage _) => false;

  /// Inserts a system row and prunes the buffer in one step. Returns whether
  /// the row landed and how many counted mentions the trim dropped.
  ({bool added, int droppedMentions}) addSystemMessage(
    String text, {
    Color? accent,
    String? messageId,
    required int maxMessages,
  }) {
    if (!messages.addSystem(text, accent: accent, messageId: messageId)) {
      return (added: false, droppedMentions: 0);
    }
    return (added: true, droppedMentions: truncate(maxMessages));
  }

  /// Inserts a system row at its [at] position (see [Messages.addSystemAt])
  /// and prunes the buffer in one step. Returns false without pruning when a
  /// repeated id folds the row away.
  ({bool added, int droppedMentions}) addSystemMessageAt(
    String text, {
    required String messageId,
    required DateTime at,
    required int maxMessages,
    Color? accent,
  }) {
    if (!messages.addSystemAt(
      text,
      messageId: messageId,
      at: at,
      accent: accent,
    )) {
      return (added: false, droppedMentions: 0);
    }
    return (added: true, droppedMentions: truncate(maxMessages));
  }

  /// Inserts a connect-state row (see [Messages.addConnStatus]) and prunes
  /// the buffer in one step. Returns false when folding dropped it.
  ({bool added, int droppedMentions}) addConnStatus(
    SystemLine status, {
    required int maxMessages,
  }) {
    if (!messages.addConnStatus(status)) {
      return (added: false, droppedMentions: 0);
    }
    return (added: true, droppedMentions: truncate(maxMessages));
  }

  void clearForAccountSwitch() {
    unread.clearForAccountSwitch();
    moderation.clearForAccountSwitch();
    points.clearForAccountSwitch();
  }

  void dispose() {
    messages.dispose();
    threads.dispose();
    unread.dispose();
    moderation.dispose();
    points.dispose();
    info.dispose();
  }
}
