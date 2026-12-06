import '../chat/channel/moderation.dart';
import '../chat/chat.dart';
import '../client/session.dart';
import '../eventsub/decode/events.dart';
import '../l10n/l10n.dart';
import '../util/duration_format.dart';
import '../util/mod_activity_format.dart' show banNoticeText, formatModActivity;

/// One IRC ban/timeout, tracked for stack folding: repeated identical
/// moderation events inside the dedup window collapse into one system line
/// with a "(N times)" suffix.
class _BanMeta {
  final String user;
  final bool isTimeout;
  int stackCount = 1;
  DateTime lastEvent;
  String? firstMessageId;

  _BanMeta({
    required this.user,
    required this.isTimeout,
    required this.lastEvent,
  });
}

/// Single ingest owner for moderation facts. IRC echoes and the EventSub
/// `channel.moderate` stream both route here, so the precedence rule (EventSub
/// when its subscription is live, IRC otherwise) is decided once, and the
/// kernel write, system line, feed row, and analytics report happen once per
/// real action.
class ModerationHub {
  ModerationHub({
    required this.chat,
    required this.session,
    required this.isModerationActive,
    required this.onSystemMessage,
    this.onAnalyticsModeration,
    this.onArchiveModeration,
    required this.onSelfTimeoutArmed,
    required this.onSelfTimeoutCleared,
    this.strings = englishStrings,
    this._now = DateTime.now,
  });

  /// Injectable so tests move the ban-window clock by hand.
  final DateTime Function() _now;

  final Chat chat;
  final Session session;
  final bool Function(String channel) isModerationActive;

  /// Whether EventSub owns moderation facts for [channel]: the single
  /// precedence query every ingest path asks instead of re-checking the
  /// subscription state itself. True while channel.moderate v2 is live;
  /// IRC echoes and complements defer to it, otherwise they apply directly.
  bool ownsChannel(String channel) => isModerationActive(channel);
  final void Function(String channel, String text) onSystemMessage;
  final void Function(String channel, bool isTimeout)? onAnalyticsModeration;

  /// Deletes for the history archive: rows by [login] (everyone when null)
  /// from [from] to [to]. Archived rows never change, so these apply on read.
  final void Function(
    String channel,
    String? login,
    DateTime from,
    DateTime to,
  )?
  onArchiveModeration;

  /// Arms the manager-owned send gate when our own timeout lands.
  final void Function(String channel, DateTime until) onSelfTimeoutArmed;

  /// Clears the manager-owned send gate on unban/untimeout.
  final void Function(String channel) onSelfTimeoutCleared;
  final AppLocalizations Function() strings;

  /// Archives a delete of the row [messageId], before the kernel marks it.
  void _archiveDelete(String channel, String messageId) {
    final sink = onArchiveModeration;
    if (sink == null) return;
    final msg = chat.channelFor(channel)?.messages.byId(messageId);
    if (msg == null || msg.isSystem) return;
    sink(channel, msg.login, msg.timestamp, msg.timestamp);
  }

  /// Archives a clear of [login] (everyone when null) over what the buffer
  /// holds and at least the last [_clearReach], so history read above the
  /// buffer fades too.
  void _archiveClear(String channel, String? login) {
    final sink = onArchiveModeration;
    if (sink == null) return;
    final items = chat.channelFor(channel)?.messages.items ?? const [];
    final now = _now();
    var from = now.subtract(_clearReach);
    var to = now;
    if (items.isNotEmpty) {
      if (items.last.timestamp.isBefore(from)) from = items.last.timestamp;
      // Row times are Twitch's clock; the newest row covers a phone behind.
      if (items.first.timestamp.isAfter(to)) to = items.first.timestamp;
    }
    sink(channel, login?.toLowerCase(), from, to);
  }

  static const _clearReach = Duration(hours: 1);

  final _recentBanMeta = <String, List<_BanMeta>>{};
  static const _banDedupWindowSeconds = 10;

  // ---- IRC echoes ----------------------------------------------------------

  void onIrcDelete({
    required String channel,
    required String messageId,
    required String user,
    required String text,
  }) {
    final moderate = ownsChannel(channel);
    if (!moderate) _archiveDelete(channel, messageId);
    final found = chat.markDeleted(channel, messageId);
    // While channel.moderate v2 is active, deletions come from EventSub (with
    // moderator and body) - skip the IRC system line.
    if (found && !moderate) {
      onSystemMessage(channel, strings().ircMessageDeleted(user, text));
    }
  }

  void onIrcClear(String channel) {
    // With channel.moderate active, clears come from EventSub with the
    // moderator's name - skip the IRC copy.
    if (ownsChannel(channel)) return;
    _archiveClear(channel, null);
    chat.markAllDeleted(channel);
    onSystemMessage(channel, strings().chatWasCleared);
  }

  void onIrcBan({
    required String channel,
    required String user,
    required bool isTimeout,
    required int? duration,
  }) {
    final moderate = ownsChannel(channel);
    if (!moderate) _archiveClear(channel, user);
    chat.markUserDeleted(channel, user);
    _armSelfTimeout(channel, user, isTimeout, duration);
    // While channel.moderate v2 is active, the EventSub copy reports analytics
    // and renders the line, so the IRC copy stops here. This is the one place
    // the precedence is decided.
    if (moderate) return;
    onAnalyticsModeration?.call(channel, isTimeout);
    chat
        .channelFor(channel)
        ?.moderation
        .putBan(
          BanEntry(
            at: _now(),
            channel: channel,
            login: user,
            expiresAt: isTimeout && duration != null
                ? _now().add(Duration(seconds: duration))
                : null,
            moderator: '',
          ),
        );
    final result = _processBanInChannel(channel, user, isTimeout);
    final isSelf = user.toLowerCase() == session.login?.toLowerCase();
    final base = banNoticeText(
      strings(),
      user: user,
      isTimeout: isTimeout,
      durationSec: duration,
      self: isSelf,
    );
    final text = result.stackCount > 1
        ? strings().banLineStacked(base, result.stackCount)
        : strings().banLine(base);

    final firstId = result.meta.firstMessageId;
    // A first line that left the buffer is replaced by a fresh one.
    if (result.stackCount > 1 &&
        firstId != null &&
        (chat.channelFor(channel)?.messages.updateText(firstId, text) ??
            false)) {
      chat.touchMentionRow(firstId);
      return;
    }
    onSystemMessage(channel, text);
    final msgs = chat.channelFor(channel)?.messages.items;
    result.meta.firstMessageId = msgs != null && msgs.isNotEmpty
        ? msgs.first.messageId
        : null;
  }

  /// IRC-only ban/stack tracking within a 10s window (IRC is the single ban
  /// source since EventSub channel.ban subscriptions were dropped).
  ({int stackCount, _BanMeta meta}) _processBanInChannel(
    String channel,
    String user,
    bool isTimeout,
  ) {
    final now = _now();
    // Sweep every channel so idle ones do not keep expired metas.
    _recentBanMeta.removeWhere((_, list) {
      list.removeWhere(
        (m) => now.difference(m.lastEvent).inSeconds >= _banDedupWindowSeconds,
      );
      return list.isEmpty;
    });
    final metas = _recentBanMeta.putIfAbsent(channel, () => []);

    final existing = metas.cast<_BanMeta?>().firstWhere(
      (m) => m!.user == user && m.isTimeout == isTimeout,
      orElse: () => null,
    );

    if (existing != null) {
      existing.stackCount++;
      existing.lastEvent = now;
      return (stackCount: existing.stackCount, meta: existing);
    }

    final meta = _BanMeta(user: user, isTimeout: isTimeout, lastEvent: now);
    metas.add(meta);
    return (stackCount: 1, meta: meta);
  }

  void _armSelfTimeout(
    String channel,
    String user,
    bool isTimeout,
    int? duration,
  ) {
    final selfLogin = session.login?.toLowerCase();
    if (selfLogin == null || user.toLowerCase() != selfLogin) return;
    // Zero-length timeouts are already spent - don't arm a gate for them.
    if (isTimeout && duration != null && duration > 0) {
      onSelfTimeoutArmed(channel, _now().add(Duration(seconds: duration)));
    }
  }

  // ---- EventSub channel.moderate ------------------------------------------

  // channel.moderate v2 events in channels with an active subscription:
  // renders moderation system messages, applies message deletions, tracks the
  // ban roster and warn log, and logs every action to the feed.
  void onModeration(ModerationEvent event) {
    if (!ownsChannel(event.channel)) return;

    final mod = event.moderatorName;
    final target = event.targetName;
    final targetLogin = event.targetLogin;
    final selfLogin = session.login?.toLowerCase();
    final isSelfTarget =
        targetLogin != null &&
        selfLogin != null &&
        targetLogin.toLowerCase() == selfLogin;
    final reason = (event.reason != null && event.reason!.isNotEmpty)
        ? strings().quotedSuffix(event.reason!)
        : '';

    final entry = ModActivityEntry(
      at: _now(),
      channel: event.channel,
      action: event.rawAction,
      moderator: mod,
      target: target,
      reason: event.reason,
      durationSeconds: event.durationSeconds,
      terms: event.terms,
    );
    final line = formatModActivity(entry, l: strings());
    // A malformed event can omit the target; the formatter's 'someone'
    // fallback would replace the old literal "null", so keep that case.
    String lineOr(String raw) => target == null ? raw : line;
    void feed() => chat.channelFor(event.channel)?.moderation.addFeed(entry);

    switch (event.action) {
      case ModerationAction.delete:
        if (event.messageId != null) {
          _archiveDelete(event.channel, event.messageId!);
          chat.markDeleted(event.channel, event.messageId!);
        }
        final body =
            (event.messageBody != null && event.messageBody!.isNotEmpty)
            ? strings().quotedSuffix(event.messageBody!)
            : '';
        onSystemMessage(
          event.channel,
          strings().modDeletedMessage(
            mod,
            target ?? strings().modActSomeone,
            body,
          ),
        );
        feed();
        break;
      case ModerationAction.clear:
        _archiveClear(event.channel, null);
        chat.markAllDeleted(event.channel);
        onSystemMessage(event.channel, line);
        feed();
        break;
      case ModerationAction.ban:
      case ModerationAction.timeout:
        onAnalyticsModeration?.call(
          event.channel,
          event.action == ModerationAction.timeout,
        );
        if (targetLogin != null) {
          _archiveClear(event.channel, targetLogin);
          chat.markUserDeleted(event.channel, targetLogin);
          chat
              .channelFor(event.channel)
              ?.moderation
              .putBan(
                BanEntry(
                  at: _now(),
                  channel: event.channel,
                  login: targetLogin,
                  expiresAt:
                      event.action == ModerationAction.timeout &&
                          event.durationSeconds != null
                      ? _now().add(Duration(seconds: event.durationSeconds!))
                      : null,
                  reason: event.reason,
                  moderator: mod,
                ),
              );
        }
        final duration = event.durationSeconds != null
            ? strings().forDuration(formatSeconds(event.durationSeconds!))
            : '';
        if (isSelfTarget &&
            event.action == ModerationAction.timeout &&
            event.durationSeconds != null &&
            // Zero-length timeouts are already spent - no gate to arm.
            event.durationSeconds! > 0) {
          onSelfTimeoutArmed(
            event.channel,
            _now().add(Duration(seconds: event.durationSeconds!)),
          );
        }
        onSystemMessage(
          event.channel,
          isSelfTarget
              ? (event.action == ModerationAction.timeout
                    ? strings().selfTimedOutBy(duration, reason, mod)
                    : strings().selfBannedBy(reason, mod))
              : lineOr(
                  event.action == ModerationAction.timeout
                      ? strings().modTimedOut(mod, '$target', duration, reason)
                      : strings().modBanned(mod, '$target', reason),
                ),
        );
        feed();
        break;
      case ModerationAction.unban:
      case ModerationAction.untimeout:
        if (isSelfTarget) onSelfTimeoutCleared(event.channel);
        if (targetLogin != null) {
          chat.channelFor(event.channel)?.moderation.removeBan(targetLogin);
        }
        onSystemMessage(
          event.channel,
          isSelfTarget
              ? strings().selfUnbannedBy(mod)
              : lineOr(strings().modUnbanned(mod, '$target')),
        );
        feed();
        break;
      case ModerationAction.mod:
        onSystemMessage(
          event.channel,
          lineOr(strings().modModded(mod, '$target')),
        );
        feed();
        break;
      case ModerationAction.unmod:
        onSystemMessage(
          event.channel,
          lineOr(strings().modUnmodded(mod, '$target')),
        );
        feed();
        break;
      case ModerationAction.vip:
        onSystemMessage(
          event.channel,
          lineOr(strings().modAddedVip(mod, '$target')),
        );
        feed();
        break;
      case ModerationAction.unvip:
        onSystemMessage(
          event.channel,
          lineOr(strings().modRemovedVip(mod, '$target')),
        );
        feed();
        break;
      case ModerationAction.warn:
        if (targetLogin != null && targetLogin.isNotEmpty) {
          chat
              .channelFor(event.channel)
              ?.moderation
              .addWarning(
                WarnEntry(
                  at: _now(),
                  channel: event.channel,
                  target: targetLogin,
                  moderator: mod,
                  reason: event.reason,
                ),
              );
        }
        onSystemMessage(
          event.channel,
          lineOr(strings().modWarned(mod, '$target', reason)),
        );
        feed();
        break;
      case ModerationAction.slow:
      case ModerationAction.slowOff:
      case ModerationAction.followers:
      case ModerationAction.followersOff:
      case ModerationAction.emoteOnly:
      case ModerationAction.emoteOnlyOff:
      case ModerationAction.subscribers:
      case ModerationAction.subscribersOff:
      case ModerationAction.uniqueChat:
      case ModerationAction.uniqueChatOff:
      case ModerationAction.raid:
      case ModerationAction.unraid:
        feed();
        onSystemMessage(event.channel, line);
        break;
      case ModerationAction.addBlockedTerm:
      case ModerationAction.removeBlockedTerm:
      case ModerationAction.addPermittedTerm:
      case ModerationAction.removePermittedTerm:
        feed();
        chat.channelFor(event.channel)?.moderation.touchTerms();
        onSystemMessage(event.channel, line);
        break;
      case ModerationAction.approveUnbanRequest:
      case ModerationAction.denyUnbanRequest:
        feed();
        chat.channelFor(event.channel)?.moderation.touchInbox();
        onSystemMessage(
          event.channel,
          target != null && target.isNotEmpty
              ? line
              : event.action == ModerationAction.approveUnbanRequest
              ? strings().modApprovedUnbanRequest(mod, reason)
              : strings().modDeniedUnbanRequest(mod, reason),
        );
        break;
      case ModerationAction.unknown:
        // Future actions still land in the feed under their wire name.
        feed();
        break;
    }
  }
}
