import 'dart:async';

import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../chat/chat.dart';
import '../client/session.dart';
import '../color_utils.dart' show Color;
import '../l10n/l10n.dart';
import '../util/constants.dart';
import '../util/fake_history.dart';
import '../util/log.dart';
import '../irc/decode/decoder.dart' show IrcChatDecoder;
import '../irc/decode/events.dart' show IrcRoomStateEvent;
import '../irc/transport/events.dart'
    show IrcJoinFailureEvent, JoinFailureReason;
import '../irc/transport/read.dart' show IrcReadService;
import '../irc/transport/write.dart' show IrcService;
import 'emote_manager.dart';
import 'chat_status_composer.dart';
import 'seven_tv_event_client.dart';
import 'twitch_api.dart';
import 'twitch_auth.dart';
import 'twitch_badge_service.dart';
import '../eventsub/decode/decoder.dart';
import '../eventsub/topics.dart';
import 'pubsub_service.dart';

/// Channel domain: joins, per-channel data, status; owns emote-sets sub.
class ChatChannelSetup {
  ChatChannelSetup({
    required this.twitchApi,
    required this.eventSubDecoder,
    required this.eventSubTopics,
    this.pubSub,
    required this.irc,
    required this.ircRead,
    required this.readDecoder,
    this.sevenTvClient,
    required this.badgeService,
    required this.emoteManager,
    required this.twitchAuth,
    required this.session,
    required this.chat,
    required this.onSystemMessage,
    required this.connectionStateNotifier,
    required this.ensureCurrentUser,
    this.strings = englishStrings,
    this.getMaxMessages = _unboundedMessages,
    this.onStreamSeen,
    this.onStreamEnded,
    this.onSubscribed,
    this.onIdentityResolved,
  });

  static int _unboundedMessages() => 1 << 30;

  final TwitchApi twitchApi;
  final EventSubDecoder eventSubDecoder;
  final EventSubTopics eventSubTopics;

  /// Null disables PubSub redemption banners.
  final PubSubService? pubSub;
  final IrcService irc;
  final IrcReadService ircRead;
  final IrcChatDecoder readDecoder;
  final SevenTvEventClient? sevenTvClient;
  final TwitchBadgeService badgeService;
  final EmoteManager emoteManager;
  final TwitchAuth twitchAuth;
  final Session session;
  final Chat chat;

  final void Function(
    String channel,
    String text, {
    Color? accent,
    String? messageId,
  })
  onSystemMessage;
  final ValueNotifier<int> connectionStateNotifier;

  /// Current-user lookup shared with connect; dedup lives there.
  final Future<Map<String, dynamic>?> Function(TwitchAuth auth)
  ensureCurrentUser;

  final AppLocalizations Function() strings;
  final int Function() getMaxMessages;

  /// Broadcast sightings and ends for the archive.
  final void Function(
    String channel,
    String id,
    DateTime startedAt,
    String? title,
    String? game,
  )?
  onStreamSeen;
  final void Function(String id, DateTime endedAt)? onStreamEnded;

  /// Channel id known and PubSub listening; runs on join and resubscribe.
  final void Function(String channel)? onSubscribed;

  /// Fires when late Helix lookup fills an anonymous session.
  final VoidCallback? onIdentityResolved;

  bool _disposed = false;
  final _httpClient = http.Client();

  // Chat status splash: ROOMSTATE tags plus Helix stream info.
  late final ChatStatusComposer _status = ChatStatusComposer(
    twitchApi: twitchApi,
    twitchAuth: twitchAuth,
    chat: chat,
    session: session,
    strings: strings,
    getMaxMessages: getMaxMessages,
    onStreamSeen: onStreamSeen,
    onStreamEnded: onStreamEnded,
  );

  /// In-flight 7TV ID lookups by Twitch id; concurrent joins share one GET.
  final _sevenTvIdInflight =
      <
        String,
        Future<({String userId, String emoteSetId, int connectionIndex})?>
      >{};

  /// Whole resolve-plus-send by Twitch id; concurrent joins share it.
  final _sevenTvSubInflight = <String, Future<void>>{};

  /// Bumped on forget; older joins and resolves stop before side effects.
  final _leaveEpochs = <String, int>{};

  int _epochOf(String channel) => _leaveEpochs[channel] ?? 0;

  bool _isStale(String channel, int epoch) =>
      _disposed || _epochOf(channel) != epoch;

  // Per-join counter: resubscribe re-runs setup, late ROOMSTATE runs once.
  final _joinGenerations = <String, int>{};

  // Highest generation whose post-ID setup already ran.
  final _postIdSetupGenerations = <String, int>{};

  // JOINed channels still needing a broadcaster id.
  final _awaitingPostIdSetup = <String>{};

  // Token whose late identity resolution already asked for reconnect.
  String? _identityReconnectToken;

  // Channels with a join-failure notice; ROOMSTATE clears on late success.
  final _joinFailureNotified = <String>{};

  void dispose() {
    _disposed = true;
    _status.dispose();
    // Release anonymous room-id waiters so timers die with the manager.
    for (final waiters in _roomIdWaiters.values) {
      for (final waiter in waiters) {
        if (!waiter.isCompleted) waiter.complete(null);
      }
    }
    _roomIdWaiters.clear();
    _awaitingPostIdSetup.clear();
    _joinGenerations.clear();
    _postIdSetupGenerations.clear();
    _httpClient.close();
  }

  /// Whether a join-failure notice was shown; suppresses the raw NOTICE.
  bool isJoinFailureNotified(String channel) =>
      _joinFailureNotified.contains(channel);

  Map<String, String> roomStateTags(String channel) =>
      _status.roomStateTags(channel);

  /// Fires when merged ROOMSTATE tags change.
  Listenable get roomStateVersion => _status.roomStateVersion;

  /// Failure state is per socket lifetime, so a fresh socket may re-announce.
  void resetJoinFailureState() => _joinFailureNotified.clear();

  /// Drops per-channel state and unsubscribes 7TV.
  void forgetChannel(String channel) {
    _leaveEpochs[channel] = _epochOf(channel) + 1;
    _awaitingPostIdSetup.remove(channel);
    _joinGenerations.remove(channel);
    _postIdSetupGenerations.remove(channel);
    eventSubTopics.forgetChannel(channel);
    eventSubDecoder.forgetChannel(channel);
    // A rejoin may fail and say so again.
    _joinFailureNotified.remove(channel);
    // Parted channels drop server-side dispatches; lookups run first so IDs remain.
    _unsubscribeSevenTv(channel);
  }

  void _unsubscribeSevenTv(String channel) {
    final sevenTv = sevenTvClient;
    if (sevenTv == null) return;
    final emoteSetId = emoteManager.getSevenTvEmoteSetId(channel);
    if (emoteSetId != null) {
      sevenTv.unsubscribeEmoteSet(
        emoteSetId,
        owner: SevenTvEmoteSetOwner.channel(channel),
      );
    }
    final userId = emoteManager.getSevenTvUserId(channel);
    if (userId != null) sevenTv.unsubscribeUser(userId);
    final twitchId = chat.channelFor(channel)?.info.broadcasterId;
    if (twitchId != null) {
      sevenTv.unsubscribeTwitchChannel(twitchId);
      _sevenTvSubInflight.remove(twitchId);
    }
  }

  bool _sevenTvEmotes = true;
  bool _sevenTvCosmetics = false;

  /// Matches the 7TV socket to settings; feed stays while either is on.
  void applySevenTvSettings({required bool emotes, required bool cosmetics}) {
    if (emotes == _sevenTvEmotes && cosmetics == _sevenTvCosmetics) return;
    _sevenTvEmotes = emotes;
    _sevenTvCosmetics = cosmetics;
    final sevenTv = sevenTvClient;
    if (sevenTv == null) return;
    for (final channel in chat.names) {
      _unsubscribeSevenTv(channel);
      final twitchId = chat.channelFor(channel)?.info.broadcasterId;
      if (twitchId == null || !(emotes || cosmetics)) continue;
      unawaited(
        _resolveSevenTvAndSubscribe(channel, twitchId, _epochOf(channel)),
      );
    }
    sevenTv.enabled = emotes || cosmetics;
  }

  int slowModeSeconds(String channel) => _status.slowModeSeconds(channel);

  void stopChatStatusTimer(String channel) => _status.stopFor(channel);

  Future<void> subscribeChannel(String channelName) async {
    // Prototype channels never reach IRC, EventSub or Helix.
    if (FakeHistory.isFake(channelName)) return;
    // Only the read socket JOINs: PRIVMSG sends fine without joining.
    ircRead.join(channelName);
    final epoch = _epochOf(channelName);
    final generation = (_joinGenerations[channelName] ?? 0) + 1;
    _joinGenerations[channelName] = generation;
    _awaitingPostIdSetup.add(channelName);

    try {
      final auth = twitchAuth;
      // Resubscribe has the id; first join resolves via ROOMSTATE or Helix.
      var channelUserId = chat.channelFor(channelName)?.info.broadcasterId;
      if (channelUserId == null || channelUserId.isEmpty) {
        final signedIn = auth.accessToken != null;
        if (signedIn) unawaited(Future.microtask(_lookupJoinTail));
        // Long queues outlast 10 s; signed out there is no Helix fallback.
        channelUserId = await _waitForRoomId(
          channelName,
          timeout: signedIn
              ? const Duration(seconds: 10)
              : const Duration(minutes: 2),
        );
        if (_isStale(channelName, epoch)) return;
        // JOIN never landed (socket down): ask Helix directly.
        if (channelUserId == null && signedIn) {
          channelUserId = await twitchApi.getUserId(auth, channelName);
          if (_isStale(channelName, epoch)) return;
        }
      }
      if (channelUserId == null) return;
      await _setupChannelData(channelName, channelUserId, epoch, generation);
    } catch (_) {
      logDebug('[ChatConn] subscribeChannel failed for $channelName');
    }
  }

  /// Runs per-channel setup once the broadcaster id is known.
  Future<void> _setupChannelData(
    String channelName,
    String channelId,
    int epoch,
    int generation,
  ) async {
    if (_isStale(channelName, epoch)) return;
    if ((_postIdSetupGenerations[channelName] ?? -1) >= generation) return;
    _postIdSetupGenerations[channelName] = generation;
    _awaitingPostIdSetup.remove(channelName);

    final auth = twitchAuth;
    chat.channelFor(channelName)?.info.setBroadcasterId(channelId);
    // Never awaits: a dead edge degrades to the IRC highlight path.
    try {
      pubSub?.listen(channelName, channelId);
    } catch (_) {
      logDebug('[ChatConn] pubsub listen failed for $channelName');
    }
    onSubscribed?.call(channelName);
    // First join fetches own emotes; later joins attach them.
    unawaited(emoteManager.loadUserEmotes(auth, {channelName: channelId}));
    // Map before any await or resubscribe events drop for lack of channel.
    eventSubDecoder.setChannelMapping(channelId, channelName);
    _trackedLoad(
      channelName,
      'badges',
      () => badgeService.fetchChannelBadges(auth, channelId, channelName),
    );

    emoteManager.accessToken = auth.accessToken;
    Future<void>? emoteResolve;
    if (!emoteManager.emotesResolved(channelName)) {
      emoteManager.markEmotesResolved(channelName);
      emoteResolve = _trackedLoad(
        channelName,
        'emotes',
        () => emoteManager.resolveEmotes(channelName, channelId),
      );
    }

    unawaited(
      _resolveSevenTvAndSubscribe(channelName, channelId, epoch, emoteResolve),
    );

    if (session.login == null && auth.accessToken != null) {
      final token = auth.accessToken;
      Map<String, dynamic>? currentUser;
      try {
        currentUser = await ensureCurrentUser(auth);
      } catch (_) {
        logDebug(
          '[ChatConn] getCurrentUser failed during setup for $channelName',
        );
      }
      // A switch during lookup must not overwrite the new identity.
      if (currentUser != null &&
          auth.accessToken == token &&
          !auth.isActiveExpired) {
        session.apply(currentUser['login'], userId: currentUser['id']);
        // Sockets are still anonymous; ask the manager to reconnect authed.
        if (_identityReconnectToken != token) {
          _identityReconnectToken = token;
          onIdentityResolved?.call();
        }
      }
      if (_isStale(channelName, epoch)) return;
    }

    eventSubTopics.subscribeChannel(channelName, channelId);
    connectionStateNotifier.value++;
    _status.startFor(channelName);
  }

  void subscribeAll(List<String> channels) {
    for (final channel in channels) {
      unawaited(subscribeChannel(channel));
    }
  }

  Future<void> _trackedLoad(
    String channel,
    String key,
    Future<void> Function() load,
  ) {
    final done = load()
        .then((_) => chat.clearLoadFailure(channel, key))
        .catchError((Object e) {
          chat.recordLoadFailure(channel, key);
          logDebug('[ChatConn] $key load failed for $channel: $e');
        });
    unawaited(done);
    return done;
  }

  /// Re-runs failed per-channel loads; driven by the UI retry affordance.
  void retryChannelData(String channel) {
    final userId = chat.channelFor(channel)?.info.broadcasterId;
    if (userId == null) return;
    final auth = twitchAuth;
    _trackedLoad(
      channel,
      'badges',
      () => badgeService.fetchChannelBadges(auth, userId, channel),
    );
    emoteManager.accessToken = auth.accessToken;
    _trackedLoad(
      channel,
      'emotes',
      () => emoteManager.resolveEmotes(channel, userId),
    );
  }

  Future<void> _resolveSevenTvAndSubscribe(
    String channelName,
    String twitchChannelId,
    int epoch, [
    Future<void>? emoteResolve,
  ]) {
    if (sevenTvClient == null) return Future.value();
    final inflight = _sevenTvSubInflight[twitchChannelId];
    if (inflight != null) return inflight;
    final future = _doResolveSevenTvAndSubscribe(
      channelName,
      twitchChannelId,
      epoch,
      emoteResolve,
    );
    _sevenTvSubInflight[twitchChannelId] = future;
    // Copy reports no unhandled errors.
    future
        .whenComplete(() => _sevenTvSubInflight.remove(twitchChannelId))
        .ignore();
    return future;
  }

  Future<void> _doResolveSevenTvAndSubscribe(
    String channelName,
    String twitchChannelId,
    int epoch, [
    Future<void>? emoteResolve,
  ]) async {
    if (!_sevenTvEmotes) {
      // Channel feed alone needs no 7TV ids.
      if (_sevenTvCosmetics) {
        sevenTvClient!.subscribeTwitchChannel(twitchChannelId);
      }
      return;
    }
    // Check if EmoteManager already has the IDs from resolveEmotes.
    var cachedEmoteSetId = emoteManager.getSevenTvEmoteSetId(channelName);
    var cachedUserId = emoteManager.getSevenTvUserId(channelName);
    if ((cachedEmoteSetId == null || cachedUserId == null) &&
        emoteResolve != null) {
      // resolveEmotes fetches the same payload; wait briefly instead of refetching.
      await emoteResolve.timeout(const Duration(seconds: 3), onTimeout: () {});
      if (_isStale(channelName, epoch)) return;
      cachedEmoteSetId = emoteManager.getSevenTvEmoteSetId(channelName);
      cachedUserId = emoteManager.getSevenTvUserId(channelName);
    }

    String finalEmoteSetId;
    String finalUserId;

    if (cachedEmoteSetId != null && cachedUserId != null) {
      finalEmoteSetId = cachedEmoteSetId;
      finalUserId = cachedUserId;
    } else {
      // Coalesce concurrent lookups into a single GET.
      final inflight = _sevenTvIdInflight[twitchChannelId];
      final Future<({String userId, String emoteSetId, int connectionIndex})?>
      lookup;
      if (inflight != null) {
        lookup = inflight;
      } else {
        final future = _fetchSevenTvIds(channelName, twitchChannelId);
        _sevenTvIdInflight[twitchChannelId] = future;
        // Copy reports no unhandled errors.
        future
            .whenComplete(() => _sevenTvIdInflight.remove(twitchChannelId))
            .ignore();
        lookup = future;
      }
      final ids = await lookup;
      if (ids == null || _isStale(channelName, epoch)) return;
      finalEmoteSetId = ids.emoteSetId;
      finalUserId = ids.userId;
      if (ids.connectionIndex >= 0) {
        emoteManager.setSevenTvConnectionIndex(
          channelName,
          ids.connectionIndex,
        );
      }
      // Persisted so forgetChannel can unsubscribe both ids.
      emoteManager.setSevenTvEmoteSetId(channelName, finalEmoteSetId);
      emoteManager.setSevenTvUserId(channelName, finalUserId);
    }

    // Settings may change during awaits; re-read flags before subscribing.
    final client = sevenTvClient!;
    if (_sevenTvEmotes) {
      client.subscribeEmoteSet(
        finalEmoteSetId,
        owner: SevenTvEmoteSetOwner.channel(channelName),
      );
      if (!client.hasUserSubscription(finalUserId)) {
        client.subscribeUser(finalUserId);
      }
    }
    if ((_sevenTvEmotes || _sevenTvCosmetics) &&
        !client.hasTwitchChannelSubscription(twitchChannelId)) {
      client.subscribeTwitchChannel(twitchChannelId);
    }
  }

  Future<({String userId, String emoteSetId, int connectionIndex})?>
  _fetchSevenTvIds(String channelName, String twitchChannelId) async {
    final uri = Uri.parse('https://7tv.io/v3/users/twitch/$twitchChannelId');
    try {
      return await retryTransient(() async {
        final res = await _httpClient.get(uri).timeout(httpTimeout);
        throwOnTransientHttpError(res.statusCode, uri);
        if (res.statusCode != 200) return null;
        // Big channels carry megabytes: decode off the UI isolate.
        final ids = await _decodeSevenTvIds(res.bodyBytes);
        if (ids.userId == null || ids.emoteSetId == null) return null;
        return (
          userId: ids.userId!,
          emoteSetId: ids.emoteSetId!,
          connectionIndex: ids.connectionIndex,
        );
      }, attempts: 2);
    } catch (e) {
      logDebug('[ChatConn] 7TV ids failed for $channelName: $e');
      return null;
    }
  }

  /// Decodes the 7TV payload off the UI isolate. Static so the message holds only bytes.
  static Future<({String? userId, String? emoteSetId, int connectionIndex})>
  _decodeSevenTvIds(Uint8List bytes) => Isolate.run(() {
    final data = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    final user = data['user'] as Map<String, dynamic>?;
    final connections = user?['connections'] as List<dynamic>? ?? const [];
    var twitchIndex = -1;
    for (var i = 0; i < connections.length; i++) {
      final connection = connections[i];
      if (connection is Map<String, dynamic> &&
          connection['platform'] == 'TWITCH') {
        twitchIndex = i;
        break;
      }
    }
    return (
      userId: user?['id'] as String?,
      emoteSetId:
          (data['emote_set'] as Map<String, dynamic>?)?['id'] as String?,
      connectionIndex: twitchIndex,
    );
  });

  // Channel user id from ROOMSTATE room-id; waits boundedly for it.
  final _roomIdWaiters = <String, List<Completer<String?>>>{};

  Future<String?> _waitForRoomId(
    String channel, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final existing = roomStateTags(channel)['room-id'];
    if (existing != null && existing.isNotEmpty) return existing;
    final completer = Completer<String?>();
    _roomIdWaiters.putIfAbsent(channel, () => []).add(completer);
    try {
      return await completer.future.timeout(timeout, onTimeout: () => null);
    } finally {
      _roomIdWaiters[channel]?.remove(completer);
      if (_roomIdWaiters[channel]?.isEmpty ?? true) {
        _roomIdWaiters.remove(channel);
      }
    }
  }

  void _completeRoomId(String channel, String roomId) {
    final waiters = _roomIdWaiters.remove(channel);
    if (waiters == null) return;
    for (final w in waiters) {
      if (!w.isCompleted) w.complete(roomId);
    }
  }

  bool _tailRunning = false;

  /// Helix lookups for not-yet-sent JOINs, last joined first; meets IRC joins mid-queue.
  Future<void> _lookupJoinTail() async {
    if (_tailRunning) return;
    _tailRunning = true;
    final tried = <String>{};
    try {
      while (!_disposed && twitchAuth.accessToken != null) {
        final queued = ircRead.queuedJoins;
        int rank(String c) {
          final i = queued.indexOf(c);
          return i < 0 ? queued.length : i;
        }

        String? next;
        for (final c in _roomIdWaiters.keys) {
          if (tried.contains(c) || ircRead.joinSent(c)) continue;
          if (next == null || rank(c) >= rank(next)) next = c;
        }
        if (next == null) return;
        tried.add(next);
        final id = await twitchApi.getUserId(twitchAuth, next);
        if (id != null && !_disposed) _completeRoomId(next, id);
      }
    } finally {
      _tailRunning = false;
    }
  }

  /// ROOMSTATE handler: merges mode tags, completes id waiters. Always confirms membership.
  bool handleRoomState(IrcRoomStateEvent event) {
    if (_disposed) return false;
    // Failed join just got in: drop its failure row.
    _joinFailureNotified.remove(event.channel);
    chat
        .channelFor(event.channel)
        ?.messages
        .removeSystem(_joinFailedId(event.channel));
    _status.onRoomState(event.channel, event.tags);
    final roomId = event.tags['room-id'];
    if (roomId != null && roomId.isNotEmpty) {
      _completeRoomId(event.channel, roomId);
      final generation = _joinGenerations[event.channel];
      // Id wait may time out first; finish setup here so a late id still wires data.
      if (generation != null && _awaitingPostIdSetup.contains(event.channel)) {
        unawaited(
          _setupChannelData(
            event.channel,
            roomId,
            _epochOf(event.channel),
            generation,
          ),
        );
      }
    }
    return true;
  }

  /// Id of [channel]'s join failure row, removed by its ROOMSTATE.
  static String _joinFailedId(String channel) => 'sys_join:$channel:failed';

  /// Posts one retrying line for a JOIN past timeout; ROOMSTATE removes it.
  void handleJoinTimedOut(String channel) {
    if (_disposed || !_joinFailureNotified.add(channel)) return;
    onSystemMessage(
      channel,
      strings().joinTimedOutRetrying(channel),
      messageId: _joinFailedId(channel),
    );
  }

  /// JOIN-failure handler for the read socket; connection keeps retrying.
  void handleJoinFailed(IrcJoinFailureEvent event) {
    if (_disposed) return;
    // Timeout notice already said this; do not repeat it.
    if (event.reason == JoinFailureReason.noResponse &&
        _joinFailureNotified.contains(event.channel)) {
      return;
    }
    final text = switch (event.reason) {
      // Definitive: the channel really is unavailable.
      JoinFailureReason.suspended => strings().joinFailedSuspended(
        event.channel,
      ),
      // Missing echo is ambiguous; report failure without claiming absence.
      JoinFailureReason.noResponse => strings().joinFailedNoResponse(
        event.channel,
      ),
    };
    _joinFailureNotified.add(event.channel);
    onSystemMessage(
      event.channel,
      text,
      messageId: _joinFailedId(event.channel),
    );
  }
}
