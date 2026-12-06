import 'dart:async';
import 'dart:convert';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:ermchat/util/connectivity.dart';
import 'package:ermchat/util/prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ermchat/irc/join_rate_limiter.dart';
import 'package:ermchat/irc/decode/decoder.dart';
import 'package:ermchat/irc/decode/events.dart';
import 'package:ermchat/irc/message.dart';
import 'package:ermchat/irc/transport/events.dart';
import 'package:ermchat/irc/transport/read.dart';
import 'package:ermchat/irc/transport/write.dart';
import '../helpers/fake_web_socket.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/eventsub/decode/decoder.dart';
import 'package:ermchat/eventsub/decode/events.dart';
import 'package:ermchat/eventsub/topics.dart';
import 'package:ermchat/eventsub/transport/connection.dart';
import 'package:ermchat/eventsub/transport/events.dart';
import 'package:ermchat/services/seven_tv_event_client.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:ermchat/models/emote_fetch_tier.dart';
import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/emotes/emote_catalog.dart';
import 'package:ermchat/services/chat_connection_manager.dart';
import 'package:ermchat/services/chat_sender.dart';
import 'package:ermchat/services/chat_channel_setup.dart';
import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/chat/channel/messages.dart' show SystemLine;
import 'package:ermchat/client/session.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/services/twitch_api.dart';
import 'package:ermchat/services/chat_liveness.dart';
import 'package:ermchat/services/twitch_auth.dart';
import 'package:ermchat/services/twitch_oauth.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/services/user_store.dart';
import 'package:http/testing.dart' as http_testing;
import 'package:http/testing.dart';
import 'package:ermchat/services/recent_messages.dart';

class _TestEventSub extends EventSubService {
  _TestEventSub(this.channels, {super.connectivityService, super.clock});

  final List<FakeWebSocketChannel> channels;
  int opened = 0;

  @override
  WebSocketChannel openChannel(String url) =>
      channels[(opened++).clamp(0, channels.length - 1)];
}

class _TestService extends IrcService {
  _TestService(
    this.channels, {
    this.onOpen,
    super.connectivityService,
    super.joinBudget,
  });

  final List<FakeWebSocketChannel> channels;
  final void Function()? onOpen;
  int openAttempts = 0;

  @override
  Future<WebSocketChannel> openChannel() async {
    openAttempts++;
    onOpen?.call();
    final idx = (openAttempts - 1).clamp(0, channels.length - 1);
    return channels[idx];
  }
}

class _TestReadService extends IrcReadService {
  _TestReadService(this.channels, {super.joinBudget, super.wsUrlOverride});

  final List<FakeWebSocketChannel> channels;

  @override
  Future<WebSocketChannel> openChannel() async => channels.first;
}

/// A proxied read socket whose proxy never answers.
class _RoutedReadService extends IrcReadService {
  _RoutedReadService(this.dialed) : super(wsUrlOverride: 'ws://proxy.test/ws');

  final List<String> dialed;

  @override
  Future<WebSocketChannel> openChannel() async {
    dialed.add(socketUri.host);
    return FakeWebSocketChannel(failReady: socketUri.host == 'proxy.test');
  }
}

Map<String, dynamic> _welcome({String id = 'session-test', int timeout = 10}) =>
    {
      'metadata': {'message_type': 'session_welcome'},
      'payload': {
        'session': {'id': id, 'keepalive_timeout_seconds': timeout},
      },
    };

Map<String, dynamic> _hello({int heartbeatInterval = 30000}) => {
  'op': 1,
  'd': {'heartbeat_interval': heartbeatInterval},
};

Map<String, dynamic> _emoteSetUpdate({
  required String emoteSetId,
  List<Map<String, dynamic>>? pushed,
  List<Map<String, dynamic>>? pulled,
  List<Map<String, dynamic>>? updated,
  String? actor,
}) => {
  'op': 0,
  'd': {
    'type': 'emote_set.update',
    // ignore: use_null_aware_elements
    'body': <String, dynamic>{
      'id': emoteSetId,
      'pushed': ?pushed,
      'pulled': ?pulled,
      'updated': ?updated,
      if (actor != null) 'actor': {'display_name': actor},
    },
  },
};

Map<String, dynamic> _userUpdate({
  required String userId,
  required String newEmoteSetId,
  required String oldEmoteSetId,
  int connectionIndex = 0,
  String? actor,
}) => {
  'op': 0,
  'd': {
    'type': 'user.update',
    'body': {
      'id': userId,
      'kind': 1,
      'updated': [
        {
          'key': 'connections',
          'index': connectionIndex,
          'nested': true,
          'value': [
            {
              'key': 'emote_set_id',
              'type': 'string',
              'value': newEmoteSetId,
              'old_value': oldEmoteSetId,
            },
          ],
        },
      ],
      if (actor != null) 'actor': {'display_name': actor},
    },
  },
};

TwitchMessage _msg(String id, String text, {String? replyToParentId}) =>
    TwitchMessage(
      login: 'user',
      text: text,
      messageId: id,
      channel: 'test',
      replyToParentId: replyToParentId,
      replyToUser: replyToParentId != null ? 'parent' : null,
      replyToText: replyToParentId != null ? 'parent text' : null,
    );

/// Modern Twitch-style reply: carries the explicit thread-root tag the store
/// indexes on, in addition to the direct-parent reference.
TwitchMessage _taggedMsg(
  String id,
  String text, {
  required String rootId,
  String? parentId,
}) => TwitchMessage(
  login: 'user',
  text: text,
  messageId: id,
  channel: 'test',
  replyToParentId: parentId ?? rootId,
  replyToUser: 'parent',
  replyThreadRootId: rootId,
);

class _NoopEventSub extends EventSubService {
  @override
  Future<void> connect({String? url}) async {}
}

class _LiveEventSub extends EventSubService {
  int connectCalls = 0;
  int disconnectCalls = 0;

  @override
  Future<void> connect({String? url}) async {
    connectCalls++;
  }

  @override
  String? get sessionId => connectCalls > 0 ? 'live-session' : null;

  @override
  bool get isConnected => true;

  @override
  void disconnect({bool emitStatus = true}) {
    disconnectCalls++;
  }
}

class _RecordingIrc extends _TestIrc {
  /// (username at send time, text) - exposes which account a PRIVMSG rode.
  final sent = <(String?, String)>[];

  @override
  void sendMessage(
    String channelName,
    String text, {
    String? replyParentMessageId,
    String? clientNonce,
  }) {
    sent.add((username, text));
  }
}

class _LoopIrcRead extends IrcReadService {
  _LoopIrcRead(this.socket);

  final FakeWebSocketChannel socket;
  int openAttempts = 0;

  @override
  Future<WebSocketChannel> openChannel() async {
    openAttempts++;
    return socket;
  }
}

class _StaleEventSub extends _NoopEventSub {
  _StaleEventSub({
    this.stale = false,
    this.connected = true,
    this.reconnecting = false,
  });

  final bool stale;
  final bool connected;
  final bool reconnecting;
  int forceCalls = 0;

  @override
  bool get isConnected => connected;

  @override
  bool get isReconnecting => reconnecting;

  @override
  bool get isStale => stale;

  @override
  Future<void> forceReconnect() async {
    forceCalls++;
  }
}

class _StaleSevenTv extends SevenTvEventClient {
  _StaleSevenTv({
    this.stale = false,
    this.connected = true,
    this.reconnecting = false,
    this.rateLimited = false,
  });

  final bool stale;
  final bool connected;
  final bool reconnecting;
  final bool rateLimited;
  int forceCalls = 0;

  @override
  bool get isConnected => connected;

  @override
  bool get isReconnecting => reconnecting;

  @override
  bool get isRateLimited => rateLimited;

  @override
  bool get isStale => stale;

  @override
  Future<void> forceReconnect() async {
    forceCalls++;
  }
}

class _TestSevenTv extends SevenTvEventClient {
  final channels = <FakeWebSocketChannel>[];

  @override
  Future<WebSocketChannel> openChannel() async {
    final channel = FakeWebSocketChannel();
    channels.add(channel);
    return channel;
  }
}

class _TestIrc extends IrcService {
  final _statusCtrl = StreamController<IrcConnectionStatus>.broadcast(
    sync: true,
  );
  bool alive = true;
  int connectCalls = 0;
  int openAttempts = 0;
  FakeWebSocketChannel? _stubChannel;

  @override
  Future<void> connect({
    required String username,
    required String accessToken,
    bool useProxy = true,
  }) async {
    connectCalls++;
    this.username = username.toLowerCase();
    token = accessToken;
  }

  @override
  Future<bool> checkAlive({
    Duration timeout = const Duration(seconds: 5),
  }) async => alive;

  @override
  Future<WebSocketChannel> openChannel() async {
    openAttempts++;
    return _stubChannel ??= FakeWebSocketChannel();
  }

  @override
  Stream<IrcConnectionStatus> get onStatus => _statusCtrl.stream;

  @override
  bool get isConnected => channel != null;

  void emitConnected() {
    channel = _stubChannel ??= FakeWebSocketChannel();
    _statusCtrl.add(IrcConnectionStatus.connected);
  }

  void emitDisconnected() {
    channel = null;
    _statusCtrl.add(IrcConnectionStatus.disconnected);
  }

  @override
  void dispose() {
    _stubChannel?.dispose();
    _statusCtrl.close();
    super.dispose();
  }
}

class _NoopIrcRead extends IrcReadService {
  @override
  Future<void> connect({
    required String username,
    required String accessToken,
    bool useProxy = true,
  }) async {}

  /// Feeds a ROOMSTATE through the real dispatch path so readiness tracking
  /// sees the read side confirm like production traffic.
  void confirmJoin(String channel) {
    username ??= 'testuser';
    handleLine('@room-id=1 :tmi.twitch.tv ROOMSTATE #$channel');
  }
}

class _JoinRecordingRead extends _TestIrcRead {
  final joins = <String>[];

  @override
  void join(String channel) => joins.add(channel);
}

class _TestIrcRead extends IrcReadService {
  final _statusCtrl = StreamController<IrcConnectionStatus>.broadcast(
    sync: true,
  );

  bool fakeConnected = false;

  @override
  bool get isConnected => fakeConnected;

  /// Feeds a ROOMSTATE line through the real dispatch path so the manager's
  /// read-side tracking sees it exactly like production traffic.
  void confirmJoin(String channel) {
    username ??= 'testuser';
    handleLine('@room-id=1 :tmi.twitch.tv ROOMSTATE #$channel');
  }

  @override
  Future<void> connect({
    required String username,
    required String accessToken,
    bool useProxy = true,
  }) async {}

  @override
  Stream<IrcConnectionStatus> get onStatus => _statusCtrl.stream;

  void emitConnected() {
    _statusCtrl.add(IrcConnectionStatus.connected);
  }

  void emitDisconnected() {
    _statusCtrl.add(IrcConnectionStatus.disconnected);
  }

  @override
  void dispose() {
    _statusCtrl.close();
    super.dispose();
  }
}

/// EmoteManager that records viewed emotes and feeds a fake channel cache, so
/// usage tracking is observable without fetching.
class _SpyEmoteManager extends EmoteManager {
  _SpyEmoteManager({required super.tier})
    : super(fetchStagger: Duration.zero, cacheCapMb: 0);

  static const _emote = Emote(
    id: 'e1',
    code: 'E1',
    meta: BttvMeta(),
    scales: {EmoteScale.medium: 'https://example.com/e1.png'},
  );

  final List<String> viewedIds = [];

  @override
  void markEmotesViewed(List<Emote> emotes) {
    viewedIds.addAll(emotes.map((e) => e.id));
    super.markEmotesViewed(emotes);
  }

  @override
  Emote? emoteById(String id) => id == _emote.id ? _emote : null;

  @override
  EmoteLookup? byCode(String channel) =>
      EmoteLookup(byCode: const {'E1': _emote}, suggestions: const [_emote]);

  @override
  EmoteLookup? byCodeForSender(String channel, String? senderTwitchId) =>
      byCode(channel);
}

/// SevenTvEventClient that counts subscribe calls, so channel-setup dedup
/// is observable without a socket.
class _RecordingSevenTvClient extends SevenTvEventClient {
  int emoteSetSubscribes = 0;
  int userSubscribes = 0;
  int channelSubscribes = 0;
  final emoteSetIds = <String>[];
  final emoteSetUnsubscribes = <String>[];

  @override
  void subscribeEmoteSet(String emoteSetId, {SevenTvEmoteSetOwner? owner}) {
    emoteSetIds.add(emoteSetId);
    emoteSetSubscribes++;
    super.subscribeEmoteSet(emoteSetId, owner: owner);
  }

  @override
  void unsubscribeEmoteSet(String emoteSetId, {SevenTvEmoteSetOwner? owner}) {
    emoteSetUnsubscribes.add(emoteSetId);
    super.unsubscribeEmoteSet(emoteSetId, owner: owner);
  }

  @override
  void subscribeUser(String userId) {
    userSubscribes++;
    super.subscribeUser(userId);
  }

  @override
  void subscribeTwitchChannel(String channelId) {
    channelSubscribes++;
    super.subscribeTwitchChannel(channelId);
  }
}

/// EmoteManager with canned 7TV ids and no network, so channel setup
/// reaches the subscribe step without fetching.
class _CachedEmoteManager extends EmoteManager {
  String setId = 'set1';
  String? reconcileTo;

  @override
  String? getSevenTvEmoteSetId(String channel) => setId;

  @override
  String? getSevenTvUserId(String channel) => 'user1';

  @override
  Future<void> reconcileSevenTvChannel(String channel) async {
    final next = reconcileTo;
    if (next != null) setId = next;
  }

  @override
  Future<void> loadUserEmotes(
    TwitchAuth auth,
    Map<String, String> openChannelUserIds,
  ) async {}
}

class _NoopBadgeService extends TwitchBadgeService {
  @override
  Future<void> fetchChannelBadges(
    TwitchAuth auth,
    String broadcasterId,
    String channel,
  ) async {}
}

ChatConnectionManager _makeConn({
  required Map<String, List<TwitchMessage>> channelMessages,
  required int maxMessages,
  EmoteManager? emoteManager,
  IrcService? irc,
  IrcReadService? ircRead,
  JoinRateLimiter? joinBudget,
}) {
  final api = TwitchApi(client: http.Client());
  final chat = Chat();
  final session = Session();
  chat.ensure('test');
  for (final entry in channelMessages.entries) {
    final channel = chat.ensure(entry.key);
    for (final msg in entry.value.reversed) {
      channel.messages.add(msg, maxMessages: 1000000);
    }
  }
  return ChatConnectionManager(
    ChatConnectionConfig(
      services: ChatServices(
        twitchApi: api,
        eventSub: EventSubService(),
        irc: irc ?? IrcService(),
        ircRead: ircRead ?? IrcReadService(),
        emoteManager: emoteManager ?? EmoteManager(),
        badgeService: TwitchBadgeService(),
        userStore: UserStore(),
        twitchAuth: TwitchAuth(),
        joinBudget: joinBudget,
      ),
      chat: chat,
      session: session,
      bridge: ChatViewBridge(
        mentionsChannel: '@mentions',
        onSystemMessage:
            (c, t, {Color? accent, String? messageId, bool keep = false}) {},
        onConnStatus: (c, s) {},
        getSelectedChannel: () => null,
        getMaxMessagesPerChannel: () => maxMessages,
      ),
      sinks: ChatSinks(
        onCommand: (t, c, a) {},
        getReplyToMsg: () => null,
        setReplyToMsg: (v) {},
      ),
    ),
  );
}

ChatConnectionManager _makeReconnectConn({
  required EventSubService eventSub,
  required IrcService irc,
  required void Function() onReconnected,
  IrcReadService? ircRead,
  List<String>? channels,
  Map<String, List<TwitchMessage>>? channelMessages,
  Map<String, String>? chatStatus,
  void Function(String, String, {Color? accent, String? messageId, bool keep})?
  onSystemMessage,
  void Function(String, SystemLine)? onConnStatus,
  String? currentUserLogin,
  void Function(HypeTrainEvent event)? onHypeTrain,
  TwitchAuth? auth,
  Chat? chat,
  Map<String, String>? channelUserIds,
  http.Client? client,
}) {
  final api = TwitchApi(client: client ?? http.Client());
  final effectiveAuth = auth ?? TwitchAuth();
  if (auth == null) {
    effectiveAuth.accessToken = 'test-token';
  }
  final effectiveChat = chat ?? Chat();
  final effectiveSession = Session();
  for (final name in channels ?? []) {
    effectiveChat.ensure(name);
  }
  for (final entry in (channelMessages ?? {}).entries) {
    final c = effectiveChat.ensure(entry.key);
    for (final msg in entry.value.reversed) {
      c.messages.add(msg, maxMessages: 1000000);
    }
  }
  for (final entry in (chatStatus ?? {}).entries) {
    effectiveChat.ensure(entry.key);
    effectiveChat.channelFor(entry.key)?.info.setStatus(entry.value);
  }
  for (final entry in (channelUserIds ?? {}).entries) {
    effectiveChat.ensure(entry.key);
    effectiveChat.channelFor(entry.key)?.info.setBroadcasterId(entry.value);
  }
  if (currentUserLogin != null) {
    effectiveSession.seed(currentUserLogin);
  }
  return ChatConnectionManager(
    ChatConnectionConfig(
      services: ChatServices(
        twitchApi: api,
        eventSub: eventSub,
        irc: irc,
        ircRead: ircRead ?? _NoopIrcRead(),
        emoteManager: EmoteManager(),
        badgeService: TwitchBadgeService(),
        userStore: UserStore(),
        twitchAuth: effectiveAuth,
      ),
      chat: effectiveChat,
      session: effectiveSession,
      bridge: ChatViewBridge(
        mentionsChannel: '@mentions',
        onSystemMessage:
            onSystemMessage ??
            (c, t, {Color? accent, String? messageId, bool keep = false}) {},
        onConnStatus: onConnStatus ?? (c, s) {},
        getSelectedChannel: () => null,
        getMaxMessagesPerChannel: () => 100,
      ),
      sinks: ChatSinks(
        onCommand: (t, c, a) {},
        getReplyToMsg: () => null,
        setReplyToMsg: (v) {},
        onReconnected: onReconnected,
        onHypeTrain: onHypeTrain,
      ),
    ),
  );
}

void main() {
  group('proxy routing', () {
    test('anonymous connects skip the proxy', () {
      fakeAsync((async) {
        final service = _TestReadService([
          FakeWebSocketChannel(),
        ], wsUrlOverride: 'ws://proxy.test/ws');
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();
        expect(service.socketUri.host, 'proxy.test');

        service.disconnect();
        service.connect(
          username: 'justinfan1234',
          accessToken: 'anonymous',
          useProxy: false,
        );
        async.flushMicrotasks();
        expect(service.socketUri.host, 'irc-ws.chat.twitch.tv');
        service.dispose();
      });
    });

    test('an unreachable proxy falls back to Twitch, then retries it', () {
      fakeAsync((async) {
        final dialed = <String>[];
        final service = _RoutedReadService(dialed);
        service.connect(username: 'user', accessToken: 'token');
        async.elapse(const Duration(seconds: 5));
        expect(dialed, [
          'proxy.test',
          'proxy.test',
          'irc-ws.chat.twitch.tv',
        ], reason: 'two failed proxy dials, then Twitch at once');
        expect(service.isConnected, isTrue);

        service.handleLine(':tmi.twitch.tv RECONNECT');
        async.flushMicrotasks();
        expect(dialed.last, 'irc-ws.chat.twitch.tv', reason: 'still cooling');

        async.elapse(const Duration(minutes: 10));
        final before = dialed.length;
        service.handleLine(':tmi.twitch.tv RECONNECT');
        async.elapse(const Duration(seconds: 5));
        expect(dialed.sublist(before), [
          'proxy.test',
          'proxy.test',
          'irc-ws.chat.twitch.tv',
        ], reason: 'cooldown over: the proxy gets another try');
        service.dispose();
      });
    });
  });

  group('reconnect backoff', () {
    test('delays grow 1s, 2s, 4s, then cap at 8s and never give up', () {
      fakeAsync((async) {
        final times = <Duration>[];
        final service = _TestService(
          List.generate(12, (_) => FakeWebSocketChannel(failReady: true)),
          onOpen: () => times.add(async.elapsed),
        );
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();
        expect(times, hasLength(1));

        async.elapse(const Duration(seconds: 30));
        async.flushMicrotasks();
        expect(times.length, greaterThanOrEqualTo(6), reason: 'keeps retrying');

        final gaps = [
          for (var i = 1; i < times.length; i++) times[i] - times[i - 1],
        ];
        // 1s, 2s, 4s, then 8s (all with ±25% jitter).
        expect(gaps[0].inMilliseconds, inInclusiveRange(700, 1300));
        expect(gaps[1].inMilliseconds, inInclusiveRange(1400, 2600));
        expect(gaps[2].inMilliseconds, inInclusiveRange(2800, 5200));
        expect(gaps[3].inMilliseconds, inInclusiveRange(5600, 10400));
        expect(
          gaps[4].inMilliseconds,
          inInclusiveRange(5600, 10400),
          reason: 'capped at 8s',
        );

        // Never gives up: keeps retrying long after the old 8-attempt cap.
        async.elapse(const Duration(seconds: 60));
        expect(times.length, greaterThan(8));

        service.dispose();
      });
    });

    test('success resets the counter (next failure retries at ~1s)', () {
      fakeAsync((async) {
        final service = _TestService([
          FakeWebSocketChannel(failReady: true),
          FakeWebSocketChannel(failReady: true),
          FakeWebSocketChannel(failReady: true),
          FakeWebSocketChannel(),
        ]);
        final statuses = <IrcConnectionStatus>[];
        service.onStatus.listen(statuses.add);
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();

        async.elapse(const Duration(milliseconds: 1250));
        expect(service.openAttempts, 2);
        async.elapse(const Duration(milliseconds: 2600));
        expect(service.openAttempts, 3);
        // 4th attempt succeeds.
        async.elapse(const Duration(milliseconds: 5200));
        expect(service.openAttempts, 4);
        expect(statuses, contains(IrcConnectionStatus.connected));

        // Kill the healthy socket: next retry is ~1s, not 8s.
        final channel = service.channels.last;
        channel.failNow();
        async.flushMicrotasks();
        expect(statuses, contains(IrcConnectionStatus.disconnected));
        async.elapse(const Duration(milliseconds: 1250));
        expect(service.openAttempts, 5);

        service.dispose();
        channel.dispose();
      });
    });

    test('a failed connect does not leave a zombie socket behind', () {
      fakeAsync((async) {
        final service = _TestService([FakeWebSocketChannel(failReady: true)]);
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();
        expect(
          service.isConnected,
          isFalse,
          reason: 'failed handshake must not look connected',
        );

        async.elapse(const Duration(milliseconds: 1250));
        expect(
          service.openAttempts,
          2,
          reason: 'reconnect must not bail on the stale socket',
        );

        service.dispose();
      });
    });
  });

  group('PING/PONG keepalive', () {
    for (final (name, answer) in [
      ('sends keepalive PING and reconnects when no PONG arrives', false),
      ('PONG within the pong window keeps the connection alive', true),
    ]) {
      test(name, () {
        fakeAsync((async) {
          final channel = FakeWebSocketChannel();
          final service = _TestService([channel]);
          final statuses = <IrcConnectionStatus>[];
          service.onStatus.listen(statuses.add);
          service.connect(username: 'user', accessToken: 'token');
          async.flushMicrotasks();
          async.elapse(const Duration(seconds: 61));
          expect(channel.sent, contains('PING :keepalive'), reason: name);
          if (answer) {
            channel.push('PONG :keepalive');
            async.flushMicrotasks();
          }
          async.elapse(const Duration(seconds: 31));
          if (answer) {
            expect(
              statuses,
              isNot(contains(IrcConnectionStatus.disconnected)),
              reason: name,
            );
          } else {
            expect(
              statuses,
              contains(IrcConnectionStatus.disconnected),
              reason: name,
            );
            async.elapse(const Duration(milliseconds: 1250));
            expect(service.openAttempts, 2, reason: name);
          }
          service.dispose();
          channel.dispose();
        });
      });
    }
  });

  group('RECONNECT command', () {
    test('reconnects when the server asks for it', () {
      fakeAsync((async) {
        final channel = FakeWebSocketChannel();
        final service = _TestService([channel]);
        final statuses = <IrcConnectionStatus>[];
        service.onStatus.listen(statuses.add);
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();
        expect(service.openAttempts, 1);

        service.handleLine(':tmi.twitch.tv RECONNECT');
        async.flushMicrotasks();
        expect(statuses, contains(IrcConnectionStatus.disconnected));
        async.elapse(const Duration(milliseconds: 1250));
        expect(service.openAttempts, 2);

        service.dispose();
        channel.dispose();
      });
    });
  });

  group('checkAlive', () {
    for (final (name, push, expectTrue) in [
      (
        'returns true when a PONG echoes the probe token',
        ':tmi.twitch.tv PONG tmi.twitch.tv :alive-check-0',
        true,
      ),
      (
        'a stale keepalive PONG does not satisfy an in-flight probe',
        'PONG :tmi.twitch.tv',
        null,
      ),
      ('returns false on timeout when no PONG arrives', null, false),
    ]) {
      test(name, () {
        fakeAsync((async) {
          final channel = FakeWebSocketChannel();
          final service = _TestService([channel]);
          service.connect(username: 'user', accessToken: 'token');
          async.flushMicrotasks();
          bool? result;
          service.checkAlive().then((value) => result = value);
          async.flushMicrotasks();
          expect(channel.sent, contains('PING :alive-check-0'), reason: name);
          if (push != null && expectTrue == true) {
            channel.push(push);
            async.flushMicrotasks();
            expect(result, isTrue, reason: name);
          } else if (push != null) {
            channel.push(push);
            async.flushMicrotasks();
            expect(result, isNull, reason: name);
            channel.push(':tmi.twitch.tv PONG tmi.twitch.tv :alive-check-0');
            async.flushMicrotasks();
            expect(result, isTrue, reason: name);
          } else {
            async.elapse(const Duration(seconds: 6));
            async.flushMicrotasks();
            expect(result, isFalse, reason: name);
          }
          service.dispose();
          channel.dispose();
        });
      });
    }
  });

  group('forceReconnect', () {
    test('closes the zombie socket and reconnects immediately', () {
      fakeAsync((async) {
        final channel = FakeWebSocketChannel();
        final service = _TestService([channel]);
        final statuses = <IrcConnectionStatus>[];
        service.onStatus.listen(statuses.add);
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();
        expect(service.openAttempts, 1);

        service.forceReconnect();
        async.flushMicrotasks();
        expect(statuses, contains(IrcConnectionStatus.disconnected));
        // The loop restarts right away (no backoff) on a fresh generation.
        expect(service.openAttempts, 2);
        expect(service.isConnected, isTrue);

        service.dispose();
        channel.dispose();
      });
    });
  });

  group('disconnect status clears the socket first', () {
    // The type bar hint renders the "connected" state whenever isConnected is
    // true at rebuild time. Every disconnect path must therefore null the
    // socket BEFORE emitting `disconnected`, or the hint flickers to
    // "connected" for a frame during a disconnect (disconnect -> connect ->
    // disconnect).
    void expectDisconnectedWithSocketCleared(
      void Function(FakeAsync async, _TestService service) trigger,
    ) {
      fakeAsync((async) {
        final channel = FakeWebSocketChannel();
        final service = _TestService([channel]);
        final connectedAtDisconnect = <bool>[];
        service.onStatus.listen((s) {
          if (s == IrcConnectionStatus.disconnected) {
            connectedAtDisconnect.add(service.isConnected);
          }
        });
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();

        trigger(async, service);
        async.flushMicrotasks();

        expect(connectedAtDisconnect, isNotEmpty);
        expect(
          connectedAtDisconnect,
          everyElement(isFalse),
          reason: 'type bar must not read "connected" when disconnect fires',
        );

        service.dispose();
        channel.dispose();
      });
    }

    test('every disconnect path clears the socket first', () {
      final triggers = <void Function(FakeAsync, _TestService)>[
        (_, service) => service.channels.last.failNow(),
        (_, service) => service.handleLine(':tmi.twitch.tv RECONNECT'),
        (async, _) => async.elapse(const Duration(seconds: 92)),
        (_, service) => service.forceReconnect(),
      ];
      triggers.forEach(expectDisconnectedWithSocketCleared);
    });
  });

  group('handshake does not report connected early', () {
    test('isConnected stays false while the handshake is pending', () {
      fakeAsync((async) {
        final ready = Completer<void>();
        final channel = FakeWebSocketChannel(readyCompleter: ready);
        final service = _TestService([channel]);
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();

        // openChannel resolved and assigned nothing yet: the handshake is
        // still in flight, so the socket must not look connected yet.
        expect(
          service.isConnected,
          isFalse,
          reason: 'type bar hint must not flip to connected mid-handshake',
        );

        ready.complete();
        async.flushMicrotasks();
        expect(service.isConnected, isTrue);

        service.dispose();
        channel.dispose();
      });
    });

    test('a hung handshake times out, releases the lock and retries', () {
      fakeAsync((async) {
        final ready = Completer<void>();
        final hanging = FakeWebSocketChannel(readyCompleter: ready);
        final service = _TestService([hanging, FakeWebSocketChannel()]);
        final statuses = <IrcConnectionStatus>[];
        service.onStatus.listen(statuses.add);
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();
        expect(service.openAttempts, 1);

        // The handshake never completes; the 10s connect timeout fails the
        // attempt cleanly instead of hanging `_connecting` forever.
        async.elapse(const Duration(seconds: 11));
        expect(
          statuses,
          isNot(contains(IrcConnectionStatus.disconnected)),
          reason: 'a connect attempt that never served is not an outage',
        );

        async.elapse(const Duration(milliseconds: 1250));
        expect(service.openAttempts, 2);
        expect(
          service.isConnected,
          isTrue,
          reason: 'the next attempt connects because the lock was released',
        );

        service.dispose();
        hanging.dispose();
      });
    });
  });

  group('JOIN rate limiting', () {
    test('JOINs are paced by the token bucket, not fired in a burst', () {
      fakeAsync((async) {
        // The bucket meters itself off an injected clock: fakeAsync advances
        // its own virtual time, not DateTime.now().
        var fakeNow = DateTime(2026, 1, 1);
        final channel = FakeWebSocketChannel();
        final service = _TestService([
          channel,
        ], joinBudget: JoinRateLimiter(now: () => fakeNow));
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();

        // 25 channels exceed the bucket's 20-channel capacity.
        for (var i = 0; i < 25; i++) {
          service.join('c$i');
        }
        async.flushMicrotasks();

        int joinedChannels() {
          var count = 0;
          for (final line in channel.sent) {
            if (!line.startsWith('JOIN #')) continue;
            count += line
                .substring('JOIN #'.length)
                .split(',')
                .where((c) => c.isNotEmpty)
                .map((c) => c.startsWith('#') ? c.substring(1) : c)
                .length;
          }
          return count;
        }

        // Send-cap: at most six channels per pump tick (batched into one line).
        expect(joinedChannels(), 6);
        // ...and the rest drip out at ~2 channels per second. ROOMSTATE echoes
        // are fed back so the rejoin sweep never pollutes the count.
        for (var step = 0; step < 60; step++) {
          fakeNow = fakeNow.add(const Duration(milliseconds: 500));
          async.elapse(const Duration(milliseconds: 500));
          async.flushMicrotasks();
          for (final line in channel.sent.toList()) {
            if (!line.startsWith('JOIN #')) continue;
            final rest = line.substring('JOIN #'.length);
            for (final ch in rest.split(',')) {
              channel.push('@room-id=1 :tmi.twitch.tv ROOMSTATE #$ch');
            }
          }
        }
        // Every channel must be joined at least once (sweeps may re-send an
        // unconfirmed channel under the fakeAsync clock, so count distinct).
        final joined = <String>{};
        for (final line in channel.sent.where((l) => l.startsWith('JOIN #'))) {
          joined.addAll(
            line
                .substring('JOIN #'.length)
                .split(',')
                .map((c) => c.startsWith('#') ? c.substring(1) : c),
          );
        }
        expect(joined.length, 25);

        service.dispose();
        channel.dispose();
      });
    });

    test('a duplicate join is not queued twice', () {
      fakeAsync((async) {
        final channel = FakeWebSocketChannel();
        final service = _TestService([channel]);
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();

        service.join('abc');
        service.join('abc');
        async.flushMicrotasks();

        final joins = channel.sent.where((l) => l == 'JOIN #abc').toList();
        expect(joins, hasLength(1));

        service.dispose();
        channel.dispose();
      });
    });

    test('JOINs queued before connect are sent once the socket opens', () {
      // Regression: channels are joined before/around connect() (socket still
      // coming up), which pre-loads the queue but cannot flush yet. The
      // dedup guard must not strand them, or the channel is never joined and
      // the read socket stays dead on initial connect.
      fakeAsync((async) {
        final channel = FakeWebSocketChannel();
        final service = _TestService([channel]);
        service.join('awootismm');
        service.join('ermugo2');
        async.flushMicrotasks();
        expect(channel.sent, isEmpty, reason: 'nothing sent before connect');

        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();

        // JOINs are batched into a single line; check the joined channel tokens.
        expect(channel.sent.join('\n'), contains('#awootismm'));
        expect(channel.sent.join('\n'), contains('#ermugo2'));

        service.dispose();
        channel.dispose();
      });
    });
  });

  group('JOIN bypass roles', () {
    test('only bypass roles skip token waits', () async {
      for (final (bypass, expected) in [
        (true, ['a', 'b', 'c']),
        (false, ['a']),
      ]) {
        final limiter = JoinRateLimiter(capacity: 1, batchSize: 2);
        final sent = <List<String>>[];
        limiter.registerHandler(IrcSocketRole.read, (batch) {
          sent.add(batch);
          return true;
        });
        if (bypass) limiter.setBypass(IrcSocketRole.read, true);
        for (final c in ['a', 'b', 'c']) {
          limiter.enqueue(c, IrcSocketRole.read);
        }
        await Future.delayed(Duration.zero);
        expect(
          sent.expand((batch) => batch),
          expected,
          reason: 'bypass $bypass',
        );
        limiter.clear();
      }
    });
  });

  group('shared join rate limiter', () {
    test('the shared bucket paces JOINs across both sockets', () {
      fakeAsync((async) {
        var fakeNow = DateTime(2026, 1, 1);
        final budget = JoinRateLimiter(now: () => fakeNow);
        final writeChannel = FakeWebSocketChannel();
        final readChannel = FakeWebSocketChannel();
        final write = _TestService([writeChannel], joinBudget: budget);
        final read = _TestReadService([readChannel], joinBudget: budget);
        write.connect(username: 'user', accessToken: 'token');
        read.connect(username: 'ruser', accessToken: 'token');
        async.flushMicrotasks();

        // Each socket joins its OWN 12 channels: 24 disjoint units sharing one
        // bucket, so the cap applies to their combined JOINs (not per-socket).
        // Enqueue per socket so same-role units are contiguous (batched).
        for (var i = 0; i < 12; i++) {
          write.join('w$i');
        }
        for (var i = 0; i < 12; i++) {
          read.join('r$i');
        }
        async.flushMicrotasks();

        int totalJoinedChannels() {
          int from(String line) => line.startsWith('JOIN #')
              ? line
                    .substring('JOIN #'.length)
                    .split(',')
                    .where((c) => c.isNotEmpty)
                    .map((c) => c.startsWith('#') ? c.substring(1) : c)
                    .length
              : 0;
          return writeChannel.sent.fold(0, (s, l) => s + from(l)) +
              readChannel.sent.fold(0, (s, l) => s + from(l));
        }

        // First tick sends one batch (6) of the head role; the role switch
        // ends the tick, so read waits for the next one.
        expect(
          totalJoinedChannels(),
          6,
          reason: 'the shared bucket caps both sockets',
        );

        // Echo ROOMSTATE like the real server so sweeps stay quiet.
        void confirmEchoes() {
          for (final line in writeChannel.sent) {
            if (!line.startsWith('JOIN #')) continue;
            for (final ch in line.substring('JOIN #'.length).split(',')) {
              final name = ch.startsWith('#') ? ch.substring(1) : ch;
              writeChannel.push('@room-id=1 :tmi.twitch.tv ROOMSTATE #$name');
            }
          }
          for (final line in readChannel.sent) {
            if (!line.startsWith('JOIN #')) continue;
            for (final ch in line.substring('JOIN #'.length).split(',')) {
              final name = ch.startsWith('#') ? ch.substring(1) : ch;
              readChannel.push('@room-id=1 :tmi.twitch.tv ROOMSTATE #$name');
            }
          }
        }

        // The remaining channels drip out at ~2 per second across both sockets.
        for (var step = 0; step < 30; step++) {
          fakeNow = fakeNow.add(const Duration(milliseconds: 500));
          async.elapse(const Duration(milliseconds: 500));
          async.flushMicrotasks();
          confirmEchoes();
        }
        // A sweep firing mid-step can legitimately re-send a just-dispatched
        // channel whose echo has not been fed back yet; stabilize with extra
        // confirmed rounds before counting.
        for (var step = 0; step < 8; step++) {
          fakeNow = fakeNow.add(const Duration(milliseconds: 500));
          async.elapse(const Duration(milliseconds: 500));
          async.flushMicrotasks();
          confirmEchoes();
        }
        // Sweeps may legitimately re-send a channel whose echo had not been
        // fed back yet; every channel must be joined at least once.
        final joinedWrite = <String>{};
        for (final line in writeChannel.sent.where(
          (l) => l.startsWith('JOIN #'),
        )) {
          joinedWrite.addAll(
            line
                .substring('JOIN #'.length)
                .split(',')
                .map((c) => c.startsWith('#') ? c.substring(1) : c),
          );
        }
        final joinedRead = <String>{};
        for (final line in readChannel.sent.where(
          (l) => l.startsWith('JOIN #'),
        )) {
          joinedRead.addAll(
            line
                .substring('JOIN #'.length)
                .split(',')
                .map((c) => c.startsWith('#') ? c.substring(1) : c),
          );
        }
        expect(joinedWrite.length, 12);
        expect(joinedRead.length, 12);

        write.dispose();
        read.dispose();
        writeChannel.dispose();
        readChannel.dispose();
      });
    });

    test(
      'a unit whose sockets all fail stays queued without consuming tokens',
      () {
        fakeAsync((async) {
          final clock = DateTime(2026, 1, 1);
          var fakeNow = clock;
          final budget = JoinRateLimiter(now: () => fakeNow);
          var attempts = 0;
          budget.registerHandler(IrcSocketRole.write, (_) {
            attempts++;
            return false; // socket down
          });

          budget.enqueue('chan', IrcSocketRole.write);
          async.flushMicrotasks();
          expect(attempts, 1, reason: 'the pump attempted the unit');
          expect(
            budget.availableTokens,
            20,
            reason: 'a failed send must not consume a token',
          );

          // The socket comes back: the SAME unit completes on a later pump.
          budget.registerHandler(IrcSocketRole.write, (_) {
            attempts++;
            return true;
          });
          fakeNow = fakeNow.add(const Duration(milliseconds: 3100));
          async.elapse(const Duration(milliseconds: 3100));
          async.flushMicrotasks();

          expect(attempts, 2);
          expect(budget.availableTokens, closeTo(19, 0.001));
        });
      },
    );
  });

  group('ROOMSTATE rejoin sweep', () {
    test('re-sends unconfirmed JOINs and stops once confirmed', () {
      fakeAsync((async) {
        final channel = FakeWebSocketChannel();
        final service = _TestService([channel]);
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();

        service.join('abc');
        async.flushMicrotasks();
        List<String> joins() =>
            channel.sent.where((l) => l == 'JOIN #abc').toList();
        expect(joins(), hasLength(1));

        // No ROOMSTATE echoed: the sweep re-JOINs after the confirm window.
        async.elapse(const Duration(seconds: 11));
        async.flushMicrotasks();
        expect(joins(), hasLength(2));

        // ROOMSTATE confirms the JOIN: the sweep stops re-sending.
        channel.push('@room-id=1 :tmi.twitch.tv ROOMSTATE #abc');
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 22));
        async.flushMicrotasks();
        expect(
          joins(),
          hasLength(2),
          reason: 'a confirmed channel is never re-sent',
        );

        service.dispose();
        channel.dispose();
      });
    });
  });

  group('JOIN failures', () {
    test('suspended notice emits once and stops all re-JOINs', () {
      fakeAsync((async) {
        final channel = FakeWebSocketChannel(autoPong: true);
        final service = _TestService([channel]);
        final failures = <IrcJoinFailureEvent>[];
        service.onJoinFailed.listen(failures.add);
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();

        service.join('dead');
        async.flushMicrotasks();
        List<String> joins() =>
            channel.sent.where((l) => l == 'JOIN #dead').toList();
        expect(joins(), hasLength(1));

        channel.push(
          '@msg-id=msg_channel_suspended :tmi.twitch.tv NOTICE #dead '
          ':This channel has been suspended or closed.',
        );
        async.flushMicrotasks();
        expect(failures, hasLength(1));
        expect(failures.single.channel, 'dead');
        expect(failures.single.reason, JoinFailureReason.suspended);

        // A repeated refusal must not re-emit...
        channel.push(
          '@msg-id=msg_channel_suspended :tmi.twitch.tv NOTICE #dead '
          ':This channel has been suspended or closed.',
        );
        async.flushMicrotasks();
        expect(
          failures,
          hasLength(1),
          reason: 'one refusal per channel per socket',
        );

        // ...and neither the sweep nor the slow retry re-sends a refused
        // JOIN: every retry would only repeat the notice.
        async.elapse(const Duration(seconds: 200));
        expect(joins(), hasLength(1));

        service.dispose();
        channel.dispose();
      });
    });

    test('unconfirmed JOINs surface after the sweep gives up, then retry', () {
      fakeAsync((async) {
        final channel = FakeWebSocketChannel(autoPong: true);
        final service = _TestService([channel]);
        final failures = <IrcJoinFailureEvent>[];
        service.onJoinFailed.listen(failures.add);
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();

        service.join('ghost');
        async.flushMicrotasks();
        List<String> joins() =>
            channel.sent.where((l) => l == 'JOIN #ghost').toList();

        // Fast sweep: 4 re-JOIN rounds (t=10s..40s), no failure yet.
        async.elapse(const Duration(seconds: 45));
        expect(joins(), hasLength(5));
        expect(failures, isEmpty, reason: 'still inside the fast sweep');

        // Round 5 (t=50s) gives up and reports instead of going silent.
        async.elapse(const Duration(seconds: 6));
        expect(failures, hasLength(1));
        expect(failures.single.channel, 'ghost');
        expect(failures.single.reason, JoinFailureReason.noResponse);

        // The slow retry probes through the rate-limited JOIN queue (first
        // tick t=110s), five attempts in total.
        async.elapse(const Duration(seconds: 60)); // t=111
        expect(joins(), hasLength(6));

        async.elapse(const Duration(seconds: 299)); // t=410: cap tick
        expect(joins(), hasLength(10));
        expect(failures, hasLength(1), reason: 'the failure is reported once');

        // Capped out: goes silent until a fresh socket restarts the cycle.
        async.elapse(const Duration(minutes: 10));
        expect(joins(), hasLength(10));

        service.dispose();
        channel.dispose();
      });
    });

    test('slow retry stops early once ROOMSTATE confirms', () {
      fakeAsync((async) {
        final channel = FakeWebSocketChannel(autoPong: true);
        final service = _TestService([channel]);
        service.onJoinFailed.listen((_) {});
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();

        service.join('ghost');
        async.flushMicrotasks();
        List<String> joins() =>
            channel.sent.where((l) => l == 'JOIN #ghost').toList();

        // Exhaust the fast sweep (failure at t=50s), first slow retry at
        // t=110s.
        async.elapse(const Duration(seconds: 111));
        expect(joins(), hasLength(6));

        // Confirmation ends the probing early.
        channel.push('@room-id=1 :tmi.twitch.tv ROOMSTATE #ghost');
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 20));
        expect(
          joins(),
          hasLength(6),
          reason: 'a confirmed channel is never retried',
        );

        service.dispose();
        channel.dispose();
      });
    });

    test('an unconfirmed JOIN times out once while retries continue', () {
      fakeAsync((async) {
        final channel = FakeWebSocketChannel(autoPong: true);
        final service = _TestService([channel]);
        final timedOut = <String>[];
        service.onJoinTimedOut.listen(timedOut.add);
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();

        service.join('ghost');
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 9));
        expect(timedOut, isEmpty, reason: 'still inside the join timeout');

        async.elapse(const Duration(seconds: 2));
        expect(timedOut, ['ghost']);

        // Sweep re-JOINs and slow retries must not re-report.
        async.elapse(const Duration(minutes: 8));
        expect(timedOut, ['ghost'], reason: 'one report per channel');
        expect(
          channel.sent.where((l) => l == 'JOIN #ghost').length,
          greaterThan(1),
          reason: 'retries continue after the timeout',
        );

        service.dispose();
        channel.dispose();
      });
    });

    test('a ROOMSTATE or PART before the timeout cancels its timer', () {
      fakeAsync((async) {
        final channel = FakeWebSocketChannel(autoPong: true);
        final service = _TestService([channel]);
        final timedOut = <String>[];
        service.onJoinTimedOut.listen(timedOut.add);
        service.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();

        service.join('ok');
        service.join('gone');
        async.flushMicrotasks();
        channel.push('@room-id=1 :tmi.twitch.tv ROOMSTATE #ok');
        async.flushMicrotasks();
        service.part('gone');
        async.elapse(const Duration(seconds: 15));
        expect(
          timedOut,
          isEmpty,
          reason: 'confirmed and parted never time out',
        );

        service.join('late');
        async.flushMicrotasks();
        service.dispose();
        async.elapse(const Duration(seconds: 15));
        expect(timedOut, isEmpty, reason: 'dispose cancels the pending timer');
        channel.dispose();
      });
    });
  });

  group('connectivity accelerator', () {
    test(
      'coming back online wakes the backoff early while an offline blip never stops the retry loop',
      () {
        fakeAsync((async) {
          final conn = ConnectivityService();
          conn.debugSetResults(const [ConnectivityResult.none]);
          final times = <Duration>[];
          final service = _TestService(
            [FakeWebSocketChannel(failReady: true)],
            connectivityService: conn,
            onOpen: () => times.add(async.elapsed),
          );
          service.connect(username: 'user', accessToken: 'token');
          async.flushMicrotasks();
          expect(times, hasLength(1));
          async.elapse(const Duration(milliseconds: 200));
          expect(times, hasLength(1));
          conn.debugSetResults(const [ConnectivityResult.wifi]);
          async.flushMicrotasks();
          expect(times, hasLength(2));
          expect(
            times[1],
            lessThan(const Duration(milliseconds: 900)),
            reason: 'the backoff wait must be shortened, not run out',
          );
          conn.debugSetResults(const [ConnectivityResult.none]);
          async.elapse(const Duration(seconds: 30));
          expect(times.length, greaterThanOrEqualTo(4));
          service.dispose();
          conn.dispose();
        });
      },
    );
  });

  late IrcReadService service;
  late IrcChatDecoder decoder;

  setUp(() {
    service = IrcReadService();
    decoder = IrcChatDecoder(service.onIrcMessage);
  });

  tearDown(() {
    decoder.dispose();
    service.dispose();
  });

  Future<void> flush() => Future<void>.delayed(Duration.zero);

  test('a command with an empty first param is ignored', () {
    expect(
      () => service.handleLine(':tmi.twitch.tv CLEARMSG  :x'),
      returnsNormally,
    );
    expect(
      () => service.handleLine(':tmi.twitch.tv PRIVMSG  :x'),
      returnsNormally,
    );
  });

  group('moderation lines', () {
    test('CLEARMSG emits a delete event and tolerates missing tags', () async {
      final events = <IrcMessageDeletedEvent>[];
      decoder.onMessageDeleted.listen(events.add);

      service.handleLine(
        '@login=forsen;target-msg-id=abc-123 :tmi.twitch.tv CLEARMSG #xqc :bad message',
      );
      // No target-msg-id: ignored.
      service.handleLine(
        '@login=forsen :tmi.twitch.tv CLEARMSG #xqc :bad message',
      );
      // No login: the user defaults to unknown.
      service.handleLine(
        '@target-msg-id=xyz :tmi.twitch.tv CLEARMSG #xqc :deleted',
      );
      await flush();

      expect(events, hasLength(2));
      expect(events[0].channel, 'xqc');
      expect(events[0].messageId, 'abc-123');
      expect(events[0].user, 'forsen');
      expect(events[0].deletedMessageText, 'bad message');
      expect(events[1].user, 'unknown');
    });

    test('CLEARCHAT splits bans, timeouts and full clears', () async {
      final bans = <IrcBanEvent>[];
      final clears = <IrcChannelClearEvent>[];
      decoder.onBan.listen(bans.add);
      decoder.onChannelClear.listen(clears.add);

      service.handleLine(':tmi.twitch.tv CLEARCHAT #xqc :forsen');
      service.handleLine(
        '@ban-duration=300;target-user-id=12345 :tmi.twitch.tv CLEARCHAT #xqc :forsen',
      );
      service.handleLine(':tmi.twitch.tv CLEARCHAT #xqc');
      await flush();

      expect(bans, hasLength(2));
      expect(
        (bans[0].user, bans[0].isTimeout, bans[0].duration),
        ('forsen', false, null),
      );
      expect(
        (bans[1].user, bans[1].isTimeout, bans[1].duration),
        ('forsen', true, 300),
      );
      expect(clears.single.channel, 'xqc');
    });
  });

  group('USERSTATE / GLOBALUSERSTATE', () {
    test('report the mod role, never chat messages', () async {
      final roles = <(String, bool)>[];
      var messageCount = 0;
      decoder.onSelfModerator.listen(roles.add);
      decoder.onMessage.listen((_) => messageCount++);

      service.handleLine(
        '@badges=moderator/1;mod=1 :tmi.twitch.tv USERSTATE #xqc',
      );
      service.handleLine('@badges=;mod=0 :tmi.twitch.tv USERSTATE #xqc');
      service.handleLine(
        '@badges=broadcaster/1;mod=0 :tmi.twitch.tv USERSTATE #me',
      );
      // GLOBALUSERSTATE carries no channel, so no role change.
      service.handleLine('@badges=;mod=0 :tmi.twitch.tv GLOBALUSERSTATE');
      await flush();

      expect(roles, [('xqc', true), ('xqc', false), ('me', true)]);
      expect(messageCount, 0);
    });

    test('report the sent message id and client nonce', () async {
      final states = <(String, String?, String?)>[];
      decoder.onUserState.listen(states.add);

      service.handleLine(
        '@badges=;client-nonce=abc123;id=def-456;mod=0 '
        ':tmi.twitch.tv USERSTATE #xqc',
      );
      service.handleLine(
        '@badges=;client-nonce=zzz :tmi.twitch.tv GLOBALUSERSTATE',
      );
      await flush();

      expect(states, [('xqc', 'def-456', 'abc123')]);
    });
  });

  group('USERNOTICE / NOTICE', () {
    test('USERNOTICE routes to onUserNotice, NOTICE to onNotice', () async {
      final notices = <IrcNoticeEvent>[];
      final userNotices = <UserNoticeEvent>[];
      decoder.onNotice.listen(notices.add);
      decoder.onUserNotice.listen(userNotices.add);

      service.handleLine(
        '@msg-id=announcement;msg-param-color=GREEN;login=mm2pl;'
        'display-name=Mm2PL;emotes=emotesv2_123:0-7;system-msg=;'
        ':tmi.twitch.tv USERNOTICE #xqc :PogChamp test',
      );
      await flush();
      expect(notices, isEmpty);
      expect(userNotices.single.msgId, 'announcement');
      expect(userNotices.single.text, 'PogChamp test');
      expect(userNotices.single.announcementColor, 'GREEN');
      expect(userNotices.single.emotePositions!.single.emoteCode, 'PogChamp');

      service.handleLine(
        '@msg-id=slow_on :tmi.twitch.tv NOTICE #xqc :This room is now in slow mode.',
      );
      await flush();
      expect(notices.single.msgId, 'slow_on');
      expect(userNotices, hasLength(1));
    });
  });

  late EventSubService esService;

  setUp(() {
    esService = EventSubService();
  });

  tearDown(() {
    esService.dispose();
  });

  group('EventSub session lifecycle', () {
    test('welcome sets the session, disconnect clears it', () {
      final statuses = <EventSubStatus>[];
      esService.onStatus.listen(statuses.add);
      esService.handleRawMessage(_welcome(id: 'a'));
      expect(esService.sessionId, 'a');
      expect(statuses, contains(EventSubStatus.connected));
      esService.handleRawMessage(_welcome(id: 'b'));
      expect(esService.sessionId, 'b');
      esService.disconnect();
      expect(esService.sessionId, isNull);
      esService.handleRawMessage(_welcome(id: 'c'));
      expect(esService.sessionId, 'c');
    });

    test(
      'waitForSession completes on welcome or returns the current',
      () async {
        final future = esService.waitForSession();
        esService.handleRawMessage(_welcome(id: 'sess-completer'));
        expect(await future, 'sess-completer');
        expect(await esService.waitForSession(), 'sess-completer');
      },
    );

    test('isStale follows the injected clock', () {
      fakeAsync((async) {
        var now = DateTime(2026, 1, 1);
        final service = _TestEventSub([
          FakeWebSocketChannel(),
        ], clock: () => now);
        service.connect();
        async.flushMicrotasks();
        service.handleRawMessage(_welcome(id: 'stale-check'));
        expect(service.isStale, isFalse);
        now = now.add(const Duration(seconds: 30));
        expect(service.isStale, isTrue);
        service.dispose();
        async.flushTimers();
      });
    });
  });

  late _TestSevenTv client;
  late List<SevenTvEmoteUpdateEvent> emoteEvents;
  late List<SevenTvUserUpdate> userEvents;
  late List<SevenTvEventStatus> statusEvents;

  setUp(() {
    client = _TestSevenTv();
    emoteEvents = [];
    userEvents = [];
    statusEvents = [];
    client.onEmoteSetUpdate.listen((e) => emoteEvents.add(e));
    client.onUserUpdate.listen((e) => userEvents.add(e));
    client.onStatus.listen((e) => statusEvents.add(e));
  });

  tearDown(() {
    client.dispose();
  });

  group('7TV event client', () {
    test('subscribes send once, before or after Hello', () async {
      client.subscribeEmoteSet('set1');
      client.subscribeEmoteSet('set1');
      client.subscribeTwitchChannel('123');
      client.subscribeTwitchChannel('123');
      expect(emoteEvents, isEmpty);
      await client.connect();
      expect(client.channels, hasLength(1));
      client.handleRawMessage(_hello());
      expect(statusEvents, [SevenTvEventStatus.connected]);
      // One emote-set frame plus four channel frames.
      expect(client.subscriptionSends, 5);

      client.subscribeEmoteSet('set1');
      client.subscribeUser('user1');
      client.subscribeUser('user1');
      expect(client.subscriptionSends, 6);

      // Unsubscribe and resubscribe each send a frame.
      client.unsubscribeEmoteSet('set1');
      client.subscribeEmoteSet('set1');
      expect(client.subscriptionSends, 8);
    });

    test('emote_set.update parses added, removed and renamed emotes', () {
      client.handleRawMessage(_hello());
      client.handleRawMessage(
        _emoteSetUpdate(
          emoteSetId: 'set123',
          pushed: [
            {
              'value': {'id': 'a1', 'name': 'Emote1'},
            },
            {
              'value': {'id': 'a2', 'name': 'Emote2'},
            },
          ],
          pulled: [
            {
              'old_value': {'id': 'r1', 'name': 'Removed1'},
            },
          ],
          updated: [
            {
              'value': {
                'id': 'u1',
                'name': 'RenamedNew',
                'data': {'name': 'BaseName'},
              },
              'old_value': {'id': 'u1', 'name': 'RenamedOld'},
            },
          ],
          actor: 'mod',
        ),
      );
      // A body-less update still emits an empty event.
      client.handleRawMessage({
        'op': 0,
        'd': {'type': 'emote_set.update', 'id': 'set9'},
      });

      expect(emoteEvents, hasLength(2));
      final event = emoteEvents[0];
      expect(event.emoteSetId, 'set123');
      expect(event.added.map((e) => (e.id, e.name)), [
        ('a1', 'Emote1'),
        ('a2', 'Emote2'),
      ]);
      expect(event.removed.single.id, 'r1');
      expect(event.renamed.single.newName, 'RenamedNew');
      expect(event.renamed.single.oldName, 'RenamedOld');
      expect(event.renamed.single.baseName, 'BaseName');
      expect(event.actor, 'mod');
      expect(emoteEvents[1].added, isEmpty);
      expect(emoteEvents[1].actor, isNull);
    });

    test('user.update reports emote set switches only', () {
      client.handleRawMessage(_hello());
      client.handleRawMessage(
        _userUpdate(
          userId: 'user123',
          newEmoteSetId: 'newset',
          oldEmoteSetId: 'oldset',
          actor: 'streamer',
        ),
      );
      client.handleRawMessage(
        _userUpdate(userId: 'u2', newEmoteSetId: 'a', oldEmoteSetId: 'b'),
      );
      for (final changes in [
        [
          {'key': 'other_field', 'value': 'foo', 'old_value': 'bar'},
        ],
        [
          {
            'key': 'connections',
            'nested': true,
            'value': [
              {'key': 'emote_set_id', 'value': '', 'old_value': 'old'},
            ],
          },
        ],
      ]) {
        client.handleRawMessage({
          'op': 0,
          'd': {
            'type': 'user.update',
            'body': {'id': 'userx', 'updated': changes},
          },
        });
      }

      expect(userEvents, hasLength(2));
      expect(userEvents[0].userId, 'user123');
      expect(userEvents[0].newEmoteSetId, 'newset');
      expect(userEvents[0].oldEmoteSetId, 'oldset');
      expect(userEvents[0].actor, 'streamer');
      expect(userEvents[1].actor, isNull);
    });

    test('non-dispatch ops emit nothing', () {
      client.handleRawMessage(_hello());
      statusEvents.clear();
      for (final op in [2, 4, 5, 7, 99]) {
        client.handleRawMessage({'op': op, 'd': {}});
      }
      expect(emoteEvents, isEmpty);
      expect(userEvents, isEmpty);
      expect(statusEvents, isEmpty);
    });

    // Shipped bug: connect() zeroed the counter, so EventSub retried every
    // second forever instead of backing off.
    test('EventSub reconnect counter survives failed connect attempts', () {
      fakeAsync((async) {
        final c = EventSubService();
        c.connect();
        async.elapse(const Duration(seconds: 11));
        expect(c.reconnectAttempt, 1);
        async.elapse(const Duration(seconds: 12));
        expect(c.reconnectAttempt, greaterThan(1), reason: 'connect() reset');
        c.dispose();
      });
    });

    // Shipped bug: a socket that died while offline kept its dead channel,
    // and the back-online listener only dialed with no channel, so nothing
    // reconnected until the 30s watchdog.
    test(
      'EventSub reconnects when the network returns after an offline drop',
      () {
        fakeAsync((async) {
          final conn = ConnectivityService();
          conn.debugSetResults(const [ConnectivityResult.wifi]);
          final first = FakeWebSocketChannel();
          final c = _TestEventSub([
            first,
            FakeWebSocketChannel(failReady: true),
            FakeWebSocketChannel(),
          ], connectivityService: conn);
          c.connect();
          async.flushMicrotasks();
          expect(c.isConnected, isTrue);

          conn.debugSetResults(const [ConnectivityResult.none]);
          first.failNow();
          async.flushMicrotasks();
          expect(c.isConnected, isFalse, reason: 'the dead socket is dropped');

          async.elapse(const Duration(milliseconds: 1500));
          expect(c.opened, 2, reason: 'offline retries keep going');
          conn.debugSetResults(const [ConnectivityResult.wifi]);
          async.flushMicrotasks();
          expect(c.opened, 3, reason: 'back online dials at once');
          expect(c.isConnected, isTrue);
          c.dispose();
          conn.dispose();
        });
      },
    );

    test('events after dispose are ignored', () {
      client.handleRawMessage(_hello());
      client.dispose();
      expect(
        () => client.handleRawMessage(
          _emoteSetUpdate(
            emoteSetId: 's2',
            pushed: [
              {
                'value': {'id': 'e1', 'name': 'Test'},
              },
            ],
          ),
        ),
        returnsNormally,
      );
      expect(emoteEvents, isEmpty);
    });
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  test('truncate trims to maxMessages and no-ops under the limit', () {
    for (final (count, expected) in [(25, 10), (5, 5)]) {
      final msgs = <String, List<TwitchMessage>>{
        'test': List.generate(count, (i) => _msg('m$i', 'msg $i')),
      };
      final conn = _makeConn(channelMessages: msgs, maxMessages: 10);
      conn.chat.channelFor('test')!.truncate(10);
      expect(conn.chat.channelFor('test')!.messages.length, expected);
    }
  });

  test('multi-level threads survive while their leaf is within the limit', () {
    for (final (fillers, keepParent) in [(8, true), (10, false)]) {
      final msgs = <String, List<TwitchMessage>>{
        'test': [
          ...List.generate(fillers, (i) => _msg('f$i', 'filler $i')),
          _msg('grand', 'leaf', replyToParentId: 'child'),
          _msg('child', 'mid', replyToParentId: 'parent'),
          _msg('parent', 'root'),
        ],
      };
      final conn = _makeConn(channelMessages: msgs, maxMessages: 10);
      conn.chat.channelFor('test')!.truncate(10);
      final ids = conn.chat
          .channelFor('test')!
          .messages
          .items
          .map((m) => m.messageId)
          .toSet();
      for (final id in ['parent', 'child', 'grand']) {
        expect(ids.contains(id), keepParent, reason: '$id at $fillers fillers');
      }
    }
  });

  test(
    'handles multiple independent threads with one inside and one outside the limit',
    () {
      for (final (fillers, keepB) in [(6, true), (8, false)]) {
        final msgs = <String, List<TwitchMessage>>{
          'test': [
            ...List.generate(fillers, (i) => _msg('f$i', 'filler $i')),
            _msg('aChild', 'reply', replyToParentId: 'aParent'),
            _msg('aParent', 'root A'),
            _msg('bChild', 'reply', replyToParentId: 'bParent'),
            _msg('bParent', 'root B'),
          ],
        };
        final conn = _makeConn(channelMessages: msgs, maxMessages: 10);
        conn.chat.channelFor('test')!.truncate(10);
        final ids = conn.chat
            .channelFor('test')!
            .messages
            .items
            .map((m) => m.messageId)
            .toSet();
        expect(ids.contains('aParent'), isTrue, reason: 'thread A stays');
        expect(ids.contains('bParent'), keepB, reason: 'thread B keeps $keepB');
      }
    },
  );

  group('thread stress', () {
    test('deeply nested chain pins 20 newest members', () {
      // 200-message reply chain (r199 → r198 → ... → r0) plus 50 fillers.
      // The active chain pins its 20 newest members; older members spend the
      // budget newest-first. Total: 20 pinned + 100 budget.
      const limit = 100;
      const chainLen = 200;
      const fillerCount = 50;
      final msgs = <String, List<TwitchMessage>>{
        'test': [
          for (var i = chainLen - 1; i >= 0; i--)
            _msg(
              'r$i',
              'reply $i',
              replyToParentId: i > 0 ? 'r${i - 1}' : null,
            ),
          for (var i = 0; i < fillerCount; i++) _msg('f$i', 'filler $i'),
        ],
      };
      final conn = _makeConn(channelMessages: msgs, maxMessages: limit);
      conn.chat.channelFor('test')!.truncate(limit);

      final remaining = conn.chat.channelFor('test')!.messages.items;
      expect(remaining.length, 20 + limit);

      bool present(String id) => remaining.any((m) => m.messageId == id);
      // Pinned: 20 newest chain members.
      for (var i = 180; i < chainLen; i++) {
        expect(present('r$i'), true, reason: 'pinned chain message r$i');
      }
      // Budget: next 100 newest.
      for (var i = 80; i < 180; i++) {
        expect(present('r$i'), true, reason: 'budget chain message r$i');
      }
      // Older chain members and fillers fall off.
      expect(present('r79'), false);
      expect(present('r0'), false);
      expect(present('f0'), false);
    });

    test('system messages share the chat quota', () {
      // 100 system + 100 non-thread + 1 thread (3 msgs) with leaf visible.
      // System markers share the maxMessages budget with chat; only
      // thread-pinned rows stay exempt. System rows are oldest here, so
      // they age out first. Total: 100 non-thread + 3 thread.
      const limit = 100;
      final msgs = <String, List<TwitchMessage>>{
        'test': [
          _msg('leaf', 'leaf', replyToParentId: 'mid'),
          _msg('mid', 'mid', replyToParentId: 'root'),
          _msg('root', 'root'),
          for (var i = 0; i < limit; i++) _msg('f$i', 'filler $i'),
          for (var i = 0; i < limit; i++)
            TwitchMessage(
              login: '',
              text: 'sys $i',
              messageId: 's$i',
              channel: 'test',
              isSystem: true,
            ),
        ],
      };
      final conn = _makeConn(channelMessages: msgs, maxMessages: limit);
      conn.chat.channelFor('test')!.truncate(limit);

      final remaining = conn.chat.channelFor('test')!.messages.items;
      // Thread (3, exempt) + budget (limit, newest-first); oldest system
      // rows fall off first under the shared quota.
      expect(remaining.length, 3 + limit);

      // Thread preserved
      expect(remaining.any((m) => m.messageId == 'root'), true);
      expect(remaining.any((m) => m.messageId == 'mid'), true);
      expect(remaining.any((m) => m.messageId == 'leaf'), true);
    });
  });

  group('thread store', () {
    test('orphan reply indexes without root and adopts a late root', () {
      final child = _taggedMsg('c1', 'child', rootId: 'r1');
      final msgs = <String, List<TwitchMessage>>{
        'test': [child],
      };
      final conn = _makeConn(channelMessages: msgs, maxMessages: 10);
      final testChannel = conn.chat.channelFor('test')!;
      testChannel.threads.index([child], lookupRoot: testChannel.messages.byId);

      var thread = testChannel.threads.threadFor('r1')!;
      expect(thread.map((m) => m.messageId), ['c1']);

      // The root shows up later (late history batch, slow fetch) and must
      // link into the waiting entry.
      final root = _msg('r1', 'root');
      testChannel.threads.index([root], lookupRoot: testChannel.messages.byId);
      thread = testChannel.threads.threadFor('r1')!;
      expect(thread.map((m) => m.messageId), ['r1', 'c1']);
    });

    test('live ingestion indexes threads through the message pipeline', () {
      final msgs = <String, List<TwitchMessage>>{'test': <TwitchMessage>[]};
      final conn = _makeConn(channelMessages: msgs, maxMessages: 100);
      conn.onMessage(_msg('r1', 'root'));
      conn.onMessage(_taggedMsg('c1', 'child', rootId: 'r1'));

      expect(
        conn.chat
            .channelFor('test')!
            .threads
            .threadFor('r1')!
            .map((m) => m.messageId),
        ['r1', 'c1'],
      );

      // Double delivery stays idempotent.
      final testChannel = conn.chat.channelFor('test')!;
      testChannel.threads.index([
        _msg('r1', 'root'),
        _taggedMsg('c1', 'child', rootId: 'r1'),
      ], lookupRoot: testChannel.messages.byId);
      expect(
        conn.chat
            .channelFor('test')!
            .threads
            .threadFor('r1')!
            .map((m) => m.messageId),
        ['r1', 'c1'],
      );
    });

    test('decay drops evicted replies but keeps the pinned root openable', () {
      final root = _msg('r1', 'root');
      final c1 = _taggedMsg('c1', 'child 1', rootId: 'r1');
      final c2 = _taggedMsg('c2', 'child 2', rootId: 'r1');
      final msgs = <String, List<TwitchMessage>>{
        'test': [root, c1, c2],
      };
      final conn = _makeConn(channelMessages: msgs, maxMessages: 10);
      final testChannel = conn.chat.channelFor('test')!;
      testChannel.threads.index([
        root,
        c1,
        c2,
      ], lookupRoot: testChannel.messages.byId);

      // Everything (root included) gets evicted from the chat buffer.
      testChannel.threads.decay([c1, c2, root]);

      final thread = testChannel.threads.threadFor('r1')!;
      expect(thread.map((m) => m.messageId), [
        'r1',
      ], reason: 'replies decay out; pinned root keeps the thread viewable');
    });

    test('per-channel entry count stays under the LRU cap', () {
      final msgs = <String, List<TwitchMessage>>{'test': <TwitchMessage>[]};
      final conn = _makeConn(channelMessages: msgs, maxMessages: 10);
      final testChannel = conn.chat.channelFor('test')!;
      for (var t = 0; t < 80; t++) {
        testChannel.threads.index([
          _msg('r$t', 'root $t'),
          _taggedMsg('c$t', 'child $t', rootId: 'r$t'),
        ], lookupRoot: testChannel.messages.byId);
      }

      // 80 threads were created; only the newest 64 remain touchable. The
      // exact cap is an implementation detail - assert the bound holds.
      var remainingThreads = 0;
      for (var t = 0; t < 80; t++) {
        if (testChannel.threads.threadFor('r$t') != null) remainingThreads++;
      }
      expect(remainingThreads, lessThanOrEqualTo(64));
      expect(testChannel.threads.threadFor('r79'), isNotNull);
      expect(testChannel.threads.threadFor('r0'), isNull);
    });
  });

  group('truncate slack', () {
    test('live messages trim to the cap only once past the slack', () {
      final conn = _makeConn(
        channelMessages: <String, List<TwitchMessage>>{
          'test': List.generate(11, (i) => _msg('m${10 - i}', 'msg ${10 - i}')),
        },
        maxMessages: 10,
      );
      final messages = conn.chat.channelFor('test')!.messages;
      conn.chat.channelFor('test')!.truncate(10);
      expect(messages.length, 10);

      // Cap 10 gives slack 2: the buffer may hold 12 before a trim runs.
      conn.onMessage(_msg('b1', 'burst 1'));
      conn.onMessage(_msg('b2', 'burst 2'));
      expect(
        messages.length,
        12,
        reason: 'inside the slack, live messages do not trim per message',
      );
      expect(messages.chatRows.length, 10, reason: 'chat never shows past cap');

      conn.onMessage(_msg('b3', 'burst 3'));
      expect(messages.length, 10, reason: 'past the slack, trim back to cap');
    });
  });

  group('own message tags', () {
    ChatConnectionManager connWith(Map<String, String> tags, String text) {
      final conn = _makeConn(
        channelMessages: <String, List<TwitchMessage>>{'test': []},
        maxMessages: 100,
      );
      conn.onOwnIrcMessage(
        IrcMessage(
          tags: tags,
          prefix: 'testuser!testuser@testuser.tmi.twitch.tv',
          command: 'PRIVMSG',
          params: ['#test'],
          trailing: text,
        ),
      );
      return conn;
    }

    TwitchMessage first(ChatConnectionManager c) =>
        c.chat.channelFor('test')!.messages.items.first;

    test('badges parse from the tag, absent tag leaves them null', () {
      final withBadges = first(
        connWith({
          'badges': 'broadcaster/1,subscriber/12',
          'display-name': 'TestUser',
          'id': 'msg1',
        }, 'hello'),
      );
      expect(withBadges.badges!.map((b) => b.setId), [
        'broadcaster',
        'subscriber',
      ]);
      expect(first(connWith({'id': 'msg2'}, 'hello')).badges, isNull);
    });

    test('/me strips the ACTION wrapper and realigns emote positions', () {
      final plain = first(connWith({'id': 'me1'}, '\x01ACTION waves\x01'));
      expect(plain.text, 'waves');
      expect(plain.isAction, isTrue);

      final withEmote = first(
        connWith({
          'id': 'me2',
          'emotes': '123:0-7',
        }, '\x01ACTION PogChamp hi\x01'),
      );
      expect(withEmote.text, 'PogChamp hi');
      final pos = withEmote.emotePositions!.single;
      expect((pos.emoteCode, pos.startIndex, pos.endIndex), ('PogChamp', 0, 8));
    });

    test('cheers carry bits and the purple accent, plain lines do not', () {
      final cheer = first(
        connWith({
          'badges': 'bits/1000',
          'bits': '100',
          'id': 'msg-cheer',
        }, 'Cheer100 take my bits'),
      );
      expect(cheer.bitsAmount, 100);
      expect(cheer.systemAccent, const Color(0xFF7C47D1));
      expect(cheer.text, 'Cheer100 take my bits');

      final plain = first(connWith({'id': 'msg-plain'}, 'hello'));
      expect(plain.bitsAmount, isNull);
      expect(plain.systemAccent, isNull);
    });
  });

  group('account switch', () {
    var helixChatSends = 0;
    setUp(() {
      FlutterSecureStorage.setMockInitialValues({});
      helixChatSends = 0;
    });

    // Hermetic Helix stubs: /validate echoes the token's owner, chat sends
    // succeed, user lookups resolve.
    http.Response stub(http.Request request) {
      final url = request.url.toString();
      if (url.contains('oauth2/validate')) {
        final isBob = request.headers['Authorization'] == 'Bearer token_b';
        return http.Response(
          isBob
              ? '{"login":"bob","user_id":"222","expires_in":60}'
              : '{"login":"alice","user_id":"111","expires_in":60}',
          200,
        );
      }
      if (url.contains('/helix/chat/messages')) {
        helixChatSends++;
        return http.Response(
          '{"data":[{"is_sent":true,"message_id":"mid-1"}]}',
          200,
        );
      }
      if (url.contains('/helix/users')) {
        return http.Response(
          '{"data":[{"id":"999","login":"test","display_name":"Test"}]}',
          200,
        );
      }
      return http.Response('{}', 200);
    }

    test('an expired token discards a successful identity lookup', () {
      fakeAsync((async) {
        final userResponse = Completer<http.Response>();
        final auth = TwitchAuth()..accessToken = 'token_a';
        final chat = Chat();
        final irc = _TestIrc();
        final conn = _makeReconnectConn(
          eventSub: _NoopEventSub(),
          irc: irc,
          auth: auth,
          chat: chat,
          onReconnected: () {},
          client: MockClient((request) async {
            if (request.url.path == '/helix/users') return userResponse.future;
            return http.Response(
              '{"login":"alice","user_id":"111","expires_in":3600,"scopes":[]}',
              200,
            );
          }),
        );
        conn.connect();
        async.flushMicrotasks();

        auth.markActiveExpired();
        userResponse.complete(
          http.Response('{"data":[{"id":"111","login":"alice"}]}', 200),
        );
        async.flushMicrotasks();

        expect(auth.login, isNull);
        expect(auth.userId, isNull);
        expect(conn.config.session.login, isNull);
        expect(irc.connectCalls, 1, reason: 'expired auth falls back once');
        expect(
          irc.token,
          'anonymous',
          reason: 'the dead token is never dialed',
        );

        conn.dispose();
        irc.dispose();
        chat.dispose();
      });
    });

    test('hourly validation ignores a concurrent Helix 401', () {
      fakeAsync((async) {
        var validations = 0;
        final pending = <Completer<http.Response>>[];
        final valid = jsonEncode({
          'login': 'alice',
          'user_id': '111',
          'expires_in': 3600,
          'scopes': TwitchOAuth.requiredScopes,
        });
        final auth = TwitchAuth()
          ..setCredentials(accessToken: 'token_a')
          ..setUser('alice', '111');
        final chat = Chat();
        final irc = _TestIrc();
        final conn = _makeReconnectConn(
          eventSub: _NoopEventSub(),
          irc: irc,
          auth: auth,
          chat: chat,
          currentUserLogin: 'alice',
          onReconnected: () {},
          client: MockClient((request) async {
            if (request.url.host == 'id.twitch.tv') {
              validations++;
              if (validations == 1) return http.Response(valid, 200);
              final response = Completer<http.Response>();
              pending.add(response);
              return response.future;
            }
            return http.Response(
              '{"message":"Unauthorized","status":401}',
              401,
            );
          }),
        );
        conn.connect();
        async.flushMicrotasks();
        expect(auth.isActiveExpired, isFalse);

        async.elapse(const Duration(hours: 1));
        async.flushMicrotasks();
        expect(pending, hasLength(1));

        final api = conn.config.services.twitchApi;
        unawaited(api.getUserLoginsByIds(auth, ['9']));
        async.flushMicrotasks();
        expect(api.lastErrorStatus, 401);

        pending.single.complete(http.Response(valid, 200));
        async.flushMicrotasks();

        expect(auth.isActiveExpired, isFalse);
        expect(conn.config.session.login, 'alice');

        conn.dispose();
        irc.dispose();
        chat.dispose();
      });
    });

    test('switch drops old joins and per-account state, and takes the full '
        'connect edge under the new identity', () async {
      final irc = _RecordingIrc();
      final auth = TwitchAuth();
      auth.setCredentials(accessToken: 'token_a');
      auth.setUser('alice', '111');
      auth.setCredentials(accessToken: 'token_b');
      auth.setUser('bob', '222');
      await auth.switchTo('alice');

      var reconnects = 0;
      final system = <SystemLine>[];
      final chat = Chat();
      chat.ensure('test');
      chat.channelFor('test')?.info.setBroadcasterId('999');
      final readConn = _NoopIrcRead();
      final conn = _makeReconnectConn(
        eventSub: _NoopEventSub(),
        irc: irc,
        ircRead: readConn,
        onReconnected: () => reconnects++,
        onConnStatus: (c, s) => system.add(s),
        currentUserLogin: 'alice',
        auth: auth,
        chat: chat,
        client: http_testing.MockClient((request) async => stub(request)),
      );
      await conn.connect();

      // First connect edge: no backfill, one Connected line. "Connected"
      // waits for BOTH sockets' JOIN confirmations now.
      irc.emitConnected();
      irc.handleLine('@room-id=1 :tmi.twitch.tv ROOMSTATE #test');
      readConn.confirmJoin('test');
      await Future<void>.delayed(Duration.zero);
      expect(reconnects, 0);
      expect(system.where((s) => s == SystemLine.connected), hasLength(1));

      // Alice's session state accrues.
      irc.handleLine('@room-id=1 :tmi.twitch.tv ROOMSTATE #test');
      await Future<void>.delayed(Duration.zero);
      conn.readDecoder.selfBadges['test'] = {'moderator'};
      conn.sender.seedWireText('test', 'seed');
      await conn.doSendMessage('hi', 'test');
      expect(irc.sent.single.$1, 'alice', reason: 'baseline send as alice');

      // Switch to bob the way HomeScreen drives it.
      conn.config.session.clear();
      conn.chat.clearAccountScopedState();
      await auth.switchTo('bob');
      await conn.connect();

      expect(irc.username, 'bob');
      expect(
        conn.readDecoder.selfBadges,
        isEmpty,
        reason: "alice's badges must not bypass bob's slow mode",
      );
      expect(conn.sender.hasWireText, isFalse);

      // The new socket is up but #test is not re-joined yet. The write socket
      // never JOINs, so a send rides it directly as bob (no Helix, no JOIN).
      irc.emitConnected();
      await Future<void>.delayed(Duration.zero);
      await conn.doSendMessage('hello', 'test');
      expect(irc.sent, hasLength(2), reason: 'send rides the write IRC socket');
      expect(irc.sent.last.$1, 'bob');
      expect(helixChatSends, 0, reason: 'chat send must never use Helix');

      // The deliberate swap still takes the full connect edge: backfill +
      // a fresh Connected line once bob's JOIN confirms on both sockets.
      irc.handleLine('@room-id=1 :tmi.twitch.tv ROOMSTATE #test');
      readConn.confirmJoin('test');
      await Future<void>.delayed(Duration.zero);
      expect(reconnects, 1);
      expect(system.where((s) => s == SystemLine.connected), hasLength(2));

      conn.dispose();
    });

    // Shipped bug: history landing with only the write socket up posted
    // Connected before chat could arrive, and used up the ack.
    test('Connected waits for the read JOIN, not just history', () async {
      final irc = _RecordingIrc();
      final system = <SystemLine>[];
      final chat = Chat()..ensure('test');
      final readConn = _NoopIrcRead();
      final conn = _makeReconnectConn(
        eventSub: _NoopEventSub(),
        irc: irc,
        ircRead: readConn,
        onReconnected: () {},
        onConnStatus: (c, s) => system.add(s),
        currentUserLogin: 'alice',
        chat: chat,
        client: http_testing.MockClient((request) async => stub(request)),
      );
      await conn.connect();
      irc.emitConnected();
      irc.handleLine('@room-id=1 :tmi.twitch.tv ROOMSTATE #test');
      chat.channelFor('test')!.info.setHistoryLoaded(true);
      conn.maybeAddConnected('test');
      expect(
        system.where((s) => s == SystemLine.connected),
        isEmpty,
        reason: 'the write socket alone announced the channel',
      );

      readConn.confirmJoin('test');
      await Future<void>.delayed(Duration.zero);
      conn.maybeAddConnected('test');
      expect(system.where((s) => s == SystemLine.connected), hasLength(1));
      conn.dispose();
    });

    test(
      're-subscribe clears stale readiness so the input stays disabled',
      () async {
        final irc = _RecordingIrc();
        final auth = TwitchAuth();
        auth.setUser('alice', '111');
        auth.setCredentials(accessToken: 'token_a');
        final readConn = _NoopIrcRead();
        final chat = Chat();
        chat.ensure('test');
        chat.channelFor('test')?.info.setBroadcasterId('999');
        final conn = _makeReconnectConn(
          eventSub: _NoopEventSub(),
          irc: irc,
          ircRead: readConn,
          currentUserLogin: 'alice',
          auth: auth,
          chat: chat,
          onReconnected: () {},
          client: http_testing.MockClient(
            (request) async => http.Response(
              '{"data":[{"id":"999","login":"test","display_name":"Test"}]}',
              200,
            ),
          ),
        );
        await conn.connect();
        irc.emitConnected();
        irc.handleLine('@room-id=1 :tmi.twitch.tv ROOMSTATE #test');
        readConn.confirmJoin('test');
        await Future<void>.delayed(Duration.zero);
        expect(
          conn.isChannelChatReady('test'),
          isTrue,
          reason: 'ready once the read JOIN confirms',
        );

        // Re-subscribe must drop stale membership so the composer stays disabled
        // during the pending re-join instead of letting a PRIVMSG vanish.
        await conn.subscribeChannel('test');
        expect(
          conn.isChannelChatReady('test'),
          isFalse,
          reason: 'stale readiness cleared on re-subscribe',
        );

        conn.dispose();
      },
    );

    test('read-socket auth failure triggers re-auth', () async {
      final expired = <String>[];
      final irc = _RecordingIrc();
      final auth = TwitchAuth();
      auth.setUser('alice', '111');
      auth.setCredentials(accessToken: 'token_a');
      final readConn = _NoopIrcRead();
      final chat = Chat();
      chat.ensure('test');
      chat.channelFor('test')?.info.setBroadcasterId('999');
      final conn = _makeReconnectConn(
        eventSub: _NoopEventSub(),
        irc: irc,
        ircRead: readConn,
        currentUserLogin: 'alice',
        auth: auth,
        chat: chat,
        onReconnected: () {},
        onSystemMessage:
            (c, t, {Color? accent, String? messageId, bool keep = false}) {
              if (t.startsWith('Login expired')) expired.add(t);
            },
        client: http_testing.MockClient(
          (request) async => http.Response(
            '{"data":[{"id":"999","login":"test","display_name":"Test"}]}',
            200,
          ),
        ),
      );
      await conn.connect();
      readConn.handleLine(
        ':tmi.twitch.tv NOTICE * :Login authentication failed',
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        auth.isActiveExpired,
        isTrue,
        reason: 'read-side login failure must mark the token expired',
      );
      // Shipped bug: the next connect re-seeded the dead login and redialed
      // with it, so chat stayed dead until a manual re-login.
      await conn.connect();
      expect(
        irc.token,
        'anonymous',
        reason: 'an expired token must fall back to anonymous',
      );
      // Shipped bug: the anonymous swap re-armed expiry, so the twin
      // socket's late failure for the same token posted a second line.
      irc.handleLine(':tmi.twitch.tv NOTICE * :Login authentication failed');
      await Future<void>.delayed(Duration.zero);
      expect(expired, hasLength(1), reason: 'one dead token, one line');
      conn.dispose();
    });

    test('join timeout posts one retry line, the later failure stays quiet, '
        'and a ROOMSTATE removes it', () {
      final messages = <String>[];
      final chat = Chat();
      final ghost = chat.ensure('ghost').messages;
      final api = TwitchApi(client: http.Client());
      final setup = ChatChannelSetup(
        twitchApi: api,
        eventSubDecoder: EventSubDecoder(Stream<Map<String, dynamic>>.empty()),
        eventSubTopics: EventSubTopics(
          twitchApi: api,
          twitchAuth: TwitchAuth(),
          session: Session(),
          chat: Chat(),
          eventSub: EventSubService(),
        ),
        irc: IrcService(),
        ircRead: IrcReadService(),
        readDecoder: IrcChatDecoder(IrcReadService().onIrcMessage),
        badgeService: TwitchBadgeService(),
        emoteManager: EmoteManager(),
        twitchAuth: TwitchAuth(),
        chat: chat,
        session: Session(),
        onSystemMessage:
            (c, t, {Color? accent, String? messageId, bool keep = false}) {
              messages.add(t);
              ghost.addSystem(t, messageId: messageId);
            },
        connectionStateNotifier: ValueNotifier(0),
        ensureCurrentUser: (_) async => null,
      );
      setup.handleJoinTimedOut('ghost');
      setup.handleJoinTimedOut('ghost');
      setup.handleJoinFailed(
        IrcJoinFailureEvent(
          channel: 'ghost',
          reason: JoinFailureReason.noResponse,
        ),
      );
      expect(messages, hasLength(1), reason: 'one notice per failed join');
      expect(messages.single, contains('#ghost'));

      setup.handleRoomState(
        IrcRoomStateEvent(channel: 'ghost', tags: const {'room-id': '1'}),
      );
      expect(messages, hasLength(1), reason: 'no separate joined line');
      expect(
        ghost.items.where((m) => m.isSystem),
        isEmpty,
        reason: 'the confirmed join removes its failure row',
      );
      setup.dispose();
    });

    test('prototype channels are ready without any IRC JOIN', () async {
      final read = _JoinRecordingRead();
      final conn = _makeReconnectConn(
        eventSub: _NoopEventSub(),
        irc: _TestIrc(),
        ircRead: read,
        onReconnected: () {},
        channels: const ['_testchannel'],
      );
      await conn.subscribeChannel('_testchannel');
      expect(conn.isChannelChatReady('_testchannel'), isTrue);
      expect(read.joins, isEmpty, reason: 'fake channels never reach IRC');
      conn.dispose();
    });

    test('logging out tears down the live EventSub session', () async {
      final eventSub = _LiveEventSub();
      final auth = TwitchAuth();
      auth.accessToken = 'token_a';
      final conn = _makeReconnectConn(
        eventSub: eventSub,
        irc: _TestIrc(),
        onReconnected: () {},
        currentUserLogin: 'alice',
        auth: auth,
      );
      await conn.connect();
      expect(eventSub.connectCalls, 1);
      expect(eventSub.disconnectCalls, 0);

      await auth.clear();
      await conn.connect();

      expect(
        eventSub.disconnectCalls,
        1,
        reason: 'the departed account must not keep receiving events',
      );

      conn.dispose();
    });
  });

  group('7TV subscribe dedup', () {
    late ChatChannelSetup setup;
    late _RecordingSevenTvClient sevenTv;
    late Chat chat;
    late Session session;
    late ValueNotifier<int> notifier;
    late IrcChatDecoder readDecoder;
    late EventSubService eventSub;
    late IrcService irc;
    late IrcReadService ircRead;
    late _CachedEmoteManager emoteManager;
    late TwitchApi api;
    late TwitchBadgeService badges;

    setUp(() {
      chat = Chat();
      chat.ensure('test');
      session = Session();
      final auth = TwitchAuth();
      auth.setUser('alice', '111');
      auth.setCredentials(accessToken: 'token_a');
      sevenTv = _RecordingSevenTvClient();
      emoteManager = _CachedEmoteManager();
      emoteManager.markEmotesResolved('test');
      irc = IrcService();
      ircRead = _NoopIrcRead();
      readDecoder = IrcChatDecoder(ircRead.onIrcMessage);
      api = TwitchApi(
        client: http_testing.MockClient(
          (request) async => http.Response(
            '{"data":[{"id":"999","login":"test","display_name":"Test"}]}',
            200,
          ),
        ),
      );
      eventSub = EventSubService();
      badges = _NoopBadgeService();
      notifier = ValueNotifier(0);
      setup = ChatChannelSetup(
        twitchApi: api,
        eventSubDecoder: EventSubDecoder(Stream<Map<String, dynamic>>.empty()),
        eventSubTopics: EventSubTopics(
          twitchApi: api,
          twitchAuth: auth,
          session: session,
          chat: chat,
          eventSub: eventSub,
        ),
        irc: irc,
        ircRead: ircRead,
        readDecoder: readDecoder,
        sevenTvClient: sevenTv,
        badgeService: badges,
        emoteManager: emoteManager,
        twitchAuth: auth,
        chat: chat,
        session: session,
        onSystemMessage: (c, t, {accent, messageId, keep = false}) {},
        connectionStateNotifier: notifier,
        ensureCurrentUser: (_) async => null,
      );
    });

    tearDown(() {
      setup.dispose();
      sevenTv.dispose();
      readDecoder.dispose();
      emoteManager.dispose();
      chat.dispose();
      session.dispose();
      eventSub.dispose();
      irc.dispose();
      ircRead.dispose();
      api.close();
      badges.close();
      notifier.dispose();
    });

    test('concurrent subscribes send once', () async {
      await Future.wait([
        setup.subscribeChannel('test'),
        setup.subscribeChannel('test'),
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(sevenTv.emoteSetSubscribes, 1);
      expect(sevenTv.userSubscribes, 1);
      expect(sevenTv.channelSubscribes, 1);
    });

    test('forgetChannel allows resubscribe', () async {
      await setup.subscribeChannel('test');
      setup.forgetChannel('test');
      await setup.subscribeChannel('test');
      await Future<void>.delayed(Duration.zero);
      expect(sevenTv.emoteSetSubscribes, 2);
      expect(sevenTv.userSubscribes, 2);
      expect(sevenTv.channelSubscribes, 2);
    });

    test('7TV settings narrow the socket, then close it', () async {
      await setup.subscribeChannel('test');
      setup.applySevenTvSettings(emotes: false, cosmetics: true);
      await Future<void>.delayed(Duration.zero);
      expect(
        (sevenTv.emoteSetSubscribes, sevenTv.userSubscribes),
        (1, 1),
        reason: 'emotes off: no emote set or user feed comes back',
      );
      expect(
        sevenTv.channelSubscribes,
        2,
        reason: 'paints and badges keep the channel feed',
      );
      expect(sevenTv.enabled, isTrue);

      setup.applySevenTvSettings(emotes: false, cosmetics: false);
      expect(sevenTv.enabled, isFalse);
    });
  });

  // ROOMSTATE carries the channel id for free; Helix only covers channels
  // stuck behind the JOIN rate limit, from the back of the queue.
  test('Helix looks up only the join queue tail, last first', () async {
    final chat = Chat();
    final names = [for (var i = 0; i < 25; i++) 'c$i'];
    names.forEach(chat.ensure);
    final session = Session();
    final auth = TwitchAuth();
    auth.setUser('alice', '111');
    auth.setCredentials(accessToken: 'token_a');
    final looked = <String>[];
    final api = TwitchApi(
      client: http_testing.MockClient((request) async {
        final login = request.url.queryParameters['login'];
        if (login != null) looked.add(login);
        return http.Response('{"data":[{"id":"id_$login"}]}', 200);
      }),
    );
    final socket = FakeWebSocketChannel();
    final read = _TestReadService([socket], joinBudget: JoinRateLimiter());
    read.connect(username: 'alice', accessToken: 'token_a');
    await Future<void>.delayed(Duration.zero);
    final readDecoder = IrcChatDecoder(read.onIrcMessage);
    final irc = IrcService();
    final eventSub = EventSubService();
    final sevenTv = _RecordingSevenTvClient();
    final emoteManager = _CachedEmoteManager();
    final badges = _NoopBadgeService();
    final notifier = ValueNotifier(0);
    final setup = ChatChannelSetup(
      twitchApi: api,
      eventSubDecoder: EventSubDecoder(Stream<Map<String, dynamic>>.empty()),
      eventSubTopics: EventSubTopics(
        twitchApi: api,
        twitchAuth: auth,
        session: session,
        chat: chat,
        eventSub: eventSub,
      ),
      irc: irc,
      ircRead: read,
      readDecoder: readDecoder,
      sevenTvClient: sevenTv,
      badgeService: badges,
      emoteManager: emoteManager,
      twitchAuth: auth,
      chat: chat,
      session: session,
      onSystemMessage: (c, t, {accent, messageId, keep = false}) {},
      connectionStateNotifier: notifier,
      ensureCurrentUser: (_) async => null,
    );

    setup.subscribeAll(names);
    // Settles the tail lookups and their badge/emote loads before dispose:
    // a bigger first burst leaves a longer tail resolving behind it.
    for (var i = 0; i < 60; i++) {
      await Future<void>.delayed(Duration.zero);
    }

    // The first burst JOINs c0..c5; c6..c24 wait on the bucket.
    expect(looked, [for (var i = 24; i >= 6; i--) 'c$i']);
    expect(chat.channelFor('c24')?.info.broadcasterId, 'id_c24');
    expect(chat.channelFor('c0')?.info.broadcasterId, isNull);

    setup.dispose();
    sevenTv.dispose();
    readDecoder.dispose();
    emoteManager.dispose();
    chat.dispose();
    session.dispose();
    eventSub.dispose();
    irc.dispose();
    read.dispose();
    socket.dispose();
    api.close();
    badges.close();
    notifier.dispose();
  });

  group('read socket fatal auth', () {
    for (final (name, notice, fatal) in [
      (
        'NOTICE * :Login authentication failed stops the retry loop',
        ':tmi.twitch.tv NOTICE * :Login authentication failed',
        true,
      ),
      (
        'other NOTICE * messages do not stop the read loop',
        ':tmi.twitch.tv NOTICE * :Some other notice',
        false,
      ),
    ]) {
      test(name, () {
        fakeAsync((async) {
          final socket = FakeWebSocketChannel();
          final service = _LoopIrcRead(socket);
          final statuses = <IrcConnectionStatus>[];
          service.onStatus.listen(statuses.add);
          service.connect(username: 'alice', accessToken: 'token');
          async.flushMicrotasks();
          final attemptsBefore = service.openAttempts;
          socket.push(notice);
          async.flushMicrotasks();
          async.elapse(const Duration(seconds: 5));
          if (fatal) {
            expect(service.openAttempts, attemptsBefore, reason: name);
            expect(
              statuses.last,
              IrcConnectionStatus.disconnected,
              reason: name,
            );
            expect(service.isConnected, isFalse, reason: name);
          } else {
            expect(service.openAttempts, 1, reason: name);
            expect(service.isConnected, isTrue, reason: name);
          }
          service.dispose();
          socket.dispose();
        });
      });
    }
  });

  group('reconnect callback', () {
    test(
      'fires once per read-socket recovery, never for the write socket',
      () async {
        var calls = 0;
        final irc = _TestIrc();
        final read = _TestIrcRead();
        final conn = _makeReconnectConn(
          eventSub: _NoopEventSub(),
          irc: irc,
          ircRead: read,
          onReconnected: () => calls++,
        );
        await conn.connect();
        irc.emitConnected();
        read.emitConnected();
        expect(calls, 0, reason: 'first connect must not trigger a re-fetch');

        irc.emitDisconnected();
        irc.emitConnected();
        expect(calls, 0, reason: 'chat never stopped: the read socket held');

        // A blip drops both; only the read socket's return refills chat.
        irc.emitDisconnected();
        read.emitDisconnected();
        irc.emitConnected();
        read.emitConnected();
        expect(calls, 1, reason: 'one blip must fetch history once');
        read.emitConnected();
        expect(calls, 1, reason: 'repeated status must not fire');
        conn.dispose();
      },
    );
  });

  group('USERNOTICE routing', () {
    Future<
      (ChatConnectionManager, _TestIrcRead, List<(String, String, Color?)>)
    >
    makeConn() async {
      final ircRead = _TestIrcRead();
      final systemMessages = <(String, String, Color?)>[];
      final conn = _makeReconnectConn(
        eventSub: _NoopEventSub(),
        irc: _TestIrc(),
        ircRead: ircRead,
        onReconnected: () {},
        channelMessages: <String, List<TwitchMessage>>{},
        onSystemMessage:
            (c, t, {Color? accent, String? messageId, bool keep = false}) {
              systemMessages.add((c, t, accent));
            },
      );
      conn.chat.ensure('test');
      await conn.connect();
      ircRead.emitConnected();
      return (conn, ircRead, systemMessages);
    }

    test('announcement renders label plus child message', () async {
      final (conn, ircRead, systemMessages) = await makeConn();

      // Real captured USERNOTICE line (BLUE announcement).
      ircRead.handleLine(
        '@badge-info=;badges=broadcaster/1;color=#0000FF;display-name=ermugo2;'
        'emotes=emotesv2_123:0-4;flags=;id=abc;login=ermugo2;mod=0;'
        'msg-id=announcement;'
        'msg-param-color=BLUE;room-id=1468479097;subscriber=0;system-msg=;'
        'tmi-sent-ts=1785666523751;user-id=1468479097;user-type=;vip=0 '
        ':tmi.twitch.tv USERNOTICE #test :hello world',
      );

      expect(systemMessages, hasLength(1));
      expect(systemMessages[0].$1, 'test');
      expect(systemMessages[0].$2, 'Announcement');
      expect(systemMessages[0].$3, const Color(0xFF1F69FF));

      // Child message rendered as a normal chat message on the same accent,
      // carrying the emotes parsed from the USERNOTICE line.
      final child = conn.chat.channelFor('test')!.messages.items.first;
      expect(child.isSystem, isFalse);
      expect(child.text, 'hello world');
      expect(child.login, 'ermugo2');
      expect(child.displayName, 'ermugo2');
      expect(child.color, '#0000FF');
      expect(child.userId, '1468479097');
      expect(child.messageId, 'abc');
      expect(child.systemAccent, const Color(0xFF1F69FF));
      expect(child.badges, hasLength(1));
      expect(child.badges!.single.setId, 'broadcaster');
      expect(child.emotePositions, isNotNull);
      expect(child.emotePositions!.single.emoteCode, 'hello');

      conn.dispose();
    });

    for (final (name, line, text, accent, childText)
        in <(String, String, String, Color, String?)>[
          (
            'missing announcement color falls back to PRIMARY',
            '@msg-id=announcement;login=mm2pl;display-name=Mm2PL;system-msg=;'
                ':tmi.twitch.tv USERNOTICE #test :hi',
            'Announcement',
            const Color(0xFF7C47D1),
            'hi',
          ),
          (
            'announcement without text renders only the label',
            '@msg-id=announcement;msg-param-color=ORANGE;login=mm2pl;'
                'system-msg=;:tmi.twitch.tv USERNOTICE #test',
            'Announcement',
            const Color(0xFFFF6F00),
            null,
          ),
          (
            'resub with text renders label plus child message',
            '@msg-id=resub;system-msg=ronni\\shas\\ssubscribed!;login=ronni;'
                'display-name=ronni;id=abc;user-id=456;'
                ':tmi.twitch.tv USERNOTICE #test :Great Kappa!',
            'ronni has subscribed!',
            const Color(0xFF7C47D1),
            'Great Kappa!',
          ),
          (
            'modiversary names the sender and keeps its body',
            '@msg-id=modiversary;system-msg=has\\sbeen\\sa\\smoderator\\sfor\\s24'
                '\\smonths!;login=bluelava;display-name=BlueLava;id=mod;'
                'user-id=456;:tmi.twitch.tv USERNOTICE #test '
                ":I'm celebrating my 9 year Mod Anniversary!",
            'BlueLava has been a moderator for 24 months!',
            const Color(0xFF7C47D1),
            "I'm celebrating my 9 year Mod Anniversary!",
          ),
          (
            'subgift without text stays a single system message',
            '@msg-id=subgift;system-msg=TWW2\\sgifted\\sa\\sTier\\s1\\ssub\\sto'
                '\\sMr_Woodchuck!;login=tww2;display-name=TWW2;'
                ':tmi.twitch.tv USERNOTICE #test',
            'TWW2 gifted a Tier 1 sub to Mr_Woodchuck!',
            const Color(0xFF7C47D1),
            null,
          ),
          (
            'watch streak highlights with the purple accent',
            '@msg-id=viewermilestone;system-msg=ronni\\shas\\sreached\\sa\\swatch'
                '\\sstreak\\sof\\s3!;login=ronni;display-name=ronni;'
                ':tmi.twitch.tv USERNOTICE #test',
            'ronni has reached a watch streak of 3!',
            const Color(0xFF7C47D1),
            null,
          ),
          (
            'raid highlights with the purple accent',
            '@msg-id=raid;system-msg=ronni\\sis\\sraiding\\sxqc!;login=ronni;'
                'display-name=ronni;:tmi.twitch.tv USERNOTICE #test',
            'ronni is raiding xqc!',
            const Color(0xFF7C47D1),
            null,
          ),
        ]) {
      test(name, () async {
        final (conn, ircRead, systemMessages) = await makeConn();
        ircRead.handleLine(line);
        expect(systemMessages, hasLength(1), reason: name);
        expect(systemMessages.single.$2, text, reason: name);
        expect(systemMessages.single.$3, accent, reason: name);
        final channel = conn.chat.channelFor('test');
        if (childText == null) {
          expect(channel!.messages.items, isEmpty, reason: name);
        } else {
          final child = channel!.messages.items.first;
          expect(child.isSystem, isFalse, reason: name);
          expect(child.text, childText, reason: name);
          expect(child.systemAccent, accent, reason: name);
        }
        conn.dispose();
      });
    }
  });

  group('send cooldowns', () {
    Future<(ChatConnectionManager, _TestIrcRead)> makeConn() async {
      final irc = _TestIrc();
      final ircRead = _TestIrcRead();
      final conn = _makeReconnectConn(
        eventSub: _NoopEventSub(),
        irc: irc,
        ircRead: ircRead,
        onReconnected: () {},
        channels: ['test'],
        currentUserLogin: 'viewer',
      );
      await conn.connect();
      ircRead.emitConnected();
      return (conn, ircRead);
    }

    for (final (name, badge, expectCooldown) in [
      (
        'slow mode arms a countdown after your own accepted message',
        null,
        true,
      ),
      ('slow-exempt badges skip the slow-mode countdown', 'moderator', false),
    ]) {
      test(name, () async {
        final (conn, ircRead) = await makeConn();
        ircRead.handleLine('@room-id=1;slow=30 :tmi.twitch.tv ROOMSTATE #test');
        if (badge != null) {
          conn.readDecoder.selfBadges['test'] = {badge};
        }
        // The send alone must not arm: only Twitch's echo proves it landed, so
        // a rejected attempt cannot reset the window.
        await conn.doSendMessage('hi', 'test');
        expect(conn.remainingSlowCooldown('test'), isNull, reason: name);

        ircRead.username = 'viewer';
        ircRead.handleLine(
          ':viewer!viewer@viewer.tmi.twitch.tv PRIVMSG #test :hi',
        );
        await Future<void>.delayed(Duration.zero);
        if (expectCooldown) {
          expect(
            conn.remainingSlowCooldown('test'),
            inInclusiveRange(25, 31),
            reason: name,
          );
          // A follow-up that never echoes (slow-rejected) keeps the window.
          await conn.doSendMessage('again', 'test');
          expect(
            conn.remainingSlowCooldown('test'),
            inInclusiveRange(25, 31),
            reason: name,
          );
        } else {
          expect(conn.remainingSlowCooldown('test'), isNull, reason: name);
        }
        conn.dispose();
      });
    }

    test('a 3s slow counts exactly 3, without the send grace', () async {
      final (conn, ircRead) = await makeConn();
      ircRead.handleLine('@room-id=1;slow=3 :tmi.twitch.tv ROOMSTATE #test');
      ircRead.username = 'viewer';
      ircRead.handleLine(
        ':viewer!viewer@viewer.tmi.twitch.tv PRIVMSG #test :hi',
      );
      await Future<void>.delayed(Duration.zero);
      expect(conn.remainingSlowCooldown('test'), 3);
      conn.dispose();
    });

    test('own timeout arms the countdown, other timeouts do not', () async {
      final (conn, ircRead) = await makeConn();

      ircRead.handleLine(
        '@ban-duration=60 :tmi.twitch.tv CLEARCHAT #test :forsen',
      );
      await Future<void>.delayed(Duration.zero);
      expect(conn.remainingSelfTimeout('test'), isNull);

      ircRead.handleLine(
        '@ban-duration=600 :tmi.twitch.tv CLEARCHAT #test :viewer',
      );
      await Future<void>.delayed(Duration.zero);
      expect(conn.remainingSelfTimeout('test'), inInclusiveRange(595, 601));
      conn.dispose();
    });

    test('the send grace outlives the raw timeout expiry', () {
      var now = DateTime(2026, 1, 1);
      final sender = ChatSender(
        irc: IrcService(),
        session: Session(),
        twitchAuth: TwitchAuth(),
        onCommand: (_, _, _) {},
        getReplyToMsg: () => null,
        setReplyToMsg: (_) {},
        onSystemMessage: (_, _) {},
        slowModeSeconds: (_) => 0,
        selfBadges: (_) => const {},
        now: () => now,
      );
      sender.armTimeout('test', now.add(const Duration(seconds: 1)));
      expect(sender.remainingSelfTimeout('test'), 2);
      now = now.add(const Duration(milliseconds: 1100));
      expect(sender.remainingSelfTimeout('test'), isNotNull);
      now = now.add(const Duration(milliseconds: 600));
      expect(sender.remainingSelfTimeout('test'), isNull);
    });

    test('repeat sends stay under Twitch rate limits', () async {
      var now = DateTime(2026, 1, 1);
      var badges = <String>{};
      var slow = 0;
      final irc = _TestIrc()..emitConnected();
      final sender = ChatSender(
        irc: irc,
        session: Session()..seed('viewer'),
        twitchAuth: TwitchAuth(),
        onCommand: (_, _, _) {},
        getReplyToMsg: () => null,
        setReplyToMsg: (_) {},
        onSystemMessage: (_, _) {},
        slowModeSeconds: (_) => slow,
        selfBadges: (_) => badges,
        now: () => now,
      );
      void tick(int ms) => now = now.add(Duration(milliseconds: ms));

      expect(sender.repeatDelay('test'), Duration.zero);
      await sender.send('hi', 'test');
      expect(
        sender.repeatDelay('test'),
        const Duration(milliseconds: 1600),
        reason: 'plain accounts get one send per 1.6s',
      );

      badges = {'moderator'};
      expect(
        sender.repeatDelay('test'),
        const Duration(milliseconds: 330),
        reason: 'mods get the 100 per 30s pace',
      );
      expect(
        sender.repeatDelay('test', gap: const Duration(seconds: 3)),
        const Duration(milliseconds: 330),
        reason: 'a plain-account speed does not apply as mod',
      );
      badges = {};

      // 18 sends 1.6s apart fill the plain budget: the next waits for the
      // first to leave the 30s window.
      for (var i = 1; i < 18; i++) {
        tick(1600);
        await sender.send('hi', 'test');
      }
      tick(1600);
      expect(
        sender.repeatDelay('test'),
        const Duration(milliseconds: 1200),
        reason: 'the 20 per 30s budget held the send',
      );
      expect(
        sender.repeatDelay('test', gap: const Duration(milliseconds: 500)),
        Duration.zero,
        reason: 'a chosen spam speed replaces the safe pacing',
      );

      tick(30000);
      slow = 10;
      sender.noteOwnMessageSent('test');
      expect(
        sender.repeatDelay('test'),
        const Duration(milliseconds: 10500),
        reason: 'slow mode outlasts the rate gap',
      );
      irc.dispose();
    });

    test(
      'own timeout clears on zero duration and on an accepted echo',
      () async {
        final (conn, ircRead) = await makeConn();

        // An already-elapsed timeout clears instead of counting down.
        ircRead.handleLine(
          '@ban-duration=0 :tmi.twitch.tv CLEARCHAT #test :viewer',
        );
        await Future<void>.delayed(Duration.zero);
        expect(conn.remainingSelfTimeout('test'), isNull);

        // A successful own-message echo heals a stale self-timeout gate.
        ircRead.handleLine(
          '@ban-duration=600 :tmi.twitch.tv CLEARCHAT #test :viewer',
        );
        await Future<void>.delayed(Duration.zero);
        expect(conn.remainingSelfTimeout('test'), isNotNull);
        ircRead.username = 'viewer';
        ircRead.handleLine(
          ':viewer!viewer@viewer.tmi.twitch.tv PRIVMSG #test :hello',
        );
        await Future<void>.delayed(Duration.zero);
        expect(conn.remainingSelfTimeout('test'), isNull);
        conn.dispose();
      },
    );
  });

  group('reconnectIfNecessary', () {
    for (final (name, alive, connected) in [
      ('does not reconnect a healthy connection', true, true),
      ('forces a reconnect when checkAlive fails (zombie socket)', false, true),
      ('connects when the socket is missing entirely', true, false),
    ]) {
      test(name, () {
        fakeAsync((async) {
          final irc = _TestIrc();
          irc.alive = alive;
          final conn = _makeReconnectConn(
            eventSub: _NoopEventSub(),
            irc: irc,
            onReconnected: () {},
            currentUserLogin: 'testuser',
          );
          if (connected) {
            irc.connect(username: 'testuser', accessToken: 'token');
            irc.emitConnected();
          }
          conn.reconnectIfNecessary();
          async.flushMicrotasks();
          if (name.startsWith('does not')) {
            expect(irc.connectCalls, 1, reason: name);
          } else if (name.startsWith('forces')) {
            expect(irc.openAttempts, 1, reason: name);
            expect(irc.isConnected, isTrue, reason: name);
          } else {
            expect(irc.connectCalls, 1, reason: name);
          }
          conn.dispose();
        });
      });
    }

    // A socket its own loop is retrying is left to that loop by the
    // watchdog; a resume dials at once instead of waiting out the backoff.
    for (final (name, stale, connected, reconnecting, probe, calls) in [
      (
        'reconnects a stale EventSub session on resume',
        true,
        true,
        false,
        true,
        1,
      ),
      (
        'does not reconnect a healthy EventSub session',
        false,
        true,
        false,
        true,
        0,
      ),
      (
        'the watchdog leaves a retrying session alone',
        false,
        false,
        true,
        false,
        0,
      ),
      (
        'the watchdog dials a session nothing retries',
        false,
        false,
        false,
        false,
        1,
      ),
      (
        'a resume dials a retrying session at once',
        false,
        false,
        true,
        true,
        1,
      ),
    ]) {
      test(name, () {
        fakeAsync((async) {
          final irc = _TestIrc();
          irc.alive = true;
          final eventSub = _StaleEventSub(
            stale: stale,
            connected: connected,
            reconnecting: reconnecting,
          );
          final liveness = ChatLiveness(
            irc: irc,
            ircRead: _TestIrcRead()..fakeConnected = true,
            eventSub: eventSub,
            sevenTvClient: null,
            session: Session(),
            twitchAuth: TwitchAuth(),
            clock: () => DateTime(2026, 1, 1),
          );
          irc.connect(username: 'testuser', accessToken: 'token');
          irc.emitConnected();
          liveness.reconnectIfNecessary(probe: probe);
          async.flushMicrotasks();
          expect(eventSub.forceCalls, calls, reason: name);
          liveness.dispose();
        });
      });
    }

    // The 7TV socket watchdog owns zombie detection during normal running;
    // isStale is only checked on a resume probe. A rate-limited client must
    // be left to its own retry timer.
    for (final (name, stale, connected, reconnecting, rateLimited, probe, calls)
        in [
          (
            'reconnects a stale 7TV socket on resume',
            true,
            true,
            false,
            false,
            true,
            1,
          ),
          (
            'does not reconnect a healthy 7TV socket',
            false,
            true,
            false,
            false,
            true,
            0,
          ),
          (
            'the watchdog leaves stale detection to the 7TV socket',
            true,
            true,
            false,
            false,
            false,
            0,
          ),
          (
            'the watchdog leaves a retrying 7TV socket alone',
            false,
            false,
            true,
            false,
            false,
            0,
          ),
          (
            'the watchdog dials a 7TV socket nothing retries',
            false,
            false,
            false,
            false,
            false,
            1,
          ),
          (
            'a resume dials a retrying 7TV socket at once',
            false,
            false,
            true,
            false,
            true,
            1,
          ),
          (
            'a rate-limited 7TV socket is left alone',
            true,
            false,
            false,
            true,
            true,
            0,
          ),
        ]) {
      test(name, () {
        fakeAsync((async) {
          final irc = _TestIrc();
          irc.alive = true;
          final sevenTv = _StaleSevenTv(
            stale: stale,
            connected: connected,
            reconnecting: reconnecting,
            rateLimited: rateLimited,
          );
          final liveness = ChatLiveness(
            irc: irc,
            ircRead: _TestIrcRead()..fakeConnected = true,
            eventSub: _NoopEventSub(),
            sevenTvClient: sevenTv,
            session: Session(),
            twitchAuth: TwitchAuth(),
            clock: () => DateTime(2026, 1, 1),
          );
          irc.connect(username: 'testuser', accessToken: 'token');
          irc.emitConnected();
          liveness.reconnectIfNecessary(probe: probe);
          async.flushMicrotasks();
          expect(sevenTv.forceCalls, calls, reason: name);
          liveness.dispose();
        });
      });
    }
  });

  group('write socket health', () {
    test('a half-closed write side tears down and reconnects', () {
      fakeAsync((async) {
        final first = FakeWebSocketChannel();
        final second = FakeWebSocketChannel();
        final irc = _TestService([first, second]);
        final statuses = <IrcConnectionStatus>[];
        final statusSub = irc.onStatus.listen(statuses.add);
        irc.connect(username: 'user', accessToken: 'token');
        async.flushMicrotasks();
        expect(irc.isConnected, isTrue);

        // The read side stays open, as a network black hole would leave it.
        first.closeWriteSide();
        async.flushMicrotasks();
        expect(irc.isConnected, isFalse);
        expect(statuses, contains(IrcConnectionStatus.disconnected));

        async.elapse(const Duration(seconds: 2));
        expect(irc.openAttempts, 2);
        expect(irc.isConnected, isTrue);
        statusSub.cancel();
        irc.dispose();
      });
    });
  });

  group('connection scenarios', () {
    test('a network switch reconnects a live socket', () {
      fakeAsync((async) {
        final conn = ConnectivityService();
        conn.debugSetResults(const [ConnectivityResult.wifi]);
        final first = FakeWebSocketChannel();
        final second = FakeWebSocketChannel();
        final service = _TestService([
          first,
          second,
        ], connectivityService: conn);
        try {
          service.connect(username: 'user', accessToken: 'token');
          async.flushMicrotasks();
          expect(service.openAttempts, 1);

          conn.debugSetResults(const [ConnectivityResult.none]);
          async.flushMicrotasks();
          conn.debugSetResults(const [ConnectivityResult.mobile]);
          async.flushMicrotasks();
          async.elapse(const Duration(seconds: 2));
          expect(
            service.openAttempts,
            2,
            reason:
                'the old network path is dead, even if the socket thinks it is up',
          );
        } finally {
          service.dispose();
          conn.dispose();
          first.dispose();
          second.dispose();
          async.flushTimers();
        }
      });
    });

    test('a fatal login is not resurrected by the watchdog', () {
      fakeAsync((async) {
        final channel = FakeWebSocketChannel();
        final service = _TestService([channel]);
        final liveness = ChatLiveness(
          irc: service,
          ircRead: _TestIrcRead()..fakeConnected = true,
          eventSub: _NoopEventSub(),
          sevenTvClient: null,
          session: Session(),
          twitchAuth: TwitchAuth(),
          clock: () => DateTime(2026, 1, 1),
        );
        try {
          service.connect(username: 'user', accessToken: 'bad');
          async.flushMicrotasks();
          channel.push(':tmi.twitch.tv NOTICE * :Login authentication failed');
          async.flushMicrotasks();
          expect(service.isConnected, isFalse);

          liveness.reconnectIfNecessary(probe: false);
          async.flushMicrotasks();
          expect(
            service.openAttempts,
            1,
            reason:
                'a dead login must wait for new credentials, not the watchdog',
          );
        } finally {
          liveness.dispose();
          service.dispose();
          channel.dispose();
          async.flushTimers();
        }
      });
    });

    test(
      'leaving a channel does not PART a write socket that never joined',
      () {
        fakeAsync((async) {
          final channel = FakeWebSocketChannel();
          final service = _TestService([channel]);
          try {
            service.connect(username: 'user', accessToken: 'token');
            async.flushMicrotasks();
            service.part('chan');
            async.flushMicrotasks();
            expect(
              channel.sent.where((line) => line.startsWith('PART ')),
              isEmpty,
              reason:
                  'the write socket never JOINs, so PART is an error NOTICE',
            );
          } finally {
            service.dispose();
            channel.dispose();
            async.flushTimers();
          }
        });
      },
    );

    test('switching accounts reconnects a live socket', () {
      fakeAsync((async) {
        final first = FakeWebSocketChannel();
        final second = FakeWebSocketChannel();
        final service = _TestService([first, second]);
        try {
          service.connect(username: 'alice', accessToken: 'a');
          async.flushMicrotasks();
          expect(service.openAttempts, 1);

          service.connect(username: 'bob', accessToken: 'b');
          async.flushMicrotasks();
          expect(service.openAttempts, 2);
          expect(second.sent, contains('PASS oauth:b'));
        } finally {
          service.dispose();
          first.dispose();
          second.dispose();
          async.flushTimers();
        }
      });
    });

    test('a resume during the handshake does not restart it', () {
      fakeAsync((async) {
        final ready = Completer<void>();
        final first = FakeWebSocketChannel(readyCompleter: ready);
        final second = FakeWebSocketChannel();
        final service = _TestService([first, second]);
        final liveness = ChatLiveness(
          irc: service,
          ircRead: _TestIrcRead()..fakeConnected = true,
          eventSub: _NoopEventSub(),
          sevenTvClient: null,
          session: Session(),
          twitchAuth: TwitchAuth(),
          clock: () => DateTime(2026, 1, 1),
        );
        try {
          service.connect(username: 'user', accessToken: 'token');
          async.flushMicrotasks();
          expect(service.openAttempts, 1);

          liveness.reconnectIfNecessary(probe: true);
          async.flushMicrotasks();
          expect(
            service.openAttempts,
            1,
            reason: 'a resume must not abort a handshake already in flight',
          );
        } finally {
          if (!ready.isCompleted) ready.complete();
          liveness.dispose();
          service.dispose();
          first.dispose();
          second.dispose();
          async.flushTimers();
        }
      });
    });
  });

  group('read socket status', () {
    test(
      'read-side JOIN lag gates readiness until its ROOMSTATE lands',
      () async {
        final ircRead = _TestIrcRead();
        // A live read socket makes its per-channel JOIN required for readiness.
        ircRead.fakeConnected = true;
        ircRead.username = 'testuser';
        final irc = _TestIrc();
        final conn = _makeReconnectConn(
          eventSub: _NoopEventSub(),
          irc: irc,
          ircRead: ircRead,
          onReconnected: () {},
          channels: const ['test'],
          currentUserLogin: 'testuser',
        );

        await conn.connect();

        expect(conn.isChannelChatReady('test'), isFalse);

        // Write side confirms first: still not ready, the echo rides the read
        // socket and its JOIN has not landed yet.
        irc.handleLine('@room-id=1 :tmi.twitch.tv ROOMSTATE #test');
        await pumpEventQueue();
        expect(conn.isChannelChatReady('test'), isFalse);

        // The read socket's JOIN confirms: now the channel is fully usable.
        ircRead.confirmJoin('test');
        await pumpEventQueue();
        expect(conn.isChannelChatReady('test'), isTrue);

        conn.dispose();
      },
    );

    test('a dead read socket never gates an anonymous session', () async {
      final ircRead = _TestIrcRead();
      // fakeConnected stays false: no live read socket to wait for. The
      // session is anonymous, so there is nothing to echo and the read side
      // cannot gate readiness at all.
      final irc = _TestIrc();
      final conn = _makeReconnectConn(
        eventSub: _NoopEventSub(),
        irc: irc,
        ircRead: ircRead,
        onReconnected: () {},
        channels: const ['test'],
      );

      await conn.connect();
      irc.emitConnected();

      irc.handleLine('@room-id=1 :tmi.twitch.tv ROOMSTATE #test');
      await pumpEventQueue();
      expect(conn.isChannelChatReady('test'), isTrue);

      conn.dispose();
    });

    test('read outage names the recovery only after its JOIN confirms', () {
      fakeAsync((async) {
        final messages = <(String, SystemLine)>[];
        final ircRead = _TestIrcRead();
        final irc = _TestIrc();
        final conn = _makeReconnectConn(
          eventSub: _NoopEventSub(),
          irc: irc,
          ircRead: ircRead,
          onReconnected: () {},
          channels: const ['test'],
          currentUserLogin: 'testuser',
          onConnStatus: (c, s) => messages.add((c, s)),
        );
        conn.connect();
        async.flushMicrotasks();
        ircRead.emitDisconnected();
        async.flushMicrotasks();
        expect(messages, contains(('test', SystemLine.reconnecting)));
        ircRead.emitConnected();
        async.flushMicrotasks();
        expect(
          messages.where((m) => m.$2 == SystemLine.reconnected),
          isEmpty,
          reason: 'a read socket being up says nothing about the JOIN',
        );
        ircRead.confirmJoin('test');
        async.flushMicrotasks();
        expect(messages, contains(('test', SystemLine.connected)));
        ircRead.emitConnected();
        async.flushMicrotasks();
        expect(
          messages.where((m) => m.$2 == SystemLine.connected).length,
          1,
          reason: 'repeated connected must not re-announce recovery',
        );
        conn.dispose();

        final empty = <(String, Object)>[];
        final conn2 = _makeReconnectConn(
          eventSub: _NoopEventSub(),
          irc: _TestIrc(),
          ircRead: _TestIrcRead(),
          onReconnected: () {},
          channels: const [],
          currentUserLogin: 'testuser',
          onSystemMessage:
              (c, t, {Color? accent, String? messageId, bool keep = false}) =>
                  empty.add((c, t)),
          onConnStatus: (c, s) => empty.add((c, s)),
        );
        conn2.connect();
        async.flushMicrotasks();
        expect(empty, isEmpty);
        conn2.dispose();
      });
    });

    test('a write-only reconnect clears its disconnected row', () {
      fakeAsync((async) {
        final messages = <(String, SystemLine)>[];
        final irc = _TestIrc();
        final read = _TestIrcRead();
        final conn = _makeReconnectConn(
          eventSub: _NoopEventSub(),
          irc: irc,
          ircRead: read,
          onReconnected: () {},
          channels: const ['test'],
          currentUserLogin: 'testuser',
          onConnStatus: (c, s) => messages.add((c, s)),
        );
        conn.connect();
        async.flushMicrotasks();
        read.emitConnected();
        irc.emitConnected();
        read.confirmJoin('test');
        async.flushMicrotasks();

        irc.emitDisconnected();
        async.flushMicrotasks();
        expect(messages, contains(('test', SystemLine.disconnected)));

        irc.emitConnected();
        async.flushMicrotasks();
        expect(messages, contains(('test', SystemLine.reconnected)));
        conn.dispose();
      });
    });
  });

  group('message emote usage', () {
    test('live messages feed the usage registry once per emote id', () {
      final emoteManager = _SpyEmoteManager(tier: EmoteFetchTier.high);
      final msgs = <String, List<TwitchMessage>>{'test': []};
      final conn = _makeConn(
        channelMessages: msgs,
        maxMessages: 100,
        emoteManager: emoteManager,
      );

      final msg = TwitchMessage(
        login: 'user',
        text: 'E1 E1',
        messageId: 'm1',
        channel: 'test',
        emotePositions: const [
          EmotePosition(
            emoteId: 'e1',
            startIndex: 0,
            endIndex: 2,
            emoteCode: 'E1',
          ),
          EmotePosition(
            emoteId: 'e1',
            startIndex: 3,
            endIndex: 5,
            emoteCode: 'E1',
          ),
        ],
      );
      conn.onMessage(msg);

      // Batched by id: repeats of one emote touch the registry once.
      expect(emoteManager.viewedIds, ['e1']);
      conn.dispose();
    });

    test('history messages do not feed the usage registry', () {
      final emoteManager = _SpyEmoteManager(tier: EmoteFetchTier.high);
      final msgs = <String, List<TwitchMessage>>{'test': []};
      final conn = _makeConn(
        channelMessages: msgs,
        maxMessages: 100,
        emoteManager: emoteManager,
      );

      conn.onMessage(
        TwitchMessage(
          login: 'user',
          text: 'E1',
          messageId: 'm1',
          channel: 'test',
          isHistory: true,
          emotePositions: const [
            EmotePosition(
              emoteId: 'e1',
              startIndex: 0,
              endIndex: 2,
              emoteCode: 'E1',
            ),
          ],
        ),
      );

      expect(emoteManager.viewedIds, isEmpty);
      conn.dispose();
    });
  });

  group('TwitchBadgeService shared-chat identity', () {
    late TwitchBadgeService badgeService;

    setUp(() {
      badgeService = TwitchBadgeService(
        client: http_testing.MockClient((request) async {
          final url = request.url.toString();
          if (url.contains('/helix/users')) {
            return http.Response(
              '{"data":[{"id":"1234","login":"forsen",'
              '"display_name":"Forsen",'
              '"profile_image_url":"https://example.com/avatar.png"}]}',
              200,
            );
          }
          return http.Response('Not found', 404);
        }),
      );
    });

    tearDown(() {
      badgeService.resetCaches();
    });

    test(
      'resolves login and display name after avatar fetch and returns null before it',
      () async {
        expect(badgeService.resolveChannelLogin('1234'), isNull);
        expect(badgeService.resolveChannelDisplayName('1234'), isNull);
        final auth = TwitchAuth()..accessToken = 'fake-token';
        await badgeService.fetchChannelAvatar(auth, '1234');
        expect(badgeService.resolveChannelLogin('1234'), 'forsen');
        expect(badgeService.resolveChannelDisplayName('1234'), 'Forsen');
        expect(badgeService.version, greaterThan(0));
      },
    );

    test(
      'a failed users lookup backs off instead of refetching per message',
      () async {
        var requests = 0;
        var now = DateTime(2026, 1, 1);
        final failing = TwitchBadgeService(
          client: http_testing.MockClient((_) async {
            requests++;
            return http.Response('nope', 503);
          }),
          now: () => now,
        );
        addTearDown(failing.close);
        final auth = TwitchAuth()..accessToken = 'fake-token';
        for (var i = 0; i < 5; i++) {
          await failing.fetchChannelAvatar(auth, '9999');
        }
        expect(requests, 1, reason: 'a failed source retries once per window');
        now = now.add(const Duration(minutes: 2));
        await failing.fetchChannelAvatar(auth, '9999');
        expect(requests, 2, reason: 'the retry window allows a fresh attempt');
      },
    );

    test('a settled source without an avatar is not refetched', () async {
      var requests = 0;
      final noAvatar = TwitchBadgeService(
        client: http_testing.MockClient((_) async {
          requests++;
          return http.Response(
            '{"data":[{"id":"1234","login":"forsen"}]}',
            200,
          );
        }),
      );
      addTearDown(noAvatar.close);
      final auth = TwitchAuth()..accessToken = 'fake-token';
      for (var i = 0; i < 5; i++) {
        await noAvatar.fetchChannelAvatar(auth, '1234');
      }
      expect(requests, 1, reason: 'login resolves without an avatar');
      expect(noAvatar.resolveChannelLogin('1234'), 'forsen');
    });
  });

  group('RecentMessagesService', () {
    const privmsgLine =
        '@rm-received-ts=1566417979914;historical=1;id=3c33033a;'
        'display-name=Alice;color=#9ACD32;user-id=42239452 '
        ':alice!alice@alice.tmi.twitch.tv PRIVMSG #test :hello world';

    http.Response okBody() => http.Response(
      jsonEncode({
        'messages': [privmsgLine],
        'error': null,
        'error_code': null,
      }),
      200,
    );

    const staleLine =
        '@rm-received-ts=1566417979914;historical=1;id=aaaaaaaa;'
        'display-name=Alice;color=#9ACD32;user-id=42239452 '
        ':alice!alice@alice.tmi.twitch.tv PRIVMSG #test :stale message';
    const freshLine =
        '@rm-received-ts=1766417979914;historical=1;id=bbbbbbbb;'
        'display-name=Alice;color=#9ACD32;user-id=42239452 '
        ':alice!alice@alice.tmi.twitch.tv PRIVMSG #test :fresh message';

    http.Response notJoinedBody(String line) => http.Response(
      jsonEncode({
        'messages': [line],
        'error':
            'The bot is currently not joined to this channel '
            '(in progress or failed previously)',
        'error_code': 'channel_not_joined',
      }),
      200,
    );

    group('error handling', () {
      test(
        '200 with channel_not_joined still parses whatever history exists',
        () async {
          final calls = <Uri>[];
          final service = RecentMessagesService(
            config: RecentMessagesConfig(mode: RecentMessagesMode.robotty),
            client: MockClient((request) async {
              calls.add(request.url);
              return http.Response(
                jsonEncode({
                  'messages': [privmsgLine],
                  'error':
                      'The bot is currently not joined to this channel '
                      '(in progress or failed previously)',
                  'error_code': 'channel_not_joined',
                }),
                200,
              );
            }),
          );

          final messages = await service.fetchRecent('test');

          expect(
            calls,
            hasLength(1),
            reason: 'single-provider mode: informational error, no mirror',
          );
          expect(messages, hasLength(1));
          expect(messages.single.text, 'hello world');
        },
      );

      test('falls back to the mirror when the primary is not joined', () async {
        final calls = <Uri>[];
        final notices = <RecentMessagesFallback>[];
        final service = RecentMessagesService(
          client: MockClient((request) async {
            calls.add(request.url);
            if (request.url.host.contains('robotty')) {
              return notJoinedBody(staleLine);
            }
            return http.Response(
              jsonEncode({
                'messages': [freshLine],
                'error': null,
                'error_code': null,
              }),
              200,
            );
          }),
        )..fallbackNotices.add(notices.add);

        final messages = await service.fetchRecent('test');

        expect(calls, hasLength(2));
        expect(calls[0].host, contains('robotty'));
        expect(calls[1].host, contains('zneix'));
        expect(messages.single.text, 'fresh message');
        expect(notices, [(channel: 'test', provider: 'Zneix')]);
      });

      test('fallback notice waits for recovery and does not repeat', () async {
        var primaryHealthy = false;
        final notices = <RecentMessagesFallback>[];
        final service = RecentMessagesService(
          client: MockClient((request) async {
            if (request.url.host.contains('robotty')) {
              return primaryHealthy ? okBody() : http.Response('down', 503);
            }
            return okBody();
          }),
        )..fallbackNotices.add(notices.add);

        await service.fetchRecent('test');
        await service.fetchRecent('test');
        expect(notices, hasLength(1));

        primaryHealthy = true;
        await service.fetchRecent('test');
        primaryHealthy = false;
        await service.fetchRecent('test');
        expect(notices, hasLength(2));
      });

      test('all providers failing posts no fallback notice', () async {
        final notices = <RecentMessagesFallback>[];
        final service = RecentMessagesService(
          client: MockClient((_) async => http.Response('down', 503)),
        )..fallbackNotices.add(notices.add);

        await expectLater(
          service.fetchRecent('test'),
          throwsA(isA<RecentMessagesException>()),
        );
        expect(notices, isEmpty);
      });

      test('falls back to the mirror when the primary is empty', () async {
        final service = RecentMessagesService(
          client: MockClient((request) async {
            if (request.url.host.contains('robotty')) {
              return http.Response(
                jsonEncode({
                  'messages': <String>[],
                  'error': 'not joined',
                  'error_code': 'channel_not_joined',
                }),
                200,
              );
            }
            return okBody();
          }),
        );
        expect((await service.fetchRecent('test')).single.text, 'hello world');
      });

      test('falls back when a 200 response has no messages list', () async {
        final calls = <Uri>[];
        final service = RecentMessagesService(
          client: MockClient((request) async {
            calls.add(request.url);
            if (request.url.host.contains('robotty')) {
              return http.Response('{}', 200);
            }
            return okBody();
          }),
        );

        final messages = await service.fetchRecent('test');

        expect(calls, hasLength(2));
        expect(calls[1].host, contains('zneix'));
        expect(messages.single.text, 'hello world');
      });

      test('skips junk entries without dropping the history batch', () async {
        final service = RecentMessagesService(
          config: RecentMessagesConfig(mode: RecentMessagesMode.robotty),
          client: MockClient(
            (_) async => http.Response(
              jsonEncode({
                'messages': [privmsgLine, 42, freshLine],
                'error': null,
                'error_code': null,
              }),
              200,
            ),
          ),
        );

        final messages = await service.fetchRecent('test');

        expect(messages.map((m) => m.text), ['hello world', 'fresh message']);
      });

      test(
        'returns the freshest stale history when no provider is joined',
        () async {
          Future<List<TwitchMessage>> fetchWith({
            required String robottyLine,
            required String zneixLine,
          }) async {
            final service = RecentMessagesService(
              client: MockClient((request) async {
                if (request.url.host.contains('robotty')) {
                  return notJoinedBody(robottyLine);
                }
                return notJoinedBody(zneixLine);
              }),
            );
            return service.fetchRecent('test');
          }

          expect(
            (await fetchWith(
              robottyLine: staleLine,
              zneixLine: freshLine,
            )).single.text,
            'fresh message',
          );
          expect(
            (await fetchWith(
              robottyLine: freshLine,
              zneixLine: staleLine,
            )).single.text,
            'fresh message',
          );
        },
      );

      test('keeps the longer stale batch when newest times tie', () async {
        String line(int i) =>
            '@rm-received-ts=1766417979914;historical=1;id=${i.toString().padLeft(8, '0')};'
            'display-name=Alice;color=#9ACD32;user-id=42239452 '
            ':alice!alice@alice.tmi.twitch.tv PRIVMSG #test :stale $i';
        final service = RecentMessagesService(
          client: MockClient((request) async {
            final count = request.url.host.contains('robotty') ? 20 : 80;
            return http.Response(
              jsonEncode({
                'messages': [for (var i = 0; i < count; i++) line(i)],
                'error': 'not joined',
                'error_code': 'channel_not_joined',
              }),
              200,
            );
          }),
        );

        final messages = await service.fetchRecent('test');

        expect(messages, hasLength(80));
        expect(messages.any((m) => m.text == 'stale 79'), isTrue);
      });

      test('skips the mirror when the primary is joined', () async {
        final calls = <Uri>[];
        final service = RecentMessagesService(
          client: MockClient((request) async {
            calls.add(request.url);
            if (request.url.host.contains('zneix')) {
              fail('zneix should not be queried when robotty is joined');
            }
            return okBody();
          }),
        );

        final messages = await service.fetchRecent('test');

        expect(calls, hasLength(1));
        expect(calls.single.host, contains('robotty'));
        expect(messages.single.text, 'hello world');
      });

      test(
        'maps definitive channel errors without trying the mirror',
        () async {
          const cases = [
            (
              400,
              'invalid_channel_login',
              'Invalid channel login `this_is_wrong`',
              'this_is_wrong',
              'Invalid channel name',
            ),
            (
              403,
              'channel_ignored',
              'The channel login `x` is excluded from this service',
              'x',
              'History unavailable: channel excluded from the history service',
            ),
          ];
          for (final (status, code, error, channel, message) in cases) {
            final calls = <Uri>[];
            final service = RecentMessagesService(
              client: MockClient((request) async {
                calls.add(request.url);
                return http.Response(
                  jsonEncode({
                    'status': status,
                    'error': error,
                    'error_code': code,
                  }),
                  status,
                );
              }),
            );

            await expectLater(
              service.fetchRecent(channel),
              throwsA(
                isA<RecentMessagesException>()
                    .having((e) => e.message, 'message', message)
                    .having((e) => e.definitive, 'definitive', isTrue),
              ),
              reason: 'code: $code',
            );
            expect(calls, hasLength(1), reason: 'definitive error: no mirror');
          }
        },
      );

      test(
        'fails over when the primary is blocked without an api code',
        () async {
          final calls = <Uri>[];
          final service = RecentMessagesService(
            client: MockClient((request) async {
              calls.add(request.url);
              if (request.url.host.contains('robotty')) {
                // A proxy or region block: HTML, no API error code.
                return http.Response('<html>Forbidden</html>', 403);
              }
              return http.Response(
                jsonEncode({
                  'messages': [freshLine],
                  'error': null,
                  'error_code': null,
                }),
                200,
              );
            }),
          );

          final messages = await service.fetchRecent('test');

          expect(calls, hasLength(2));
          expect(calls[1].host, contains('zneix'));
          expect(messages.single.text, 'fresh message');
        },
      );

      test('a 200 error with a partial batch still tries the mirror', () async {
        final calls = <Uri>[];
        final service = RecentMessagesService(
          client: MockClient((request) async {
            calls.add(request.url);
            if (request.url.host.contains('robotty')) {
              return http.Response(
                jsonEncode({
                  'messages': [staleLine],
                  'error': 'Something went wrong',
                  'error_code': 'some_new_code',
                }),
                200,
              );
            }
            return http.Response(
              jsonEncode({
                'messages': [freshLine],
                'error': null,
                'error_code': null,
              }),
              200,
            );
          }),
        );

        final messages = await service.fetchRecent('test');

        expect(calls, hasLength(2), reason: 'a coded 200 is not a clean batch');
        expect(calls[1].host, contains('zneix'));
        expect(messages.single.text, 'fresh message');
      });

      test(
        'falls back on server errors and fails clean when all fail',
        () async {
          final fallback = RecentMessagesService(
            client: MockClient((request) async {
              if (request.url.host.contains('robotty')) {
                return http.Response(
                  jsonEncode({
                    'status': 500,
                    'status_message': 'Internal Server Error',
                    'error': 'Internal Server Error',
                    'error_code': 'internal_server_error',
                  }),
                  500,
                );
              }
              return okBody();
            }),
          );

          final messages = await fallback.fetchRecent('test');
          expect(messages.single.text, 'hello world');

          final generic = RecentMessagesService(
            client: MockClient(
              (_) async => http.Response(
                jsonEncode({'error_code': 'something_new'}),
                503,
              ),
            ),
          );

          // 503 is not definitive: the mirror also fails, surfacing the generic
          // message from whichever attempt threw last.
          await expectLater(
            generic.fetchRecent('test'),
            throwsA(
              isA<RecentMessagesException>().having(
                (e) => e.message,
                'message',
                'Failed to load chat history',
              ),
            ),
          );
        },
      );
    });

    group('provider modes', () {
      test(
        'queries only the selected provider in single provider modes',
        () async {
          final robottyCalls = <Uri>[];
          final robotty = RecentMessagesService(
            config: RecentMessagesConfig(mode: RecentMessagesMode.robotty),
            client: MockClient((request) async {
              robottyCalls.add(request.url);
              return http.Response('internal error', 500);
            }),
          );
          await expectLater(
            robotty.fetchRecent('test'),
            throwsA(isA<RecentMessagesException>()),
          );
          expect(robottyCalls, hasLength(1));
          expect(robottyCalls.single.host, contains('robotty'));

          final zneixCalls = <Uri>[];
          final zneix = RecentMessagesService(
            config: RecentMessagesConfig(mode: RecentMessagesMode.zneix),
            client: MockClient((request) async {
              zneixCalls.add(request.url);
              if (request.url.host.contains('robotty')) {
                fail('robotty should not be queried in zneix-only mode');
              }
              return okBody();
            }),
          );
          final zneixMessages = await zneix.fetchRecent('test');
          expect(zneixMessages.single.text, 'hello world');
          expect(zneixCalls, hasLength(1));
          expect(zneixCalls.single.host, contains('zneix'));

          final customCalls = <Uri>[];
          const customUrl = 'https://custom.example.com/api/v2/recent-messages';
          final custom = RecentMessagesService(
            config: RecentMessagesConfig(
              mode: RecentMessagesMode.custom,
              customUrl: customUrl,
            ),
            client: MockClient((request) async {
              customCalls.add(request.url);
              if (!request.url.toString().startsWith(customUrl)) {
                fail('only the custom URL should be queried');
              }
              return okBody();
            }),
          );
          final customMessages = await custom.fetchRecent('test');
          expect(customMessages.single.text, 'hello world');
          expect(customCalls, hasLength(1));
        },
      );

      // Shipped bug: the saved source read back as Auto after a restart.
      test('the saved source survives a reload', () async {
        const url = 'https://custom.example.com/api/v2/recent-messages';
        for (final saved in [
          RecentMessagesConfig(mode: RecentMessagesMode.zneix),
          RecentMessagesConfig(mode: RecentMessagesMode.custom, customUrl: url),
        ]) {
          SharedPreferences.setMockInitialValues({});
          await saved.toPrefs(await Prefs.load());
          final read = RecentMessagesConfig.fromPrefs(await Prefs.load());
          expect(read.mode, saved.mode, reason: saved.mode.name);
          expect(read.customUrl, saved.customUrl);
        }
      });
    });
  });
}
