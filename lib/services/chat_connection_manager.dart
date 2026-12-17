import 'dart:async';
import 'package:flutter/foundation.dart';
import '../color_utils.dart' show Color;
import '../l10n/l10n.dart';
import '../models/twitch_message.dart';
import '../services/twitch_api.dart';
import '../services/twitch_auth.dart';
import '../eventsub/decode/decoder.dart';
import '../eventsub/decode/events.dart';
import '../eventsub/topics.dart';
import '../eventsub/transport/connection.dart';
import '../irc/decode/decoder.dart' show IrcChatDecoder;
import '../irc/message.dart' show IrcMessage;
import '../irc/transport/read.dart' show IrcReadService;
import '../irc/transport/write.dart' show IrcService;
import '../services/emote_manager.dart';
import '../irc/join_rate_limiter.dart';
import '../services/seven_tv_event_client.dart';
import '../util/log.dart';
import '../services/seven_tv_presence.dart';
import '../services/twitch_badge_service.dart';
import '../services/user_store.dart';
import '../services/ping_manager.dart';
import '../services/ignore_manager.dart';
import '../services/chat_ingestion.dart';
import '../services/chat_channel_setup.dart';
import '../services/chat_sender.dart';
import '../services/eventsub_consumer.dart';
import '../services/moderation_hub.dart';
import '../services/pubsub_points_consumer.dart';
import '../services/pubsub_service.dart';
import '../services/seven_tv_consumer.dart';
import '../services/chat_readiness.dart';
import '../services/chat_lifecycle.dart';
import '../services/chat_liveness.dart';
import '../chat/channel/messages.dart' show SystemLine;
import '../chat/chat.dart';
import '../client/session.dart';

/// App-scope chat pipeline services; injectable for tests.
class ChatServices {
  ChatServices({
    required this.twitchApi,
    required this.eventSub,
    this.pubSub,
    required this.irc,
    required this.ircRead,
    this.sevenTvClient,
    required this.emoteManager,
    required this.badgeService,
    required this.userStore,
    required this.twitchAuth,
    this.pingManager,
    this.ignoreManager,
    this.joinBudget,
    this.sevenTvPresence,
  });

  final TwitchApi twitchApi;
  final EventSubService eventSub;

  /// Null disables redemption headers; IRC highlight still works.
  final PubSubService? pubSub;
  final IrcService irc;
  final IrcReadService ircRead;
  final SevenTvEventClient? sevenTvClient;
  final TwitchBadgeService badgeService;
  final UserStore userStore;
  final TwitchAuth twitchAuth;
  final EmoteManager emoteManager;
  final PingManager? pingManager;
  final IgnoreManager? ignoreManager;

  /// Shared JOIN budget; null disables join-progress surfacing.
  final JoinRateLimiter? joinBudget;

  /// Announces the viewer to 7TV on chat; null skips it (tests).
  final SevenTvPresence? sevenTvPresence;
}

/// Connect phase for UI copy; input hint reads this instead of own flags.
enum ChatPhase { connecting, reconnecting, online }

/// Manager to UI signals: system rows, focus and snackbar plus view reads.
class ChatViewBridge {
  ChatViewBridge({
    required this.mentionsChannel,
    required this.onSystemMessage,
    required this.onConnStatus,
    required this.getSelectedChannel,
    required this.getMaxMessagesPerChannel,
    this.onBanner,
    this.onLoginExpired,
    this.onFocusComposer,
    this.strings = englishStrings,
  });

  final String mentionsChannel;

  /// Writes a system row. Kept rows archive too; connection rows do not.
  final void Function(String, String, {Color? accent, String? messageId, bool keep}) onSystemMessage;

  /// Connect-state rows; the kernel folds them.
  final void Function(String channel, SystemLine status) onConnStatus;
  final String? Function() getSelectedChannel;
  final int Function() getMaxMessagesPerChannel;
  final void Function(String message)? onBanner;
  final VoidCallback? onLoginExpired;
  final void Function()? onFocusComposer;

  /// Strings for system messages the pipeline composes.
  final AppLocalizations Function() strings;
}

/// Feature integrations; a missing sink disables it.
class ChatSinks {
  ChatSinks({
    required this.onCommand,
    required this.getReplyToMsg,
    required this.setReplyToMsg,
    this.onReconnected,
    this.onMention,
    this.onWhisper,
    this.getMacros,
    this.isBlocked,
    this.onArchiveMessage,
    this.onArchiveStreamSeen,
    this.onArchiveStreamEnded,
    this.onArchiveModeration,
    this.onHypeTrain,
    this.onPoll,
    this.onPrediction,
    this.onPinned,
    this.onChatMessage,
  });

  final void Function(String, String, TwitchAuth) onCommand;
  final TwitchMessage? Function() getReplyToMsg;
  final void Function(TwitchMessage?) setReplyToMsg;
  final VoidCallback? onReconnected;
  final void Function(String channel, TwitchMessage msg)? onMention;
  final void Function(TwitchMessage msg)? onWhisper;
  final Map<String, String> Function()? getMacros;
  final bool Function(String login)? isBlocked;
  final void Function(String channel, TwitchMessage msg)? onArchiveMessage;
  final void Function(String channel, String id, DateTime startedAt, String? title, String? game)? onArchiveStreamSeen;
  final void Function(String id, DateTime endedAt)? onArchiveStreamEnded;
  final void Function(String channel, String? login, DateTime from, DateTime to)? onArchiveModeration;
  final void Function(HypeTrainEvent event)? onHypeTrain;
  final void Function(PollEvent event)? onPoll;
  final void Function(PredictionEvent event)? onPrediction;
  final void Function(PinnedMessageEvent event)? onPinned;
  final void Function(String channel, TwitchMessage msg)? onChatMessage;
}

class ChatConnectionConfig {
  ChatConnectionConfig({
    required this.services,
    required this.chat,
    required this.session,
    required this.bridge,
    required this.sinks,
    this.fastPollAllowed,
  });

  final ChatServices services;
  final Chat chat;
  final Session session;
  final ChatViewBridge bridge;
  final ChatSinks sinks;

  /// Whether the focused 10s status refresh may spend a request right now.
  final bool Function()? fastPollAllowed;
}

class ChatConnectionManager {
  ChatConnectionManager(this.config) {
    // The visible channel jumps the JOIN queue on every pump tick, so boot,
    // reconnect, and bulk adds all serve what the user is looking at first.
    config.services.joinBudget?.priority = config.bridge.getSelectedChannel;
    // Past one window of channels nothing bulks: even bypassed roles pace
    // through tokens, and the active channel still jumps first when tokens
    // allow, else waits for refill.
    config.services.joinBudget?.forcePaced = () => config.chat.names.length > 20;
  }

  final ChatConnectionConfig config;

  /// Bumped on phase and readiness changes so the composer rebuilds cheaply.
  final ValueNotifier<int> connectionStateNotifier = ValueNotifier(0);

  // Decode layer: typed events out of raw frames.
  @visibleForTesting
  late final IrcChatDecoder readDecoder = IrcChatDecoder(
    config.services.ircRead.onIrcMessage,
    nickProvider: () => config.services.ircRead.username,
    isReadSocket: true,
  );
  late final IrcChatDecoder writeDecoder = IrcChatDecoder(config.services.irc.onIrcMessage, isReadSocket: false);

  // EventSub decode layer.
  late final EventSubDecoder eventSubDecoder = EventSubDecoder(config.services.eventSub.onNotification);

  // Outbound send path and its gates.
  late final ChatSender _sender = ChatSender(
    irc: config.services.irc,
    session: config.session,
    twitchAuth: config.services.twitchAuth,
    onCommand: config.sinks.onCommand,
    getReplyToMsg: config.sinks.getReplyToMsg,
    setReplyToMsg: config.sinks.setReplyToMsg,
    onSystemMessage: config.bridge.onSystemMessage,
    slowModeSeconds: (channel) => _channelSetup.slowModeSeconds(channel),
    selfBadges: (channel) => readDecoder.selfBadges[channel] ?? readDecoder.selfBadges[null] ?? const <String>{},
    getMacros: config.sinks.getMacros,
    onBanner: config.bridge.onBanner,
    checkAlive: () async {
      final write = config.services.irc;
      final read = config.services.ircRead;
      if (!write.isConnected || !read.isConnected) return false;
      final alive = await Future.wait([
        write.checkAlive(timeout: const Duration(seconds: 2)),
        read.checkAlive(timeout: const Duration(seconds: 2)),
      ]);
      return alive.every((ok) => ok);
    },
    onFocusComposer: config.bridge.onFocusComposer,
    strings: config.bridge.strings,
    onSendStateChanged: () => connectionStateNotifier.value++,
    onMessageSent: (channel) {
      final channelId = config.chat.channelFor(channel)?.info.broadcasterId;
      final viewerId = config.session.userId;
      if (channelId == null || viewerId == null) return;
      unawaited(config.services.sevenTvPresence?.announce(channelTwitchId: channelId, viewerTwitchId: viewerId));
    },
  );

  // EventSub subscription lifecycle and gate predicates.
  late final EventSubTopics eventSubTopics = EventSubTopics(
    twitchApi: config.services.twitchApi,
    twitchAuth: config.services.twitchAuth,
    session: config.session,
    chat: config.chat,
    eventSub: config.services.eventSub,
  );

  /// [ChatViewBridge.onSystemMessage] for rows history keeps.
  void _keptSystemMessage(String channel, String text, {Color? accent, String? messageId}) =>
      config.bridge.onSystemMessage(channel, text, accent: accent, messageId: messageId, keep: true);

  // Single moderation owner: IRC and EventSub route here, once per action.
  late final ModerationHub _moderation = ModerationHub(
    chat: config.chat,
    session: config.session,
    isModerationActive: eventSubTopics.isModerationActive,
    onSystemMessage: _keptSystemMessage,
    onArchiveModeration: config.sinks.onArchiveModeration,
    onSelfTimeoutArmed: _sender.armTimeout,
    onSelfTimeoutCleared: _sender.clearTimeout,
    strings: config.bridge.strings,
  );

  // PubSub redemptions: staged IRC correlation plus standalone banners.
  late final PubSubPointsConsumer pubSubPointsConsumer = PubSubPointsConsumer(
    chat: config.chat,
    getMaxMessages: () => config.bridge.getMaxMessagesPerChannel(),
    isHiddenUser: (login) =>
        config.sinks.isBlocked?.call(login) == true || config.services.ignoreManager?.isIgnored(login) == true,
    onArchive: config.sinks.onArchiveMessage,
    strings: config.bridge.strings,
  );

  // EventSub consumption: typed events applied to the kernel.
  late final EventSubConsumer eventSubConsumer = EventSubConsumer(
    chat: config.chat,
    topics: eventSubTopics,
    moderation: _moderation,
    onSystemMessage: _keptSystemMessage,
    onHypeTrain: config.sinks.onHypeTrain,
    onPoll: config.sinks.onPoll,
    onPrediction: config.sinks.onPrediction,
    strings: config.bridge.strings,
  );

  // 7TV events applied to the emote manager.
  late final SevenTvConsumer _sevenTvConsumer = SevenTvConsumer(
    emoteManager: config.services.emoteManager,
    sevenTvClient: config.services.sevenTvClient,
    onSystemMessage: _keptSystemMessage,
    strings: config.bridge.strings,
  );

  // Join-confirmation and read-socket health behind readiness queries.
  late final ChatReadiness _readiness = ChatReadiness(
    writeConnected: () => config.services.irc.isConnected,
    readConnected: () => config.services.ircRead.isConnected,
    readExpected: () => _lifecycle.readExpected,
  );

  // Socket liveness: watchdog plus manual and automatic reconnect.
  late final ChatLiveness _liveness = ChatLiveness(
    irc: config.services.irc,
    ircRead: config.services.ircRead,
    eventSub: config.services.eventSub,
    pubSub: config.services.pubSub,
    sevenTvClient: config.services.sevenTvClient,
    session: config.session,
    twitchAuth: config.services.twitchAuth,
  );

  // Connection lifecycle: orchestration, listeners, reconnect, identity.
  late final ChatLifecycle _lifecycle = ChatLifecycle(
    irc: config.services.irc,
    ircRead: config.services.ircRead,
    readDecoder: readDecoder,
    writeDecoder: writeDecoder,
    eventSub: config.services.eventSub,
    sevenTvClient: config.services.sevenTvClient,
    twitchApi: config.services.twitchApi,
    twitchAuth: config.services.twitchAuth,
    session: config.session,
    chat: config.chat,
    readiness: _readiness,
    eventSubTopics: eventSubTopics,
    sender: _sender,
    channelSetup: _channelSetup,
    liveness: _liveness,
    connectionStateNotifier: connectionStateNotifier,
    setupSubscriptions: _setupSubscriptions,
    subscribeAll: _subscribeAll,
    onModeratorKnown: (channel) => unawaited(syncPin(channel)),
    clearSelfBadges: readDecoder.clearSelfBadges,
    onSystemMessage: config.bridge.onSystemMessage,
    onConnStatus: config.bridge.onConnStatus,
    onLoginExpired: config.bridge.onLoginExpired,
    onReconnected: config.sinks.onReconnected,
    strings: config.bridge.strings,
  );

  // Chat-content routing (PRIVMSG, clears, own echo).
  late final ChatIngestion _ingestion = ChatIngestion(
    irc: config.services.irc,
    ircRead: config.services.ircRead,
    readDecoder: readDecoder,
    writeDecoder: writeDecoder,
    chat: config.chat,
    session: config.session,
    userStore: config.services.userStore,
    emoteManager: config.services.emoteManager,
    badgeService: config.services.badgeService,
    twitchAuth: config.services.twitchAuth,
    sender: _sender,
    moderation: _moderation,
    ignoreManager: config.services.ignoreManager,
    pingManager: config.services.pingManager,
    mentionsChannel: config.bridge.mentionsChannel,
    getMaxMessagesPerChannel: config.bridge.getMaxMessagesPerChannel,
    getSelectedChannel: config.bridge.getSelectedChannel,
    isBlocked: config.sinks.isBlocked,
    isModerationActive: (channel) => eventSubTopics.isModerationActive(channel),
    isJoinFailureNotified: _channelSetup.isJoinFailureNotified,
    onSystemMessage: _keptSystemMessage,
    strings: config.bridge.strings,
    onArchiveMessage: config.sinks.onArchiveMessage,
    onChatMessage: config.sinks.onChatMessage,
    onMention: config.sinks.onMention,
    onWhisper: config.sinks.onWhisper,
    pubSubPoints: pubSubPointsConsumer,
  );

  // Channel domain: joins, Helix and emote resolution, status.
  late final ChatChannelSetup _channelSetup = ChatChannelSetup(
    twitchApi: config.services.twitchApi,
    eventSubDecoder: eventSubDecoder,
    eventSubTopics: eventSubTopics,
    pubSub: config.services.pubSub,
    irc: config.services.irc,
    ircRead: config.services.ircRead,
    readDecoder: readDecoder,
    sevenTvClient: config.services.sevenTvClient,
    badgeService: config.services.badgeService,
    emoteManager: config.services.emoteManager,
    twitchAuth: config.services.twitchAuth,
    chat: config.chat,
    session: config.session,
    onSystemMessage: config.bridge.onSystemMessage,
    connectionStateNotifier: connectionStateNotifier,
    ensureCurrentUser: (auth) => _lifecycle.ensureCurrentUser(auth),
    strings: config.bridge.strings,
    getMaxMessages: config.bridge.getMaxMessagesPerChannel,
    onStreamSeen: config.sinks.onArchiveStreamSeen,
    onStreamEnded: config.sinks.onArchiveStreamEnded,
    onSubscribed: syncPin,
    onIdentityResolved: () => unawaited(Future<void>.microtask(() => connect())),
    fastPollAllowed: config.fastPollAllowed,
  );
  final _ingestionSubs = <StreamSubscription<void>>[];

  /// Latest pin request per channel; slow responses never overwrite newer ones.
  final _pinRequests = <String, int>{};

  /// Reads [channel]'s pin from Helix or clears the card. Mod role only.
  Future<void> syncPin(String channel) async {
    final auth = config.services.twitchAuth;
    final broadcasterId = config.chat.channelFor(channel)?.info.broadcasterId;
    final userId = config.session.userId;
    final onPinned = config.sinks.onPinned;
    if (auth.accessToken == null ||
        broadcasterId == null ||
        broadcasterId.isEmpty ||
        userId == null ||
        onPinned == null ||
        !hasModRole(channel)) {
      return;
    }
    final request = (_pinRequests[channel] ?? 0) + 1;
    _pinRequests[channel] = request;
    final api = config.services.twitchApi;
    final (pin, ok) = await api.isolateErrors(() async {
      try {
        return (await api.getPinnedChatMessage(auth, broadcasterId: broadcasterId, moderatorId: userId), true);
      } catch (e) {
        final status = api.lastErrorStatus;
        final detail = api.lastHelixMessage;
        logDebug(
          '[ChatConn] pin fetch failed for $channel: '
          '${status ?? e}${detail == null ? '' : ' $detail'}',
        );
        return (null, false);
      }
    });
    if (!ok) return;
    // A read started before a switch or leave must not paint.
    if (_pinRequests[channel] != request || config.session.userId != userId) {
      return;
    }
    if (pin == null) {
      onPinned(PinnedMessageEvent(channel: channel, id: '', removed: true));
      return;
    }
    // Helix pins carry no color and may predate the buffer, so ask for it.
    var event = PinnedMessageEvent.fromHelix(channel, pin);
    if (event.senderId.isNotEmpty) {
      // Color lookup is cosmetic: failure keeps the pin uncolored.
      String? color;
      try {
        color = await config.services.twitchApi.getUserChatColor(auth, userId: event.senderId);
      } catch (e) {
        logDebug('[ChatConn] pin color fetch failed for $channel: $e');
      }
      if (_pinRequests[channel] != request || config.session.userId != userId) {
        return;
      }
      if (color != null) event = event.withSenderColor(color);
    }
    onPinned(event);
  }

  /// Drops account-scoped pin cards through the sink.
  void clearPinsForAccountSwitch() {
    for (final channel in config.chat.names) {
      config.sinks.onPinned?.call(PinnedMessageEvent(channel: channel, id: '', removed: true));
    }
  }

  void dispose() {
    _lifecycle.dispose();
    _liveness.dispose();
    // Drop queued join demand so the shared bucket pump can wind down.
    config.services.joinBudget?.clear();
    for (final sub in _ingestionSubs) {
      sub.cancel();
    }
    _ingestionSubs.clear();
    _ingestion.dispose();
    _channelSetup.dispose();
    _sender.dispose();
    readDecoder.dispose();
    writeDecoder.dispose();
    pubSubPointsConsumer.dispose();
    eventSubConsumer.dispose();
    _sevenTvConsumer.dispose();
    eventSubDecoder.dispose();
    connectionStateNotifier.dispose();
  }

  /// Focuses the 10s stream refresh on the channel on screen; null stops it.
  void setFocusedChannel(String? channel) => _channelSetup.setFocusedChannel(channel);

  void stopChatStatusTimer(String channel) {
    _channelSetup.stopChatStatusTimer(channel);
    readDecoder.clearSelfBadgesFor(channel);
  }

  /// Drops per-channel state (channel left); next join re-subscribes.
  void forgetChannel(String channel) {
    // Invalidate an in-flight pin read so it cannot repaint a left channel.
    _pinRequests[channel] = (_pinRequests[channel] ?? 0) + 1;
    _readiness.forgetChannel(channel);
    _sender.forgetChannel(channel);
    config.services.pubSub?.forgetChannel(channel);
    _channelSetup.forgetChannel(channel);
  }

  /// Matches the 7TV socket to the 7TV emote and cosmetics settings.
  void applySevenTvSettings({required bool emotes, required bool cosmetics}) =>
      _channelSetup.applySevenTvSettings(emotes: emotes, cosmetics: cosmetics);

  /// Outbound send owner, for tests.
  @visibleForTesting
  ChatSender get sender => _sender;

  /// Chat kernel root, for tests.
  @visibleForTesting
  Chat get chat => config.chat;

  /// Posts Connected once history is in and JOIN is confirmed.
  void maybeAddConnected(String channel) {
    if (_readiness.isChannelReady(channel) &&
        (config.chat.channelFor(channel)?.info.historyLoaded ?? false) &&
        _readiness.acknowledgeConnected(channel)) {
      config.bridge.onConnStatus(channel, SystemLine.connected);
    }
  }

  /// Whether event-driven moderation (and Mod View rows) is up.
  bool isModerationActive(String channel) => eventSubTopics.isModerationActive(channel);

  /// Whether the AutoMod queue subscriptions are up.
  bool isAutomodActive(String channel) => eventSubTopics.isAutomodActive(channel);

  /// Whether Twitch refused or revoked the user's moderation in [channel].
  bool isModerationDenied(String channel) => eventSubTopics.isModerationDenied(channel);

  /// Whether the session user owns [channel] (Channel tab gate).
  bool isBroadcaster(String channel) => eventSubTopics.isBroadcaster(channel);

  /// Whether the account owns or moderates [channel], from info and USERSTATE.
  bool hasModRole(String channel) => eventSubTopics.isBroadcaster(channel) || eventSubTopics.isSelfModerator(channel);

  /// Merged ROOMSTATE tags for the mode toggles.
  Map<String, String> roomStateTags(String channel) => _channelSetup.roomStateTags(channel);

  Listenable get roomStateVersion => _channelSetup.roomStateVersion;

  /// Seconds left on your timeout in [channel], null when none.
  int? remainingSelfTimeout(String channel) => _sender.remainingSelfTimeout(channel);

  /// Seconds before you may send again under slow mode, null when none.
  int? remainingSlowCooldown(String channel) => _sender.remainingSlowCooldown(channel);

  /// Wait before a repeated send to [channel] stays under Twitch's limits.
  Duration repeatDelay(String channel, {Duration? gap, Duration? privilegedGap}) =>
      _sender.repeatDelay(channel, gap: gap, privilegedGap: privilegedGap);

  Future<void> subscribeChannel(String channelName) async {
    // Clear stale readiness so a re-subscribe re-earns JOIN confirm.
    _readiness.forgetChannel(channelName);
    connectionStateNotifier.value++;
    await _channelSetup.subscribeChannel(channelName);
  }

  void _subscribeAll() => _channelSetup.subscribeAll(config.chat.names);

  Future<void> doSendMessage(String text, String channel, {TwitchMessage? replyTo}) =>
      _sender.send(text, channel, replyTo: replyTo);

  /// Whether [text] expands to a slash command and must never be spammed.
  bool isCommandText(String text) => _sender.isCommandText(text);

  /// Whether both IRC sockets are up. Write alone can send but echo needs read.
  bool get isChatPipeConnected => _readiness.pipeUp;

  /// [ChatPhase] now: connecting, reconnecting after a drop, or online.
  ChatPhase get connectPhase {
    if (!_readiness.pipeUp) {
      return _readiness.everConnected ? ChatPhase.reconnecting : ChatPhase.connecting;
    }
    return ChatPhase.online;
  }

  /// Whether [channel]'s JOIN is confirmed everywhere; gates the input.
  bool isChannelChatReady(String channel) => _readiness.isChannelReady(channel);

  /// Whether the JOIN failed and is retrying; the view stops spinning.
  bool isChannelJoinFailed(String channel) => _readiness.isJoinFailed(channel);

  /// Whether a failed JOIN still has slow retries scheduled. Visible
  /// channels keep spinning through the retry window instead of going dark.
  bool isChannelJoinRetrying(String channel) => config.services.ircRead.isChannelJoinRetrying(channel);

  Future<void> connect() => _lifecycle.connect();

  void _setupSubscriptions() {
    // Auth change re-runs connect(); cancel old subs to avoid N handling.
    for (final sub in _ingestionSubs) {
      sub.cancel();
    }
    _ingestionSubs
      ..clear()
      ..addAll(_ingestion.attach())
      ..add(eventSubDecoder.onWhisper.listen(_ingestion.receiveWhisper));

    final pubSub = config.services.pubSub;
    if (pubSub != null) {
      pubSubPointsConsumer.attach(pubSub.onRedemption);
      // Viewer widgets; EventSub feeds the same sinks for the broadcaster.
      final sinks = config.sinks;
      _ingestionSubs.addAll([
        pubSub.onHypeTrain.listen((e) => sinks.onHypeTrain?.call(e)),
        pubSub.onPoll.listen((e) => sinks.onPoll?.call(e)),
        pubSub.onPrediction.listen((e) => sinks.onPrediction?.call(e)),
        // Event shows at once; Helix then confirms it.
        pubSub.onPinned.listen((e) {
          sinks.onPinned?.call(e);
          unawaited(syncPin(e.channel));
        }),
      ]);
    }
    eventSubConsumer.attach(eventSubDecoder);

    _sevenTvConsumer.attach();
  }

  // Content routing lives in [ChatIngestion]; delegators for tests.
  @visibleForTesting
  void onMessage(TwitchMessage msg) => _ingestion.onMessage(msg);

  @visibleForTesting
  void onOwnIrcMessage(IrcMessage ircMsg) => _ingestion.onOwnIrcMessage(ircMsg);

  /// Bumps [channel] to the front of the JOIN queue. No-op if not queued.
  void focusChannel(String channel) {
    config.services.joinBudget?.bumpToFront(channel);
  }

  /// Reconnects every socket (manual Reconnect); always disconnects first.
  void forceReconnect() => _liveness.forceReconnect();

  void reconnectIfNecessary() => _liveness.reconnectIfNecessary();

  /// Voids sends waiting for an ack: backgrounded echo loss proves nothing.
  void voidPendingSends() => _sender.voidPendingSends();

  /// Retries failed per-channel data loads via [ChatChannelSetup].
  void retryChannelData(String channel) => _channelSetup.retryChannelData(channel);
}
