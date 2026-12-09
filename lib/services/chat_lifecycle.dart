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

/// Connect orchestration, watchdog, reconnect, token expiry, identity.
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

  /// Mod role in a channel just learned from USERSTATE.
  final void Function(String channel) onModeratorKnown;
  final void Function() clearSelfBadges;
  final void Function(String channel, String text, {Color? accent, String? messageId}) onSystemMessage;
  final void Function(String channel, SystemLine status) onConnStatus;
  final VoidCallback? onLoginExpired;
  final VoidCallback? onReconnected;

  _WriteEdge _writeEdge = _WriteEdge.fresh;
  // One-shot read-connect waiter: connect() re-runs on auth change.
  bool _readConnectWaiterArmed = false;
  // Credentials last given to IRC sockets; a switch tears them down.
  String? _lastIrcUsername;
  String? _lastIrcToken;
  bool _isConnecting = false;
  // Set when the re-entrancy guard drops a connect(); drained at its end.
  bool _connectRetryRequested = false;
  // Token already reported expired; a new token re-arms it. Tracks
  // anonymous-vs-authed so expiry tears sockets down mid-session.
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

  /// Whether the read socket gates readiness: yes when authenticated.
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
    // Keyed by token so a stale lookup cannot answer a replaced account.
    final tokenAtStart = auth.accessToken;
    final inflight = _currentUserFetch;
    if (inflight != null && _currentUserFetchToken == tokenAtStart) {
      return inflight;
    }
    // Tied to its credential so a late result after a switch is dropped.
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
        return (result: result, expired: result == null && twitchApi.lastErrorStatus == 401);
      });
      if (_disposed || auth.accessToken != token || auth.isActiveExpired) {
        return;
      }
      final result = outcome.result;
      if (outcome.expired) _handleExpiredToken();
      if (result != null && TwitchOAuth.missingScopes(result.scopes).isNotEmpty) {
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

  /// Posts per-channel Connected once the channel is usable.
  void _announceConnected(String channel) {
    if (!readiness.isChannelReady(channel)) return;
    if (readiness.acknowledgeConnected(channel)) {
      onConnStatus(channel, SystemLine.connected);
    }
  }

  /// Listens to sockets and EventSub; each run replaces prior listeners.
  void _listenToTransports() {
    // JOIN failures handled by setup; ingestion reads its notified set.
    _ircJoinFailedSub?.cancel();
    _ircJoinFailedSub = ircRead.onJoinFailed.listen((event) {
      if (_disposed) return;
      channelSetup.handleJoinFailed(event);
      if (readiness.noteJoinFailed(event.channel)) {
        connectionStateNotifier.value++;
      }
    });

    // Unconfirmed JOIN stops the spinner with one notice; transport retries.
    _ircJoinTimedOutSub?.cancel();
    _ircJoinTimedOutSub = ircRead.onJoinTimedOut.listen((channel) {
      if (_disposed) return;
      channelSetup.handleJoinTimedOut(channel);
      if (readiness.noteJoinFailed(channel)) {
        connectionStateNotifier.value++;
      }
    });

    // Read socket is the sole JOINer: its ROOMSTATE confirms JOIN,
    // resolves room status and drives readiness.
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

    // Write ROOMSTATE accepted for tests driving readiness via write decoder.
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

    // USERSTATE carries mod role on JOIN and after own messages;
    // EventSub revokes subscriptions on unmod.
    void onSelfModerator((String, bool) event) {
      if (_disposed) return;
      final known = eventSubTopics.isSelfModerator(event.$1);
      eventSubTopics.noteSelfModerator(event.$1, event.$2);
      // Pin snapshot waits for this role; USERSTATE may arrive late.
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

    // EventSub subs are session-scoped: drop state when it dies and
    // re-subscribe on a new session.
    statusSub?.cancel();
    statusSub = eventSub.onStatus.listen((status) {
      if (_disposed) return;
      if (status == EventSubStatus.disconnected || status == EventSubStatus.connecting) {
        // Connecting clears too: reconnect paths swap sessions silently.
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
          // Write edge refills the gap only on an account swap.
          if (_writeEdge == _WriteEdge.swapped) onReconnected?.call();
          _writeEdge = _WriteEdge.up;
          // Connected waits for channel JOIN, not just socket up.
          subscribeAll();
          // Write-only drop gets no read ROOMSTATE; clear stale Disconnected.
          if (wasDown) {
            for (final channel in chat.names) {
              if (readiness.isChannelReady(channel) && readiness.acknowledgeConnected(channel)) {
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
        // Failure state is per socket lifetime, so a fresh socket may re-announce.
        channelSetup.resetJoinFailureState();
        for (final channel in chat.names) {
          onConnStatus(channel, SystemLine.disconnected);
        }
      }
    });

    // Read socket reconnects alone; surface its lone outage explicitly or
    // chat freezes with no status. Its JOINs die with it, so re-lock input.
    ircReadStatusSub?.cancel();
    ircReadStatusSub = ircRead.onStatus.listen((status) {
      if (_disposed) return;
      if (status == IrcConnectionStatus.disconnected) {
        sender.voidPendingSends();
      }
      if (status == IrcConnectionStatus.connected && readiness.noteReadSocketRecovered()) {
        // Read socket owns chat, so its outage is the gap to refill.
        onReconnected?.call();
        connectionStateNotifier.value++;
      } else if (status == IrcConnectionStatus.disconnected && readiness.noteReadSocketDisconnected()) {
        connectionStateNotifier.value++;
        for (final channel in chat.names) {
          onConnStatus(channel, SystemLine.reconnecting);
        }
      }
    });

    // Arm the read requirement on first connect; armed once, ignore dispose error.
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

      // Cached account skips the Helix lookup; expired stays anonymous. Auth
      // owns the active account, so a session left on another login follows it
      // before any socket dials or a connect row names the old user.
      final expired = auth.isActiveExpired;
      final authLogin = auth.login;
      final sessionLogin = session.login;
      if (!expired && authLogin != null) {
        final changed = sessionLogin != null && sessionLogin.toLowerCase() != authLogin.toLowerCase();
        // A stale session follows auth even without a resolved user id; a
        // cold session waits for one so the Helix lookup can fill it.
        if (changed || (sessionLogin == null && auth.userId != null)) {
          session.apply(authLogin, userId: auth.userId);
        }
      }

      // EventSub needs no credentials: connects in parallel; only IRC waits.
      var hasToken = auth.accessToken != null && !expired;

      // Validates off the critical path so IRC joins without waiting for
      // HTTPS. Only 401 counts as dead; network errors keep the token.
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
        // New EventSub session: subs died with the socket, so clear here
        // to resubscribe every channel instead of skipping known ones.
        eventSubTopics.clearSessionState();
        // Reset skip sets when identity already differs; post-lookup reset re-checks.
        final preUsername = (session.login ?? auth.login)?.toLowerCase();
        if (_lastIrcUsername != preUsername || _lastIrcToken != (auth.accessToken ?? 'anonymous')) {
          eventSubTopics.resetAccountScope();
        }
        eventSubFuture = eventSub.connect();
      } else {
        // Leaving auth mode: live EventSub belongs to the departed account.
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
      // Credential changed mid-connect; abandon the pass so stale results drop.
      if (auth.accessToken != validatedToken) return;
      if (auth.isActiveExpired) hasToken = false;
      if (currentUser != null && hasToken) {
        session.apply(currentUser['login'], userId: currentUser['id']);
        unawaited(eventSubTopics.subscribeWhispers());
      }

      // Account switch: tear down sockets still on the previous account.
      // Login distinguishes accounts; null is stable anonymous.
      final desiredAnonymous = session.login == null || !hasToken;
      final desiredUsername = desiredAnonymous ? null : (session.login ?? auth.login)?.toLowerCase();
      final desiredToken = hasToken ? (auth.accessToken ?? 'anonymous') : 'anonymous';
      if (_lastIrcUsername != desiredUsername ||
          _lastIrcToken != desiredToken ||
          _lastIrcAnonymous != desiredAnonymous) {
        irc.disconnect(emitStatus: false);
        ircRead.disconnect(emitStatus: false);
        // Skip sets are account-scoped: rejection as non-mod must not stick.
        eventSubTopics.resetAccountScope();
        channelSetup.resetJoinFailureState();
        // Suppressed disconnect skips cleanup, so drop session state here.
        // JOIN confirmations must not gate sends, badges and slow-mode
        // anchors belong to the old account, and bypass text must not cross
        // accounts.
        readiness.resetForAccountSwitch();
        clearSelfBadges();
        sender.clearAccountScope();
        // The queue belongs to the old account's moderation scope.
        for (final name in chat.names) {
          chat.channelFor(name)?.clearHeldModeration();
        }
        // Suppressed disconnect emits no status, so bump for the composer.
        connectionStateNotifier.value++;
        // New socket takes the full connect edge; cold start keeps first-connect semantics.
        if (_lastIrcToken != null) _writeEdge = _WriteEdge.swapped;
      }

      if (session.login != null && hasToken) {
        // Authed session gets both sockets; handshake counts as read pending.
        try {
          await Future.wait([
            irc.connect(username: session.login!, accessToken: auth.accessToken!),
            ircRead.connect(username: session.login!, accessToken: auth.accessToken!),
          ]);
        } catch (e) {
          logDebug('IRC connect failed: $e');
        }
        _lastIrcUsername = session.login?.toLowerCase();
        _lastIrcToken = auth.accessToken;
        _lastIrcAnonymous = false;
      } else {
        // Anonymous justinfan NICK reads chat but cannot send or call Helix.
        try {
          await Future.wait([
            irc.connect(username: liveness.anonymousNick(1), accessToken: 'anonymous'),
            ircRead.connect(username: liveness.anonymousNick(2), accessToken: 'anonymous', useProxy: false),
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
      // Re-run a connect dropped by the guard so its credentials are honored.
      if (!_disposed && _connectRetryRequested) {
        _connectRetryRequested = false;
        unawaited(connect());
      }
    }
  }

  /// Handles an expired token: marks it, notifies channels, signals UI. Once per token.
  void _handleExpiredToken() {
    final token = twitchAuth.accessToken;
    if (token == _expiredToken) return;
    _expiredToken = token;
    twitchAuth.markActiveExpired();
    session.apply(null);
    // Logged-out identity keeps no queue; IRC fallback resumes echoes.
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

/// Write socket connect edge; swapped is a deliberate account-swap drop.
enum _WriteEdge { fresh, up, down, swapped }
