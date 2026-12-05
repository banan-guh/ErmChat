import 'dart:async';

import 'package:flutter/foundation.dart';

import '../chat/channel/messages.dart' show SystemLine;
import '../chat/chat.dart';
import '../color_utils.dart' show Color;
import '../client/session.dart';
import '../eventsub/topics.dart';
import '../eventsub/transport/connection.dart';
import '../eventsub/transport/events.dart';
import '../irc/decode/decoder.dart' show IrcChatDecoder;
import '../irc/decode/events.dart' show IrcRoomStateEvent;
import '../irc/transport/events.dart';
import '../irc/transport/read.dart';
import '../irc/transport/write.dart';
import '../services/chat_channel_setup.dart';
import '../services/chat_liveness.dart';
import '../services/chat_readiness.dart';
import '../services/chat_sender.dart';
import '../services/seven_tv_event_client.dart';
import '../services/twitch_api.dart';
import '../services/twitch_auth.dart';
import '../services/twitch_oauth.dart';
import '../l10n/app_localizations.dart';
import '../util/log.dart';

/// Connection lifecycle: connect orchestration, socket status listeners,
/// watchdog, reconnect, token expiry and identity resolution.
class ChatLifecycle {
  ChatLifecycle({
    required this.irc,
    required this.ircRead,
    required this.readDecoder,
    required this.writeDecoder,
    required this.eventSub,
    required this.sevenTvClient,
    required this.twitchApi,
    required this.twitchAuth,
    required this.session,
    required this.chat,
    required this.readiness,
    required this.eventSubTopics,
    required this.sender,
    required this.channelSetup,
    required this.liveness,
    required this.connectionStateNotifier,
    required this.setupSubscriptions,
    required this.subscribeAll,
    required this.onModeratorKnown,
    required this.clearSelfBadges,
    required this.onSystemMessage,
    required this.onConnStatus,
    required this.onLoginExpired,
    required this.onReconnected,
    required this.strings,
  });

  final AppLocalizations Function() strings;
  final IrcService irc;
  final IrcReadService ircRead;
  final IrcChatDecoder readDecoder;
  final IrcChatDecoder writeDecoder;
  final EventSubService eventSub;
  final SevenTvEventClient? sevenTvClient;
  final TwitchApi twitchApi;
  final TwitchAuth twitchAuth;
  final Session session;
  final Chat chat;
  final ChatReadiness readiness;
  final EventSubTopics eventSubTopics;
  final ChatSender sender;
  final ChatChannelSetup channelSetup;
  final ChatLiveness liveness;
  final ValueNotifier<int> connectionStateNotifier;
  final void Function() setupSubscriptions;
  final void Function() subscribeAll;

  /// The account's mod role in a channel was just learned from USERSTATE.
  final void Function(String channel) onModeratorKnown;
  final void Function() clearSelfBadges;
  final void Function(
    String channel,
    String text, {
    Color? accent,
    String? messageId,
  })
  onSystemMessage;
  final void Function(String channel, SystemLine status) onConnStatus;
  final VoidCallback? onLoginExpired;
  final VoidCallback? onReconnected;

  _WriteEdge _writeEdge = _WriteEdge.fresh;
  // Guards the one-shot read-connect waiter below: connect() re-runs on
  // every auth change, and each call must not stack another broadcast
  // listener while the read socket stays down.
  bool _readConnectWaiterArmed = false;
  // Credentials the IRC sockets were last told to use. Compared against the
  // desired account on connect() so an account switch tears the sockets down
  // (an already-connected socket otherwise skips the reconnect).
  String? _lastIrcUsername;
  String? _lastIrcToken;
  bool _isConnecting = false;
  // Set when a connect() call is dropped by the re-entrancy guard above (e.g.
  // a login landing while a startup connect is still in-flight). Drained at
  // the end of the in-flight connect so the dropped credentials are honored.
  bool _connectRetryRequested = false;
  // The token already handled as expired, so both sockets and the validate
  // call report one death once. A new token re-arms it. The last
  // anonymous-vs-authed state makes the sockets actually tear down when
  // expiry flips us from authed to anonymous mid-session.
  String? _expiredToken;
  bool _lastIrcAnonymous = true;
  String? _lastValidatedToken;
  Timer? _tokenValidationTimer;
  static const _tokenValidationInterval = Duration(hours: 1);
  bool _disposed = false;

  StreamSubscription<EventSubStatus>? statusSub;
  StreamSubscription<IrcConnectionStatus>? ircStatusSub;
  StreamSubscription<IrcConnectionStatus>? ircReadStatusSub;
  StreamSubscription<void>? ircAuthFailedSub;
  StreamSubscription<void>? ircReadAuthFailedSub;
  StreamSubscription<IrcJoinFailureEvent>? _ircJoinFailedSub;
  StreamSubscription<String>? _ircJoinTimedOutSub;
  StreamSubscription<IrcRoomStateEvent>? _readRoomStateSub;
  StreamSubscription<IrcRoomStateEvent>? _writeRoomStateSub;
  StreamSubscription<(String, bool)>? _readSelfModSub;
  StreamSubscription<(String, bool)>? _writeSelfModSub;
  StreamSubscription<Map<String, dynamic>>? _revocationSub;

  Future<Map<String, dynamic>?>? _currentUserFetch;
  String? _currentUserFetchToken;

  /// Whether the read socket participates in readiness gating: yes for
  /// authenticated sessions, no for anonymous read-only sessions.
  bool get readExpected => !_lastIrcAnonymous;

  void dispose() {
    _disposed = true;
    _tokenValidationTimer?.cancel();
    _tokenValidationTimer = null;
    statusSub?.cancel();
    ircStatusSub?.cancel();
    ircReadStatusSub?.cancel();
    ircAuthFailedSub?.cancel();
    ircReadAuthFailedSub?.cancel();
    _ircJoinFailedSub?.cancel();
    _ircJoinTimedOutSub?.cancel();
    _readRoomStateSub?.cancel();
    _writeRoomStateSub?.cancel();
    _readSelfModSub?.cancel();
    _writeSelfModSub?.cancel();
    _revocationSub?.cancel();
  }

  Future<Map<String, dynamic>?> ensureCurrentUser(TwitchAuth auth) {
    // Keyed by token: a lookup still running for the previous credential must
    // not answer the account that replaced it.
    final tokenAtStart = auth.accessToken;
    final inflight = _currentUserFetch;
    if (inflight != null && _currentUserFetchToken == tokenAtStart) {
      return inflight;
    }
    // Attribute the resolution to the credential it was made with, so a late
    // result after an account switch is dropped along with its answer.
    final fetch = twitchApi.getCurrentUser(auth).then((user) {
      if (auth.accessToken != tokenAtStart || auth.isActiveExpired) return null;
      if (user != null) {
        auth.setUser(
          user['login'],
          user['id'],
          profileImageUrl: user['profile_image_url'],
          resolvedWithToken: tokenAtStart,
        );
      }
      return user;
    });
    _currentUserFetch = fetch;
    _currentUserFetchToken = tokenAtStart;
    return fetch.whenComplete(() {
      if (!identical(_currentUserFetch, fetch)) return;
      _currentUserFetch = null;
      _currentUserFetchToken = null;
    });
  }

  Future<void> _validateToken(TwitchAuth auth, String token) async {
    try {
      final outcome = await twitchApi.isolateErrors(() async {
        final result = await twitchApi.validateToken(auth);
        return (
          result: result,
          expired: result == null && twitchApi.lastErrorStatus == 401,
        );
      });
      if (_disposed || auth.accessToken != token || auth.isActiveExpired) {
        return;
      }
      final result = outcome.result;
      if (outcome.expired) _handleExpiredToken();
      if (result != null &&
          TwitchOAuth.missingScopes(result.scopes).isNotEmpty) {
        auth.markScopeStale();
      }
      // Only definitive outcomes stop the next startup validation.
      if (outcome.result != null || outcome.expired) {
        _lastValidatedToken = token;
      }
    } catch (_) {
      // Network error - proceed normally.
    }
  }

  /// Posts the per-channel "Connected" once, when the channel becomes fully
  /// usable. Called from whichever JOIN confirmation completes readiness.
  void _announceConnected(String channel) {
    if (!readiness.isChannelReady(channel)) return;
    if (readiness.acknowledgeConnected(channel)) {
      onConnStatus(channel, SystemLine.connected);
    }
  }

  /// Listens to the sockets and EventSub for joins, room state, status and
  /// auth failures. Each run replaces the previous listeners.
  void _listenToTransports() {
    // JOIN failures from the read socket are handled by the setup domain,
    // which tracks the notified set that ingestion's NOTICE suppression reads.
    _ircJoinFailedSub?.cancel();
    _ircJoinFailedSub = ircRead.onJoinFailed.listen((event) {
      if (_disposed) return;
      channelSetup.handleJoinFailed(event);
      if (readiness.noteJoinFailed(event.channel)) {
        connectionStateNotifier.value++;
      }
    });

    // A JOIN unconfirmed past the timeout stops the loading spinner and
    // posts one notice; the transport keeps retrying.
    _ircJoinTimedOutSub?.cancel();
    _ircJoinTimedOutSub = ircRead.onJoinTimedOut.listen((channel) {
      if (_disposed) return;
      channelSetup.handleJoinTimedOut(channel);
      if (readiness.noteJoinFailed(channel)) {
        connectionStateNotifier.value++;
      }
    });

    // The read socket is the sole JOINer: its ROOMSTATE resolves room status
    // (slow mode, followers-only, ...), confirms the JOIN, and drives
    // readiness.
    _readRoomStateSub?.cancel();
    _readRoomStateSub = readDecoder.onRoomState.listen((event) {
      if (_disposed) return;
      if (channelSetup.handleRoomState(event)) {
        final isNew = readiness.noteReadRoomState(event.channel);
        if (isNew) {
          if (readiness.isChannelReady(event.channel)) {
            _announceConnected(event.channel);
            connectionStateNotifier.value++;
          }
        }
      }
    });

    // The read socket is the sole JOINer. Write-side ROOMSTATE remains
    // accepted for tests that drive readiness through the write decoder.
    _writeRoomStateSub?.cancel();
    _writeRoomStateSub = writeDecoder.onRoomState.listen((event) {
      if (_disposed) return;
      channelSetup.handleRoomState(event);
      final isNew = readiness.noteWriteRoomState(event.channel);
      if (isNew) {
        if (readiness.isChannelReady(event.channel)) {
          _announceConnected(event.channel);
          connectionStateNotifier.value++;
        }
      }
    });

    // Mod grants and removals apply live: USERSTATE carries the role on
    // JOIN and after each own message (the write socket sees the latter),
    // and EventSub revokes moderator subscriptions on unmod.
    void onSelfModerator((String, bool) event) {
      if (_disposed) return;
      final known = eventSubTopics.isSelfModerator(event.$1);
      eventSubTopics.noteSelfModerator(event.$1, event.$2);
      // The join-time pin snapshot waits for this role, which USERSTATE may
      // report after the subscribe callback already ran.
      if (event.$2 && !known) onModeratorKnown(event.$1);
    }

    _readSelfModSub?.cancel();
    _readSelfModSub = readDecoder.onSelfModerator.listen(onSelfModerator);
    _writeSelfModSub?.cancel();
    _writeSelfModSub = writeDecoder.onSelfModerator.listen(onSelfModerator);
    _revocationSub?.cancel();
    _revocationSub = eventSub.onRevocation.listen((subscription) {
      if (_disposed) return;
      eventSubTopics.handleRevocation(subscription);
    });

    // EventSub session lifecycle: subscriptions are session-scoped, so drop
    // moderation-channel state when the session dies (IRC fallback resumes)
    // and re-subscribe when a new session comes up (session_reconnect or
    // keepalive reconnect) - otherwise moderation and the broadcaster
    // widgets stay dead until the next IRC reconnect.
    statusSub?.cancel();
    statusSub = eventSub.onStatus.listen((status) {
      if (_disposed) return;
      if (status == EventSubStatus.disconnected ||
          status == EventSubStatus.connecting) {
        // Connecting clears too: session_reconnect/keepalive paths replace
        // the session inside connect() without emitting disconnected, so
        // without this the stale active sets would skip every resubscribe
        // on the new session (subs are session-scoped and die with it).
        eventSubTopics.clearSessionState();
      } else if (status == EventSubStatus.connected) {
        eventSubTopics.resubscribeEventSubChannels(chat.names);
      }
    });

    ircStatusSub?.cancel();
    ircStatusSub = irc.onStatus.listen((status) {
      if (_disposed) return;
      connectionStateNotifier.value++;
      if (status == IrcConnectionStatus.disconnected) {
        sender.voidPendingSends();
      }
      if (status == IrcConnectionStatus.connected && irc.isConnected) {
        readiness.noteWriteSocketConnected();
        // Edge-triggered: subscribeAll once per connect.
        if (_writeEdge != _WriteEdge.up) {
          final wasDown = _writeEdge == _WriteEdge.down;
          // Chat arrives on the read socket, so its recovery refills the
          // gap. The write edge only does it for an account swap, which
          // replaces the read socket without reporting an outage.
          if (_writeEdge == _WriteEdge.swapped) onReconnected?.call();
          _writeEdge = _WriteEdge.up;
          // Per-channel "Connected" waits for that channel's own JOIN
          // confirmation (see the ROOMSTATE listener) - a socket being up
          // says nothing about whether the channel can receive PRIVMSG.
          subscribeAll();
          // A write-only drop gets no read ROOMSTATE, so clear its stale
          // "Disconnected" here for channels the read side still holds.
          if (wasDown) {
            for (final channel in chat.names) {
              if (readiness.isChannelReady(channel) &&
                  readiness.acknowledgeConnected(channel)) {
                onConnStatus(channel, SystemLine.reconnected);
              }
            }
          }
        }
      }
      if (status == IrcConnectionStatus.disconnected &&
          (_writeEdge == _WriteEdge.fresh || _writeEdge == _WriteEdge.up)) {
        _writeEdge = _WriteEdge.down;
        readiness.resetForWriteDisconnect();
        // Failure state is per socket lifetime: the fresh socket runs its
        // own fast sweep, so it may legitimately fail (and re-announce)
        // again.
        channelSetup.resetJoinFailureState();
        for (final channel in chat.names) {
          onConnStatus(channel, SystemLine.disconnected);
        }
      }
    });

    // The read-only socket reconnects independently of the write socket. A
    // read-socket outage alone (DNS failure, server move) would otherwise be
    // invisible: chat freezes with no "Disconnected" (the write socket is
    // still fine) and no recovery notice. Surface it as an explicit status.
    // Its JOIN confirmations die with the socket, so the input gate must
    // re-lock and the frame must rebuild.
    ircReadStatusSub?.cancel();
    ircReadStatusSub = ircRead.onStatus.listen((status) {
      if (_disposed) return;
      if (status == IrcConnectionStatus.disconnected) {
        sender.voidPendingSends();
      }
      if (status == IrcConnectionStatus.connected &&
          readiness.noteReadSocketRecovered()) {
        // Chat arrives on this socket, so its outage is the gap to refill.
        // The per-channel row waits for its JOIN confirmation, which
        // _announceConnected resolves into a recovery row.
        onReconnected?.call();
        connectionStateNotifier.value++;
      } else if (status == IrcConnectionStatus.disconnected &&
          readiness.noteReadSocketDisconnected()) {
        connectionStateNotifier.value++;
        for (final channel in chat.names) {
          onConnStatus(channel, SystemLine.reconnecting);
        }
      }
    });

    // Arm the read requirement on its very first connect (not just
    // recoveries), so the pipe gate covers this session from the start.
    // Armed once: connect() re-runs on every auth change and must not
    // stack another waiter while the read socket stays down. The
    // controller closing on dispose completes with an error; ignore.
    if (!readiness.readEverConnected && !_readConnectWaiterArmed) {
      _readConnectWaiterArmed = true;
      unawaited(
        ircRead.onStatus
            .firstWhere((s) => s == IrcConnectionStatus.connected)
            .then((_) {
              _readConnectWaiterArmed = false;
              if (!_disposed && !readiness.readEverConnected) {
                readiness.noteReadSocketEverConnected();
                connectionStateNotifier.value++;
              }
            })
            .catchError((_) {
              _readConnectWaiterArmed = false;
            }),
      );
    }

    ircAuthFailedSub?.cancel();
    ircAuthFailedSub = irc.onAuthFailed.listen((_) {
      if (_disposed) return;
      _handleExpiredToken();
    });

    ircReadAuthFailedSub?.cancel();
    ircReadAuthFailedSub = ircRead.onAuthFailed.listen((_) {
      if (_disposed) return;
      _handleExpiredToken();
    });
  }

  Future<void> connect() async {
    if (_disposed) return;
    if (_isConnecting) {
      _connectRetryRequested = true;
      return;
    }
    _isConnecting = true;
    try {
      final auth = twitchAuth;

      setupSubscriptions();

      _listenToTransports();
      liveness.startWatchdog();
      sevenTvClient?.connect();

      // Use the cached account if available so cold start skips the Helix
      // user lookup entirely. An expired token stays anonymous until re-auth.
      final expired = auth.isActiveExpired;
      if (session.login == null &&
          !expired &&
          auth.login != null &&
          auth.userId != null) {
        session.apply(auth.login, userId: auth.userId);
      }

      // EventSub needs no credentials - connect it in parallel with the
      // current-user lookup. Only IRC needs the login, so the sockets wait
      // for the lookup but not for each other.
      var hasToken = auth.accessToken != null && !expired;

      // Validate the token on startup / credential change, off the critical
      // path: the IRC sockets below must not wait an HTTPS round trip for
      // this answer before joining. Only HTTP 401 counts as definitively
      // dead; network errors leave the token alone so offline users aren't
      // punished. A dead token flips to anonymous via _handleExpiredToken's
      // listener chain (notifyListeners -> connect rerun) or the IRC
      // login-failure NOTICE.
      final validatedToken = auth.accessToken;
      if (hasToken) {
        _tokenValidationTimer ??= Timer.periodic(_tokenValidationInterval, (_) {
          final currentAuth = twitchAuth;
          final token = currentAuth.accessToken;
          if (_disposed || token == null || currentAuth.isActiveExpired) {
            return;
          }
          unawaited(_validateToken(currentAuth, token));
        });
        if (_lastValidatedToken != validatedToken) {
          unawaited(_validateToken(auth, validatedToken!));
        }
      } else {
        _tokenValidationTimer?.cancel();
        _tokenValidationTimer = null;
      }

      final Future<void> eventSubFuture;
      if (hasToken) {
        // Replacing an existing EventSub session (account switch / re-auth):
        // its subscriptions are session-scoped and die with the socket, but
        // connect() suppresses the disconnected status that normally drops
        // this state. Clear it here so the new session's connected edge
        // resubscribes every channel instead of skipping "already
        // subscribed" ones.
        eventSubTopics.clearSessionState();
        // Skip sets reset here too when the identity already differs: the
        // post-lookup reset below runs after awaits, and a fast handshake
        // would otherwise resubscribe against the old account's rejections.
        // Best-effort (login may resolve below); the later reset re-checks.
        final preUsername = (session.login ?? auth.login)?.toLowerCase();
        if (_lastIrcUsername != preUsername ||
            _lastIrcToken != (auth.accessToken ?? 'anonymous')) {
          eventSubTopics.resetAccountScope();
        }
        eventSubFuture = eventSub.connect();
      } else {
        // Leaving authenticated mode: any live EventSub session belongs to
        // the departed account and would keep delivering moderation/widget
        // events. disconnect() emits status, which clears session-scoped
        // state via the listener below.
        if (eventSub.sessionId != null || eventSub.isConnected) {
          eventSub.disconnect();
        }
        eventSubFuture = Future<void>.value();
      }
      Future<Map<String, dynamic>?>? userFuture;
      if (session.login == null && hasToken) {
        userFuture = ensureCurrentUser(auth);
      }

      Map<String, dynamic>? currentUser;
      if (userFuture != null) {
        try {
          currentUser = await userFuture;
        } catch (_) {
          logDebug('[ChatConn] getCurrentUser failed');
        }
      }
      // The active credential changed while identity was resolving (an account
      // switch landed mid-connect). Abandon this pass so the stale result is
      // never applied and the old account's credentials never ride the new
      // token; the queued retry re-runs with the new account.
      if (auth.accessToken != validatedToken) return;
      if (auth.isActiveExpired) hasToken = false;
      if (currentUser != null && hasToken) {
        session.apply(currentUser['login'], userId: currentUser['id']);
        unawaited(eventSubTopics.subscribeWhispers());
      }

      // Account switch: an already-connected socket would skip the reconnect
      // and stay on the previous account. Tear the sockets down when the
      // desired account differs from what they were last told to use. Login
      // alone distinguishes accounts (the token always follows it); anonymous
      // mode is a distinct, stable state (null) so it doesn't flap.
      final desiredAnonymous = session.login == null || !hasToken;
      final desiredUsername = desiredAnonymous
          ? null
          : (session.login ?? auth.login)?.toLowerCase();
      final desiredToken = hasToken
          ? (auth.accessToken ?? 'anonymous')
          : 'anonymous';
      if (_lastIrcUsername != desiredUsername ||
          _lastIrcToken != desiredToken ||
          _lastIrcAnonymous != desiredAnonymous) {
        irc.disconnect(emitStatus: false);
        ircRead.disconnect(emitStatus: false);
        // 403 skip sets are account-scoped: a non-mod account's rejection
        // must not permanently disable moderation/widgets for a mod account
        // on the same channel after a switch.
        eventSubTopics.resetAccountScope();
        channelSetup.resetJoinFailureState();
        // The suppressed disconnect skips the status-listener cleanup, so the
        // switch drops per-session/per-account state here explicitly: old
        // JOIN confirmations must not gate sends, self badges and slow-mode/
        // timeout anchors belong to the old account, and duplicate-bypass
        // wire text must not carry across accounts.
        readiness.resetForAccountSwitch();
        clearSelfBadges();
        sender.clearAccountScope();
        // The queue belongs to the old account's moderation scope.
        for (final name in chat.names) {
          chat.channelFor(name)?.clearHeldModeration();
        }
        // The suppressed disconnect emits no status of its own, so bump
        // explicitly: the composer reads this to disable input and show
        // the connecting state at once.
        connectionStateNotifier.value++;
        // Make the new socket take the full connect edge (history backfill,
        // Helix re-subscriptions, Connected lines) even though no user-facing
        // disconnected status was emitted for this deliberate swap. Only for
        // an established prior session: a virgin cold start must keep its
        // ordinary first-connect semantics (no backfill, no reconnect).
        if (_lastIrcToken != null) _writeEdge = _WriteEdge.swapped;
      }

      if (session.login != null && hasToken) {
        // An authenticated session gets BOTH sockets; arming happens via
        // _lastIrcAnonymous below (readExpected = !anonymous), so the
        // handshake window counts as "read pending" instead of "read
        // absent" - no premature Connected, no early input unlock.
        try {
          await Future.wait([
            irc.connect(
              username: session.login!,
              accessToken: auth.accessToken!,
            ),
            ircRead.connect(
              username: session.login!,
              accessToken: auth.accessToken!,
            ),
          ]);
        } catch (e) {
          logDebug('IRC connect failed: $e');
        }
        _lastIrcUsername = session.login?.toLowerCase();
        _lastIrcToken = auth.accessToken;
        _lastIrcAnonymous = false;
      } else {
        // Read-only anonymous mode: Twitch accepts a justinfan NICK without
        // credentials, which still delivers chat (with the emotes tag) but
        // can't send messages or call Helix.
        try {
          await Future.wait([
            irc.connect(
              username: liveness.anonymousNick(1),
              accessToken: 'anonymous',
            ),
            ircRead.connect(
              username: liveness.anonymousNick(2),
              accessToken: 'anonymous',
              useProxy: false,
            ),
          ]);
        } catch (e) {
          logDebug('Anonymous IRC connect failed: $e');
        }
        _lastIrcUsername = null;
        _lastIrcToken = 'anonymous';
        _lastIrcAnonymous = true;
      }

      await eventSubFuture;
    } finally {
      _isConnecting = false;
      // A connect dropped by the re-entrancy guard (e.g. a login landing
      // while a startup connect is still in-flight) is re-run now that the
      // current connect finished, so the dropped credentials are honored
      // instead of the app staying on the previous (or anonymous) account
      // until a restart.
      if (!_disposed && _connectRetryRequested) {
        _connectRetryRequested = false;
        unawaited(connect());
      }
    }
  }

  /// Central handler for an expired/dead access token. Marks the active
  /// account expired, broadcasts a message to every open channel, and
  /// signals the snackbar. Later calls for the same token are no-ops, so
  /// the anonymous fallback swap does not re-arm a second report.
  void _handleExpiredToken() {
    final token = twitchAuth.accessToken;
    if (token == _expiredToken) return;
    _expiredToken = token;
    twitchAuth.markActiveExpired();
    session.apply(null);
    // Logged-out identity keeps no queue, and the dead token's subs will
    // not resolve it; IRC fallback resumes moderation echoes.
    for (final name in chat.names) {
      chat.channelFor(name)?.clearHeldModeration();
    }
    eventSubTopics.clearSessionState();
    for (final channel in chat.names) {
      onSystemMessage(channel, strings().loginExpiredInSettings);
    }
    onLoginExpired?.call();
  }
}

/// Where the write socket's connect edge stands. [swapped] is an account
/// swap's deliberate drop: the next connect backfills history.
enum _WriteEdge { fresh, up, down, swapped }
