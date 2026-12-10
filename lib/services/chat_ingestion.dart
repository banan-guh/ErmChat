import 'dart:async';

import '../color_utils.dart' show Color;
import '../emotes/emote.dart';
import '../models/emote_fetch_tier.dart';
import '../models/twitch_message.dart';
import '../util/constants.dart' show kWhispersChannel;
import '../util/inflight.dart';
import '../util/perf_probe.dart';
import '../util/log.dart';
import '../irc/decode/codec.dart' show parseIrcChatMessage;
import '../irc/decode/copy.dart' show buildUserNoticeText, userNoticeAccent, userNoticeLabelId;
import '../irc/decode/decoder.dart' show IrcChatDecoder;
import '../eventsub/decode/events.dart' show WhisperEvent;
import '../irc/decode/events.dart' show UserNoticeEvent;
import '../irc/message.dart' show IrcMessage;
import '../irc/transport/read.dart' show IrcReadService;
import '../irc/transport/write.dart' show IrcService;
import '../chat/chat.dart';
import '../client/session.dart';
import '../l10n/l10n.dart';
import 'chat_sender.dart';
import 'emote_manager.dart';
import 'ignore_manager.dart';
import 'message_policy.dart';
import 'moderation_hub.dart';
import 'ping_manager.dart';
import 'pubsub_points_consumer.dart';
import 'twitch_auth.dart';
import 'twitch_badge_service.dart';
import 'user_store.dart';

/// The chat-content domain of the pipeline: turns incoming IRC traffic
/// (PRIVMSG, CLEARMSG, CLEARCHAT, channel clears, own-message echoes) into
/// [Chat] mutations and feature-sink calls. Pure translation: policy
/// lives behind the consulted predicates (pings, ignores, blocks) and every
/// state law lives in the channel.
class ChatIngestion {
  ChatIngestion({
    required this.irc,
    required this.ircRead,
    required this.readDecoder,
    required this.writeDecoder,
    required this.chat,
    required this.session,
    required this.userStore,
    required this.emoteManager,
    required this.badgeService,
    required this.twitchAuth,
    required this.sender,
    required this.moderation,
    this.ignoreManager,
    this.pingManager,
    required this.mentionsChannel,
    required this.getMaxMessagesPerChannel,
    required this.getSelectedChannel,
    this.isBlocked,
    required this.isModerationActive,
    required this.isJoinFailureNotified,
    this.pubSubPoints,
    required this.onSystemMessage,
    this.strings = englishStrings,
    this.onArchiveMessage,
    this.onChatMessage,
    this.onMention,
    this.onWhisper,
  });

  final IrcService irc;
  final IrcReadService ircRead;
  final IrcChatDecoder readDecoder;
  final IrcChatDecoder writeDecoder;
  final Session session;
  final Chat chat;
  final UserStore userStore;
  final EmoteManager emoteManager;
  final TwitchBadgeService badgeService;
  final TwitchAuth twitchAuth;
  final ChatSender sender;
  final ModerationHub moderation;
  final IgnoreManager? ignoreManager;
  final PingManager? pingManager;

  /// PubSub redemption correlator. Null disables headers; the IRC highlight
  /// path still works.
  final PubSubPointsConsumer? pubSubPoints;

  late final ChatMessagePolicy _policy = ChatMessagePolicy(
    ignoreManager: ignoreManager,
    pingManager: pingManager,
    userStore: userStore,
    session: session,
  );

  final String mentionsChannel;
  final int Function() getMaxMessagesPerChannel;
  final String? Function() getSelectedChannel;
  final bool Function(String login)? isBlocked;

  /// Whether the EventSub channel.moderate subscription is active for a
  /// channel; when true, IRC moderation echoes are suppressed in favor of
  /// the richer EventSub copies.
  final bool Function(String channel) isModerationActive;

  /// Whether a join-failure notice was already displayed for the channel;
  /// its raw refusal NOTICE is suppressed as a duplicate then.
  final bool Function(String channel) isJoinFailureNotified;

  final void Function(String channel, String text, {Color? accent, String? messageId}) onSystemMessage;

  /// Current-language strings for app-authored notice labels.
  final AppLocalizations Function() strings;

  final void Function(String channel, TwitchMessage msg)? onArchiveMessage;
  final void Function(String channel, TwitchMessage msg)? onChatMessage;
  final void Function(String channel, TwitchMessage msg)? onMention;
  final void Function(TwitchMessage msg)? onWhisper;

  bool _disposed = false;
  static const _roomStateNoticeIds = {
    'followers_on_zero',
    'followers_on',
    'followers_off',
    'emote_only_on',
    'emote_only_off',
    'r9k_on',
    'r9k_off',
    'subs_on',
    'subs_off',
    'slow_on',
    'slow_off',
  };
  final _inflightSourceData = Inflight<void>();

  /// Subscribes to every content stream. Returns the subscriptions for the
  /// caller's dispose bookkeeping.
  List<StreamSubscription<void>> attach() {
    return [
      readDecoder.onMessage.listen(onMessage),
      readDecoder.onMessageDeleted.listen(
        (event) => moderation.onIrcDelete(
          channel: event.channel,
          messageId: event.messageId,
          user: event.user,
          text: event.deletedMessageText,
        ),
      ),
      readDecoder.onBan.listen(
        (event) => moderation.onIrcBan(
          channel: event.channel,
          user: event.user,
          isTimeout: event.isTimeout,
          duration: event.duration,
        ),
      ),
      readDecoder.onChannelClear.listen((event) => moderation.onIrcClear(event.channel)),
      readDecoder.onOwnMessage.listen(onOwnIrcMessage),
      readDecoder.onNotice.listen((event) {
        if (_disposed) return;
        // With channel.moderate active, room-state changes come from EventSub
        // with structured data - suppress the redundant IRC NOTICE.
        if (isModerationActive(event.channel) && _roomStateNoticeIds.contains(event.msgId)) {
          return;
        }
        // A join-refusal notice for a channel we tried to join is already
        // surfaced by the onJoinFailed listener with clearer wording; showing
        // Twitch's raw copy too would duplicate the message. Refusals for
        // channels we are not joining still display normally.
        if (event.msgId == 'msg_channel_suspended' && isJoinFailureNotified(event.channel)) {
          return;
        }
        onSystemMessage(event.channel, event.message);
      }),
      readDecoder.onJtvMessage.listen((event) {
        if (_disposed) return;
        onSystemMessage(event.channel, event.message);
      }),
      // Send rejections (slow-mode, banned, msg-too-long, ...) come back on
      // the write socket; surface them as system messages instead of dropping.
      writeDecoder.onNotice.listen((event) {
        if (_disposed) return;
        final latency = sender.rejectSend(event.channel);
        if (latency != null) {
          logDebug(
            '[send] #${event.channel} reject ${latency.inMilliseconds}ms '
            'msg-id=${event.msgId ?? '-'}',
          );
        }
        onSystemMessage(event.channel, event.message);
      }),
      writeDecoder.onUserState.listen((event) {
        if (_disposed) return;
        sender.confirmSend(event.$3);
      }),
      readDecoder.onUserNotice.listen((event) {
        if (_disposed) return;
        onUserNotice(event);
      }),
    ];
  }

  /// Applies a whisper from EventSub. Ids from EventSub are stable, so a
  /// redelivery after a session swap drops here.
  void receiveWhisper(WhisperEvent event) {
    if (_disposed) return;
    if (event.whisperId.isNotEmpty && !_whisperIds.add(event.whisperId)) {
      return;
    }
    if (_whisperIds.length > 200) _whisperIds.remove(_whisperIds.first);
    _onWhisperEvent(
      TwitchMessage(
        login: event.fromLogin,
        displayName: event.fromName,
        userId: event.fromUserId,
        text: event.text,
        messageId: event.whisperId.isEmpty ? null : event.whisperId,
        channel: null,
      ),
    );
  }

  final _whisperIds = <String>{};

  void _onWhisperEvent(TwitchMessage msg) {
    if (_disposed) return;
    if (!msg.isSystem && isBlocked?.call(msg.login) == true) return;
    // Ignored users' whispers are dropped like their channel messages.
    if (!msg.isSystem && ignoreManager?.isIgnored(msg.login) == true) return;
    // Whispers carry no channel: stamp once against the global mix under the
    // same key the whisper tile renders with, so rows freeze like the rest.
    if (!msg.isSystem) {
      msg.emoteTokens = emoteManager.parseMessageEmotes(msg, lookupChannel: kWhispersChannel);
      // Not final until the global catalog lands, so a view listener can
      // clear the tokens and heal the row once it does.
      msg.emotesPartial = !emoteManager.catalogComplete(kWhispersChannel);
    }
    onWhisper?.call(msg);
  }

  void dispose() {
    _disposed = true;
  }

  // ---- PRIVMSG ------------------------------------------------------------

  // Burst state: arrivals inside one microtask window insert together and
  // notify once, through one [Chat.receiveAll] per channel. Late arrivals
  // join the next window; per-row sinks still run in arrival order.
  final _pendingLive = <TwitchMessage>[];
  bool _liveFlushScheduled = false;
  // Hide answers taken in onMessage and reused by the flush.
  final _pendingHidden = Set<TwitchMessage>.identity();

  /// Translates one live chat message under the pipeline policies (keyword
  /// rules, pings) and queues it for the burst flush. State lands once per
  /// window, so a socket chunk costs one notify per owner instead of one
  /// per message. The flush runs before the next frame, so visible latency
  /// stays under one frame.
  void onMessage(TwitchMessage msg) {
    if (_disposed) return;

    final channel = msg.channel;
    if (channel == null) return;

    final isSystem = msg.isSystem;
    final loginEmpty = msg.login.isEmpty;

    // Keyword rules rewrite the text (with emote position realignment)
    // before ping evaluation so rewritten messages can still highlight.
    // Pings run before the filter reads the row, so a mirrored mention
    // survives shared-chat hide mode.
    _policy.rewriteKeywords(msg);
    // Ping evaluation ignores system rows, so skip the call there.
    if (!isSystem) _policy.applyPingHighlight(msg);
    final hidden = chat.filter.hides(msg);
    if (hidden) _pendingHidden.add(msg);

    if (!hidden && !isSystem && !loginEmpty) {
      _policy.learnUser(channel, msg);
    }

    // Emote stamping ignores system rows, so skip the call there.
    if (!isSystem) _stampEmoteResolution(msg, channel);

    // PubSub companion headers (DankChat parity): a staged partner posts
    // its header first so display order reads header above message; a miss
    // records the line for a late partner instead of delaying chat.
    // Automatic rewards carry no reward id; their msg-id pairs instead.
    if (!hidden && !isSystem) {
      String? rewardId = msg.customRewardId;
      if (rewardId == null) {
        final id = msg.msgId;
        if (id == 'gigantified-emote-message' || id == 'animated-message') {
          rewardId = id;
        }
      }
      if (rewardId != null && rewardId.isNotEmpty) {
        final partner = pubSubPoints?.takeStaged(channel, rewardId);
        if (partner != null) {
          pubSubPoints?.insertCompanionHeader(channel, partner);
        } else {
          pubSubPoints?.noteIrcRedemption(channel, rewardId, msg.messageId);
        }
      }
    }

    _pendingLive.add(msg);
    if (_liveFlushScheduled) return;
    _liveFlushScheduled = true;
    scheduleMicrotask(_flushLive);
  }

  /// Inserts the pending burst and runs its per-row sinks in arrival order.
  /// Grouped by channel in first-seen order; sinks then walk the original
  /// order, so archive, mentions, TTS and emote usage see rows exactly as
  /// the per-message path showed them.
  void _flushLive() {
    _liveFlushScheduled = false;
    if (_disposed) {
      _pendingLive.clear();
      _pendingHidden.clear();
      return;
    }
    if (_pendingLive.isEmpty) return;
    final pending = List.of(_pendingLive);
    _pendingLive.clear();
    // Reuse the hide answer from onMessage instead of rechecking the rule.
    final hidden = Set<TwitchMessage>.identity()..addAll(_pendingHidden);
    _pendingHidden.clear();
    final maxMessages = getMaxMessagesPerChannel();
    final selected = getSelectedChannel();
    final ownLogin = session.login;
    final groups = <String, List<TwitchMessage>>{};
    for (final msg in pending) {
      (groups[msg.channel!] ??= []).add(msg);
    }
    final inserted = Set<TwitchMessage>.identity();
    final mentioned = Set<TwitchMessage>.identity();
    for (final entry in groups.entries) {
      final result = chat.receiveAll(
        entry.key,
        entry.value,
        maxMessages: maxMessages,
        isSelected: entry.key == selected,
        ownLogin: ownLogin,
      );
      inserted.addAll(result.inserted);
      mentioned.addAll(result.mentioned);
    }
    for (final msg in pending) {
      if (!inserted.contains(msg)) continue;
      if (PerfProbe.enabled) PerfProbe.messages++;

      onArchiveMessage?.call(msg.channel!, msg);
      if (hidden.contains(msg)) continue;

      final sharedChannelId = msg.sharedChatChannelId;
      if (sharedChannelId != null && !msg.isHistory) {
        unawaited(_ensureSourceChannelData(sharedChannelId));
      }

      if (mentioned.contains(msg)) {
        onMention?.call(msg.channel!, msg);
      }

      _noteMessageEmotes(msg);
      onChatMessage?.call(msg.channel!, msg);
    }
  }

  /// Resolves a shared-chat source channel's identity and lazily loads its
  /// emote set on the first mirrored message (DankChat resolves emotes
  /// against the source channel but never fetches unjoined sets; loading
  /// here lets foreign third-party emotes render). The avatar fetch is
  /// in-flight deduplicated and cheap once cached. Concurrent mirrored
  /// messages for the same source coalesce onto one fetch via
  /// [_inflightSourceData] so the emote half is not duplicated.
  Future<void> _ensureSourceChannelData(String broadcasterId) =>
      _inflightSourceData.run(broadcasterId, () => _doEnsureSourceChannelData(broadcasterId));

  Future<void> _doEnsureSourceChannelData(String broadcasterId) async {
    await badgeService.fetchChannelAvatar(twitchAuth, broadcasterId);
    if (_disposed) return;
    final login = badgeService.resolveChannelLogin(broadcasterId);
    if (login == null || login.isEmpty) return;
    if (!emoteManager.hasChannelCache(login)) {
      try {
        await emoteManager.resolveEmotes(login, broadcasterId);
      } catch (e) {
        logDebug('[ChatIngestion] source emotes failed for $login: $e');
      }
    }
  }

  /// Distinct emotes in [msg] in one pass, or null when none qualify. The
  /// tier, system, history and empty-token cases bail before allocating.
  /// Short messages dedup by linear scan and skip the set entirely.
  List<Emote>? _distinctEmotes(TwitchMessage msg) {
    if (emoteManager.tier == EmoteFetchTier.nothing) return null;
    if (msg.isSystem || msg.isHistory) return null;
    final tokens = msg.emoteTokens;
    if (tokens == null || tokens.isEmpty) return null;
    final emotes = <Emote>[];
    Set<String>? seen;
    for (final token in tokens) {
      final emote = token.emote;
      if (emote == null) continue;
      if (seen == null && emotes.length < 4) {
        var duplicate = false;
        for (final prior in emotes) {
          if (prior.id == emote.id) {
            duplicate = true;
            break;
          }
        }
        if (duplicate) continue;
      } else {
        var ids = seen;
        if (ids == null) {
          ids = <String>{};
          for (final prior in emotes) {
            ids.add(prior.id);
          }
          seen = ids;
        }
        if (!ids.add(emote.id)) continue;
      }
      emotes.add(emote);
    }
    return emotes.isEmpty ? null : emotes;
  }

  /// Feeds a live message's emotes, all providers alike, to the usage registry
  /// that ranks image eviction, one touch per id. History is skipped so
  /// reconnect backfill cannot skew the 24-hour histograms.
  void _noteMessageEmotes(TwitchMessage msg) {
    final emotes = _distinctEmotes(msg);
    if (emotes == null) return;
    emoteManager.markEmotesViewed(emotes);
  }

  // ---- USERNOTICE ---------------------------------------------------------

  /// Renders a USERNOTICE: announcements as a label plus body, every other
  /// notice as an accented system line, with sub/resub messages echoed as a
  /// child chat message.
  void onUserNotice(UserNoticeEvent event) {
    if (_disposed) return;
    final msgId = event.msgId;
    final isAnnouncement = msgId == 'announcement';
    if (!isAnnouncement) {
      // Every non-announcement notice (subs, gift subs, watch streaks,
      // bits badge tiers, raids, pay forwards, ...) highlights like a
      // default (PRIMARY) purple announcement: the notice stays a system
      // message but carries the accent.
      final accent = userNoticeAccent(msgId);
      final noticeText = buildUserNoticeText(
        msgId: msgId,
        displayName: event.displayName,
        announcementLabel: strings().announcementLabel,
        systemMsg: event.systemMsg,
      );
      onSystemMessage(event.channel, noticeText, accent: accent, messageId: userNoticeLabelId(event.messageId));
      // Sub/resub/modiversary with a user message render like announcements:
      // the notice stays the label and the user's text becomes a child chat
      // message so emotes and badges render. The IRC `emotes` tag positions
      // are relative to the untrimmed body, so shift them by trimmed leading
      // whitespace and drop any that fall out of range.
      final isSubNotice = msgId == 'sub' || msgId == 'resub' || msgId == 'modiversary';
      final body = isSubNotice ? event.text?.trim() : null;
      if (body != null && body.isNotEmpty) {
        final raw = event.text!;
        final shift = raw.length - raw.trimLeft().length;
        onMessage(
          TwitchMessage(
            login: event.login,
            displayName: event.displayName,
            text: body,
            color: event.color,
            userId: event.userId,
            badges: event.badges,
            emotePositions: _shiftEmotePositions(event.emotePositions, shift, body.length),
            messageId: event.messageId,
            channel: event.channel,
            systemAccent: accent,
          ),
        );
      }
      final chatSink = onChatMessage;
      if (chatSink != null) {
        chatSink(
          event.channel,
          TwitchMessage(
            login: event.login,
            displayName: event.displayName,
            text: noticeText,
            channel: event.channel,
            isSystem: true,
          ),
        );
      }
      return;
    }
    // DankChat-style: the "Announcement" label plus the announcement text
    // rendered as a normal chat message, both on the announcement color.
    final accent = userNoticeAccent('announcement', announcementColorParam: event.announcementColor);
    onSystemMessage(
      event.channel,
      strings().announcementLabel,
      accent: accent,
      messageId: userNoticeLabelId(event.messageId),
    );
    final rawText = event.text ?? '';
    final text = rawText.trim();
    if (text.isEmpty) return;
    final shift = rawText.length - rawText.trimLeft().length;
    onMessage(
      TwitchMessage(
        login: event.login,
        displayName: event.displayName,
        text: text,
        color: event.color,
        userId: event.userId,
        badges: event.badges,
        emotePositions: _shiftEmotePositions(event.emotePositions, shift, text.length),
        messageId: event.messageId,
        channel: event.channel,
        systemAccent: accent,
      ),
    );
  }

  // ---- Own-message echo ---------------------------------------------------

  void onOwnIrcMessage(IrcMessage ircMsg) {
    if (_disposed) return;
    final channel = ircMsg.params.isNotEmpty ? ircMsg.params[0].substring(1) : null;
    if (channel == null || ircMsg.trailing == null) return;

    sender.confirmSend(ircMsg.tags['client-nonce']);

    // Re-sync the bypass memory from the echo so it doesn't drift if the
    // server modified the message (truncation, etc.).
    sender.resyncWireText(channel, ircMsg.trailing!);

    // A successful echo means Twitch accepted the send - any self-timeout
    // gate still armed was for a timeout Twitch has since lifted. Clear it.
    sender.clearTimeout(channel);
    // Anchor the slow-mode countdown here too: rejected attempts must not
    // reset it, so only an accepted echo moves the window.
    sender.noteOwnMessageSent(channel);

    final msg = parseIrcChatMessage(
      ircMsg,
      channel: channel,
      defaultLogin: session.login,
      defaultUserId: session.userId,
    );

    // Track our own message ids so replies chained onto them ping via
    // participation (DankChat-style reply highlights), and learn the
    // account's display name from the echo.
    if (msg.messageId != null) {
      pingManager?.registerOwnMessage(channel, msg.messageId!, threadRootId: msg.replyThreadRootId ?? msg.messageId);
    }
    pingManager?.setOwnDisplayName(msg.displayName);

    _policy.learnUser(channel, msg);
    _stampEmoteResolution(msg, channel);
    _markOwnEmotesUsed(msg);

    final result = chat.receive(
      channel,
      msg,
      maxMessages: getMaxMessagesPerChannel(),
      isSelected: channel == getSelectedChannel(),
      ownLogin: session.login,
    );
    if (!result.inserted) return;

    onArchiveMessage?.call(channel, msg);

    _noteMessageEmotes(msg);
    // Own messages arrive on the read socket (not the channel echo), so they
    // would otherwise never be read aloud; surface them like any other chat
    // message so TTS can speak them too.
    onChatMessage?.call(channel, msg);
  }

  // Resolved source logins, hits only. Shared-chat bursts repeat the same
  // source id, so memoizing skips the service map on every row. Misses retry
  // the service until the avatar read lands the login. Bounded because ids
  // arrive from the wire; eviction just re-resolves through the service.
  final _sourceLogins = <String, String>{};
  static const _sourceLoginsKept = 64;
  int _sourceLoginBadgeVersion = -1;

  /// Parses [msg]'s emotes once at insert time and stores them on the
  /// message, so the row renders what it arrived with. Never recomputed.
  /// Shared-chat messages resolve against the source channel.
  void _stampEmoteResolution(TwitchMessage msg, String channel) {
    if (msg.isSystem) return;
    final source = msg.sourceBroadcasterId;
    if (source == null) {
      msg.emoteTokens = emoteManager.parseMessageEmotes(msg, lookupChannel: channel);
      msg.emotesPartial = !emoteManager.catalogComplete(channel);
      return;
    }
    if (_sourceLoginBadgeVersion != badgeService.version) {
      _sourceLogins.clear();
      _sourceLoginBadgeVersion = badgeService.version;
    }
    final sourceLogin = _sourceLogins[source] ?? badgeService.resolveChannelLogin(source);
    if (sourceLogin != null) {
      if (_sourceLogins.length >= _sourceLoginsKept) _sourceLogins.remove(_sourceLogins.keys.first);
      _sourceLogins[source] = sourceLogin;
    }
    final lookupChannel = sourceLogin ?? channel;
    msg.emoteTokens = emoteManager.parseMessageEmotes(msg, lookupChannel: lookupChannel);
    // The source login lands after the first mirrored rows, so those resolve
    // against the local channel: not final, and never stored as such.
    if (sourceLogin == null) {
      msg.emotesPartial = true;
      return;
    }
    msg.emotesPartial = !emoteManager.catalogComplete(lookupChannel);
  }

  // Own echo: the emotes actually sent become the recents that fill the emote
  // menu's Recent tab and boost autocomplete. Reads the frozen tokens stamped
  // above, so word-typed third-party emotes count too. Rejected sends never
  // reach this path.
  void _markOwnEmotesUsed(TwitchMessage msg) {
    final emotes = _distinctEmotes(msg);
    if (emotes == null) return;
    unawaited(emoteManager.markEmotesUsed(emotes));
  }
}

/// Shifts IRC `emotes` tag positions after trimming leading whitespace.
/// Positions outside the trimmed body are dropped.
List<EmotePosition>? _shiftEmotePositions(List<EmotePosition>? positions, int shift, int textLength) {
  if (positions == null || positions.isEmpty) return positions;
  if (shift <= 0) return positions;
  final kept = <EmotePosition>[];
  for (final p in positions) {
    final start = p.startIndex - shift;
    final end = p.endIndex - shift;
    if (start < 0 || end > textLength || start >= end) continue;
    kept.add(EmotePosition(emoteId: p.emoteId, startIndex: start, endIndex: end, emoteCode: p.emoteCode));
  }
  return kept;
}
