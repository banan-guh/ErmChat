import 'dart:async';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../util/connectivity.dart';
import '../../util/data_usage.dart';
import '../join_rate_limiter.dart';
import '../../util/constants.dart';
import '../../util/log.dart';
import '../../util/socket_loop.dart';
import '../message.dart';
import 'events.dart';

/// A single Twitch IRC connection. One instance per socket (write + read);
/// both share this class and differ only in [role].
///
/// The whole lifecycle, initial connect and every reconnect, is one
/// [SocketLoop] run. [connect] starts it; a failure backs off (1s/2s/4s/8s
/// capped, retrying forever) and retries inside that run. A new
/// [connect]/[forceReconnect]/[disconnect] replaces or ends the run, so
/// exactly one can open a socket at a time.
abstract class IrcConnection {
  static const _wsUrl = 'wss://irc-ws.chat.twitch.tv:443';
  // DankChat-style backoff: delays are 1s, 2s, 4s, then capped at 8s,
  // retrying forever (no give-up). The cap is the max attempt used for the
  // delay calculation.
  static const _maxReconnectDelayAttempts = 4;
  // Twitch IRC keepalive: PING every ~60s. Answering the server's own PINGs
  // is the only strict requirement; the client-side PING keeps the TCP path
  // warm (mobile NATs drop idle connections silently) and detects a dead
  // socket within ~90s instead of the OS's 5-10 minute blind spot.
  static const _pingInterval = Duration(seconds: 60);
  static const _pongTimeout = Duration(seconds: 5);
  // How long a keepalive PING may go unanswered before we declare the
  // connection dead and reconnect.
  static const _keepalivePongTimeout = Duration(seconds: 30);
  // Upper bound on the connect handshake. Without it a reconnect over a dead
  // network can hang forever while the loop waits on an attempt.
  static const _connectTimeout = Duration(seconds: 10);
  // JOIN pacing: Twitch throttles connections that fire JOINs too fast, so
  // every JOIN goes through a token bucket. The bucket is shared between
  // sockets when the app wires them to one [JoinRateLimiter] (see HomeScreen);
  // standalone instances fall back to a private bucket. Each channel is a
  // single read-socket JOIN.
  static const _joinPumpInterval = Duration(seconds: 3);
  // ROOMSTATE echoes a processed JOIN; a channel that hasn't confirmed within
  // this window is re-sent (up to a few rounds, then we stop nagging).
  static const _joinConfirmInterval = Duration(seconds: 10);
  static const _joinSweepMaxRounds = 4;
  // A JOIN still unconfirmed this long after its first send is reported once
  // through [onJoinTimedOut]; the sweep and slow retry keep going regardless.
  static const _joinTimeout = Duration(seconds: 10);

  final ConnectivityService? connectivityService;
  final IrcSocketRole role;

  /// Proxy URL override for the read socket. Null keeps the direct Twitch
  /// connection. The write socket never sets this.
  final String? wsUrlOverride;

  /// Whether the current connect goes through [wsUrlOverride]. The proxy
  /// rejects anonymous nicks, so anonymous connects stay direct.
  bool _viaProxy = false;

  /// Whether this run asked for the proxy. When the proxy can't be reached
  /// the run dials Twitch instead, and goes back to the proxy on the first
  /// reconnect after [_proxyRetryAt].
  bool _proxyWanted = false;
  int _proxyFailures = 0;
  DateTime? _proxyRetryAt;
  static const _proxyFailuresBeforeFallback = 2;
  static const _proxyRetryAfter = Duration(minutes: 10);

  /// Shared JOIN pacing. When the app wires both sockets to one limiter,
  /// their combined JOIN rate stays inside Twitch's command budget; a null
  /// injection falls back to a private bucket with identical semantics.
  final JoinRateLimiter? _injectedJoinBudget;
  JoinRateLimiter? _joinBudgetInstance;

  /// True while the lazily-created private bucket exists: it must be torn
  /// down with this connection so its pump timer cannot leak.
  bool get _joinBudgetIsPrivate => _injectedJoinBudget == null;

  JoinRateLimiter get _joinBudget =>
      _injectedJoinBudget ??
      (_joinBudgetInstance ??= JoinRateLimiter(
        pumpInterval: _joinPumpInterval,
      ));

  WebSocketChannel? channel;
  String? username;
  String? token;

  late final _loop = SocketLoop(
    name: debugPrefix,
    attempt: _attempt,
    backoff: (failures) {
      final capped = failures.clamp(1, _maxReconnectDelayAttempts);
      return applyReconnectJitter(Duration(seconds: 1 << (capped - 1)));
    },
    connectivity: connectivityService,
    onNetworkRegained: _handleNetworkRegained,
    connectTimeout: _connectTimeout,
  );

  bool _disposed = false;
  bool _awaitingPong = false;
  bool _fatalAuth = false;
  // In-flight liveness probes (checkAlive), keyed by the PING token each one
  // sends; a PONG is only accepted for the exact token it echoes.
  final _pingAwaiters = <String, Completer<bool>>{};
  int _pingSeq = 0;
  final _channels = <String>{};
  // Channels whose JOIN was sent but not yet confirmed: Twitch may silently
  // drop JOINs fired in a burst right after connect, so anything the server
  // hasn't echoed back as ROOMSTATE gets re-sent by the sweep.
  final _joinPending = <String>{};
  // Channels the server confirmed via ROOMSTATE for this socket.
  final _joinConfirmed = <String>{};
  // One timer per channel from its first JOIN on this socket, cancelled by the
  // confirmation, part, or teardown. Channels that already timed out do not
  // restart it, so retries never re-report.
  final _joinTimeoutTimers = <String, Timer>{};
  final _joinTimedOut = <String>{};
  Timer? _joinSweepTimer;
  int _joinSweepRound = 0;
  // Channels the server explicitly refused (msg_channel_suspended). Excluded
  // from every sweep/retry for this socket's lifetime: re-JOINing would only
  // repeat the failure notice.
  final _joinFailed = <String>{};
  // Slow retry loop after the fast sweep gave up: keeps trying the unconfirmed
  // JOINs at a low rate for a bounded window, then goes silent. A nonexistent
  // channel never confirms, so this only bounds the probing; the socket dying
  // tears it down anyway and the fresh socket restarts the fast sweep.
  Timer? _joinRetryTimer;
  static const _joinRetryInterval = Duration(seconds: 60);
  static const _joinRetryMaxAttempts = 5;
  int _joinRetryAttempt = 0;

  StreamSubscription<dynamic>? _streamSub;
  Timer? _pingTimer;
  Timer? _pongTimer;
  // Completes when the serving socket dies; awaited by _attempt so the loop
  // knows the attempt is over.
  Completer<_DeathReason>? _socketDeath;

  final _statusController = StreamController<IrcConnectionStatus>.broadcast(
    sync: true,
  );

  Stream<IrcConnectionStatus> get onStatus => _statusController.stream;
  bool get isConnected => channel != null;

  /// Down, but the loop is already dialing or waiting to retry.
  bool get isReconnecting => !isConnected && _loop.running;

  /// The current attempt is still waiting for its handshake.
  bool get isDialing => _loop.dialing;

  /// The login was rejected and no retry can help until credentials change.
  bool get hasFatalAuth => _fatalAuth;

  final _joinFailedController = StreamController<IrcJoinFailureEvent>.broadcast(
    sync: true,
  );

  /// Emits channels whose JOIN permanently failed for this socket: an explicit
  /// [JoinFailureReason.suspended] notice, or [JoinFailureReason.noResponse]
  /// after the fast sweep exhausted its rounds. Emitted once per channel per
  /// socket lifetime; a later ROOMSTATE confirmation supersedes it.
  Stream<IrcJoinFailureEvent> get onJoinFailed => _joinFailedController.stream;

  final _joinTimedOutController = StreamController<String>.broadcast(
    sync: true,
  );

  /// Emits a channel whose first JOIN went unconfirmed for [_joinTimeout],
  /// once per channel per socket lifetime. Retries continue; a later
  /// ROOMSTATE confirms the channel as usual.
  Stream<String> get onJoinTimedOut => _joinTimedOutController.stream;

  final _ircMessageController = StreamController<IrcMessage>.broadcast(
    sync: true,
  );

  /// Raw frames the transport does not consume itself. The decode layer
  /// subscribes and lifts typed events out of them.
  Stream<IrcMessage> get onIrcMessage => _ircMessageController.stream;

  final _authFailedController = StreamController<void>.broadcast();

  /// Emits when Twitch rejects the login (dead token). A connection outcome,
  /// so it stays on the transport alongside [signalFatalAuthFailure].
  Stream<void> get onAuthFailed => _authFailedController.stream;

  String get debugPrefix;

  IrcConnection({
    this.connectivityService,
    this.role = IrcSocketRole.write,
    JoinRateLimiter? joinBudget,
    this.wsUrlOverride,
  }) : _injectedJoinBudget = joinBudget {
    // Register eagerly: units must know about BOTH sockets from birth, so a
    // write-side dispatch that wins the handshake race leaves the unit
    // resident holding the read role in its original slot (instead of
    // completing immediately and pushing the read join to the back of the
    // queue when the read socket's handshake lands later).
    _injectedJoinBudget?.registerHandler(role, sendJoinNowBatch);
  }

  /// Emits a status event, no-oping after [dispose] so a racing connect or
  /// reconnect can never throw on the closed controller.
  void _emitStatus(IrcConnectionStatus status) {
    if (_disposed) return;
    _statusController.add(status);
  }

  /// Starts the connection loop. Returns a future that completes once the
  /// first attempt has settled (connected or failed); the loop keeps running
  /// in the background, backing off and retrying until an explicit
  /// [disconnect]/[dispose] (or a new [connect]) supersedes it.
  Future<void> connect({
    required String username,
    required String accessToken,
    bool useProxy = true,
  }) {
    if (_disposed) return Future.value();
    final nextUsername = username.toLowerCase();
    final credentialsChanged =
        this.username != null &&
        (this.username != nextUsername || token != accessToken);
    if (isConnected) {
      if (!credentialsChanged) return Future.value();
      // The live socket is authenticated as the previous account. Drop it
      // first, otherwise the early return would let the bookkeeping claim the
      // new credentials while the old socket stays up.
      _loop.stop();
      _disconnect();
      _signalDeath(_DeathReason.closed);
      _emitStatus(IrcConnectionStatus.disconnected);
    }
    this.username = nextUsername;
    token = accessToken;
    _proxyWanted = useProxy && wsUrlOverride != null;
    _proxyFailures = 0;
    _route(viaProxy: _proxyWanted);
    _fatalAuth = false;
    return _loop.start();
  }

  /// One connection: dials, serves the socket until it dies, and says how.
  Future<SocketEnd> _attempt(SocketRun run) async {
    if (_proxyWanted && !_viaProxy && !clock.now().isBefore(_proxyRetryAt!)) {
      _proxyFailures = 0;
      _route(viaProxy: true);
    }
    _emitStatus(IrcConnectionStatus.connecting);
    WebSocketChannel? newChannel;
    try {
      newChannel = await openChannel();
      await run.ready(newChannel);
      // Only claim the socket once the handshake completed; isConnected
      // must stay false while the connection is still being established,
      // otherwise the type bar hint flashes "connected" during the attempt.
      channel = newChannel;
      run.opened();

      final death = Completer<_DeathReason>();
      _socketDeath = death;
      _streamSub = channel!.stream.listen(
        (raw) => _handleLine(raw as String),
        onError: (e) {
          logDebug('$debugPrefix stream error: $e');
          _signalDeath(_DeathReason.error);
        },
        onDone: () {
          logDebug(
            '$debugPrefix stream closed '
            '(code: ${channel?.closeCode}, reason: ${channel?.closeReason})',
          );
          _signalDeath(_DeathReason.closed);
        },
      );
      // A dead write half can stay invisible on the inbound stream: NAT
      // rebinds and idle evictions black-hole sends without a FIN. Watch
      // sink.done so the socket is not reported healthy while writes vanish.
      unawaited(
        channel!.sink.done.then(
          (_) {
            logDebug('$debugPrefix sink closed');
            if (!death.isCompleted) _signalDeath(_DeathReason.closed);
          },
          onError: (Object e) {
            logDebug('$debugPrefix sink error: $e');
            if (!death.isCompleted) _signalDeath(_DeathReason.error);
          },
        ),
      );

      sendLine('CAP REQ :twitch.tv/tags twitch.tv/commands');
      sendLine('PASS oauth:$token');
      sendLine('NICK $username');
      JankLog.note('$debugPrefix connected');
      // Route the re-JOINs through the limiter: a burst of JOINs right
      // after connect is exactly what Twitch drops. The ROOMSTATE sweep
      // re-sends anything the server never confirmed.
      // A fresh socket genuinely needs every channel re-joined (its confirm
      // set was cleared on disconnect): force past completion-memory so a
      // bounce cannot skip re-joins, while live-socket duplicate joins
      // stay suppressed.
      for (final channelName in _channels) {
        _queueJoin(channelName, force: true);
      }
      _startJoinSweep();

      _emitStatus(IrcConnectionStatus.connected);
      _proxyFailures = 0;
      _startPingTimer();

      // Serve until the socket dies (error, close, server RECONNECT, PONG
      // timeout or an explicit disconnect).
      final deathReason = await death.future;
      // A disconnect or restart already tore this socket down, and the
      // next run may own `channel` by now.
      if (!run.live) return SocketEnd.dropped;
      // Clear the socket before the status event so listeners that rebuild
      // on it (e.g. the type bar hint) don't briefly show "connected".
      _disconnect();
      _emitStatus(IrcConnectionStatus.disconnected);
      return switch (deathReason) {
        _DeathReason.authFailed => SocketEnd.fatal,
        _DeathReason.reconnect => SocketEnd.reconnectNow,
        _DeathReason.error || _DeathReason.closed => SocketEnd.dropped,
      };
    } catch (e) {
      logDebug('$debugPrefix connect error: $e');
      // A failed attempt must not leave a socket behind: otherwise
      // isConnected stays true and every reconnect bails out here. A
      // timed-out handshake also gets its socket closed so it can't leak.
      newChannel?.sink.close();
      if (!run.live) return SocketEnd.dropped;
      final wasServing = channel != null;
      channel = null;
      _streamSub?.cancel();
      _streamSub = null;
      _socketDeath = null;
      if (wasServing) _emitStatus(IrcConnectionStatus.disconnected);
      if (_viaProxy && ++_proxyFailures >= _proxyFailuresBeforeFallback) {
        logDebug('$debugPrefix proxy unreachable, dialing Twitch');
        _route(viaProxy: false);
        _proxyRetryAt = clock.now().add(_proxyRetryAfter);
        return SocketEnd.reconnectNow;
      }
      return SocketEnd.dropped;
    }
  }

  // Proxied sockets cost no Twitch budget: their JOINs bypass pacing.
  void _route({required bool viaProxy}) {
    _viaProxy = viaProxy;
    _joinBudget.setBypass(role, viaProxy);
  }

  void _signalDeath(_DeathReason reason) {
    final death = _socketDeath;
    _socketDeath = null;
    if (death != null && !death.isCompleted) death.complete(reason);
  }

  /// Opens the socket; overridable in tests.
  @visibleForTesting
  Future<WebSocketChannel> openChannel() async =>
      WebSocketChannel.connect(socketUri);

  /// Where the next connect dials: the proxy or Twitch.
  @visibleForTesting
  Uri get socketUri => Uri.parse(_viaProxy ? wsUrlOverride! : _wsUrl);

  // Twitch IRC keepalive (DankChat-style): PING every ~60s with jitter to
  // stagger the read/write sockets. Each PING arms a dedicated PONG timer; if
  // the PONG doesn't arrive within _keepalivePongTimeout (or the next tick
  // still sees it pending), the connection is considered dead and we reconnect.
  void _startPingTimer() {
    _pingTimer?.cancel();
    final jitter = Duration(milliseconds: Random().nextInt(251));
    _pingTimer = Timer.periodic(_pingInterval - jitter, (_) {
      if (channel == null) return;
      if (_awaitingPong) {
        _handlePongTimeout();
        return;
      }
      sendLine('PING :keepalive');
      _awaitingPong = true;
      _pongTimer?.cancel();
      _pongTimer = Timer(_keepalivePongTimeout, () {
        if (_awaitingPong) _handlePongTimeout();
      });
    });
  }

  void _handlePongTimeout() {
    logDebug('$debugPrefix PONG timeout - reconnecting');
    // Clear the socket before the status event so listeners that rebuild on it
    // (e.g. the type bar hint) don't briefly show "connected". The serving
    // loop wakes via _signalDeath and emits the status after the teardown.
    _disconnect();
    _signalDeath(_DeathReason.error);
  }

  void _disconnect() {
    _pingTimer?.cancel();
    _pingTimer = null;
    _pongTimer?.cancel();
    _pongTimer = null;
    _streamSub?.cancel();
    _streamSub = null;
    channel?.sink.close();
    channel = null;
    _awaitingPong = false;
    // Queued JOIN units stay put: their dispatch will fail while this socket
    // is down (and drop), and the reconnect path re-queues every channel
    // after the handshake.
    _stopJoinSweep();
    _stopJoinRetry();
    _joinPending.clear();
    _joinConfirmed.clear();
    _joinFailed.clear();
    _cancelJoinTimeouts();
    _joinTimedOut.clear();
    _joinSweepRound = 0;
  }

  /// Tears down the socket and stops the loop. Used on account switch so the
  /// next [connect] can attach the new account instead of being skipped by
  /// the already-connected check.
  void disconnect({bool emitStatus = true}) {
    if (_disposed || !_loop.running) return;
    _loop.stop();
    _disconnect();
    _signalDeath(_DeathReason.closed);
    if (emitStatus) _emitStatus(IrcConnectionStatus.disconnected);
  }

  void _handleNetworkRegained() {
    if (channel == null) return;
    logDebug('$debugPrefix network changed - reconnecting');
    _disconnect();
    _signalDeath(_DeathReason.error);
  }

  void forceReconnect() {
    if (channel != null) {
      logDebug('$debugPrefix force reconnect (unhealthy socket)');
      // End the run first so its attempt returns without touching the next
      // one, then clear the zombie socket before the status event so
      // rebuilding listeners see a real disconnect, not a stale one.
      _loop.stop();
      _disconnect();
      _signalDeath(_DeathReason.closed);
      _emitStatus(IrcConnectionStatus.disconnected);
      unawaited(_loop.start());
      return;
    }
    // Socket already down: a manual reconnect must still start a connection
    // instead of silently no-op'ing. Keep the stored route too: connect()
    // would send an anonymous nick to the proxy that rejects it.
    final name = username;
    if (name == null) return;
    unawaited(
      connect(username: name, accessToken: token ?? '', useProxy: _proxyWanted),
    );
  }

  void sendLine(String message) {
    try {
      DataUsageStats.I.recordIrcWrite(DataUsageStats.utf8Length(message));
      channel?.sink.add(message);
    } catch (e) {
      logDebug('$debugPrefix send failed: $e');
    }
  }

  /// Pings the server and waits for a PONG to confirm the socket is truly
  /// alive. A socket can exist while being dead (e.g. frozen by the OS while
  /// backgrounded); used on app resume before trusting `isConnected`.
  Future<bool> checkAlive({Duration timeout = _pongTimeout}) async {
    final probe = channel;
    if (probe == null) return false;
    // Token the probe so a PONG can only satisfy the probe it answers. A
    // stale PONG from an earlier keepalive (buffered while the app was frozen
    // in the background) has a different trailing token and can't false-
    // positive a dead socket into "alive".
    final token = 'alive-check-${_pingSeq++}';
    final completer = Completer<bool>();
    _pingAwaiters[token] = completer;
    try {
      sendLine('PING :$token');
      final alive = await completer.future.timeout(
        timeout,
        onTimeout: () => false,
      );
      // The probe only speaks for the socket it was sent on: a reconnect can
      // replace that socket while its PONG is still outstanding.
      return alive || !identical(channel, probe);
    } finally {
      _pingAwaiters.remove(token);
    }
  }

  /// Extracts the trailing of a PONG line, i.e. the text Twitch echoes back
  /// from our client PING (e.g. `PING :alive-check-3` -> `PONG :alive-check-3`).
  String? _pongToken(String line) {
    final idx = line.lastIndexOf(' :');
    if (idx == -1) return null;
    return line.substring(idx + 2);
  }

  void _handleLine(String raw) {
    DataUsageStats.I.recordIrcRead(DataUsageStats.utf8Length(raw));
    final lines = raw.split('\r\n');
    if (debugLogEnabled) {
      var batch = 0;
      for (final line in lines) {
        if (line.isNotEmpty) batch++;
      }
      if (batch > 0) JankLog.note('irc batch $batch');
    }
    for (final line in lines) {
      if (line.isEmpty) continue;

      final msg = parseIrcMessage(line);
      if (msg == null) continue;
      final cmd = msg.command;

      if (cmd == 'PING') {
        sendLine(line.replaceFirst('PING', 'PONG'));
        continue;
      }

      if (cmd == 'PONG') {
        _awaitingPong = false;
        _pongTimer?.cancel();
        _pongTimer = null;
        // Twitch echoes a client PING's text as the PONG trailing. Only a
        // PONG that echoes an in-flight probe's token satisfies that probe.
        final token = _pongToken(line);
        if (token != null) {
          final waiter = _pingAwaiters.remove(token);
          if (waiter != null && !waiter.isCompleted) {
            waiter.complete(true);
          }
        }
        continue;
      }

      // Twitch asks clients to reconnect (maintenance / server move).
      if (cmd == 'RECONNECT') {
        logDebug('$debugPrefix server requested reconnect');
        _disconnect();
        _signalDeath(_DeathReason.reconnect);
        return;
      }

      // ROOMSTATE is the server's acknowledgement that a JOIN was processed;
      // the sweep uses it to tell dropped JOINs from confirmed memberships.
      if (cmd == 'ROOMSTATE' && msg.params.isNotEmpty) {
        final channel = msg.params.last.replaceFirst('#', '');
        if (_channels.contains(channel)) {
          _joinPending.remove(channel);
          _joinConfirmed.add(channel);
          _joinTimeoutTimers.remove(channel)?.cancel();
          _joinTimedOut.remove(channel);
        }
      }

      // A JOIN aimed at a suspended/deleted channel is answered with an
      // explicit NOTICE (msg-id=msg_channel_suspended) and never a ROOMSTATE.
      // Remember the refusal so sweeps and retries stop re-JOINing (each
      // retry would only repeat the notice) and surface it exactly once.
      // A dead login is a connection outcome: flag it here so the loop stops
      // instead of retrying a token Twitch will never accept. Neither frame
      // is decoded further; everything else flows to the raw stream.
      if (cmd == 'NOTICE') {
        if (msg.tags['msg-id'] == 'msg_channel_suspended' &&
            msg.params.isNotEmpty &&
            msg.params[0].startsWith('#')) {
          final channel = msg.params[0].substring(1);
          if (_channels.contains(channel) && !_joinFailed.contains(channel)) {
            _joinFailed.add(channel);
            _joinPending.remove(channel);
            logDebug('[$debugPrefix] join refused: $channel is suspended');
            _emitJoinFailed(channel, JoinFailureReason.suspended);
          }
        }
        if (msg.trailing != null &&
            msg.trailing!.contains('Login authentication failed')) {
          if (!_disposed) _authFailedController.add(null);
          signalFatalAuthFailure();
          // Without a serving socket there is nothing to kill; keep the
          // batch going like the old per-socket dispatch did.
          if (_fatalAuth) return;
          continue;
        }
      }

      if (!_disposed) _ircMessageController.add(msg);

      // If a fatal auth failure was flagged during this batch, stop
      // processing any remaining lines.
      if (_fatalAuth) return;
    }
  }

  @visibleForTesting
  void handleLine(String raw) => _handleLine(raw);

  /// Flags a dead login: the serving socket dies as auth-failed and the loop
  /// stops retrying. No-op without a serving socket.
  @protected
  void signalFatalAuthFailure() {
    if (_fatalAuth || _socketDeath == null) return;
    _fatalAuth = true;
    _disconnect();
    _signalDeath(_DeathReason.authFailed);
  }

  @visibleForTesting
  bool get awaitingPong => _awaitingPong;

  @visibleForTesting
  set awaitingPong(bool value) => _awaitingPong = value;

  void join(String channel) {
    // A disposed socket takes no new join demand (it would restart the pump).
    if (_disposed) return;
    _channels.add(channel);
    _queueJoin(channel);
  }

  /// Channels whose JOIN still waits on the rate limiter, next first.
  List<String> get queuedJoins => _joinBudget.queued(role);

  /// Whether this socket has sent [channel]'s JOIN.
  bool joinSent(String channel) =>
      _joinPending.contains(channel) || _joinConfirmed.contains(channel);

  void part(String channel) {
    final joined =
        _joinConfirmed.contains(channel) || _joinPending.contains(channel);
    _channels.remove(channel);
    _joinConfirmed.remove(channel);
    _joinPending.remove(channel);
    _joinBudget.removeEntry(channel);
    _joinBudget.forget(channel);
    _joinFailed.remove(channel);
    _joinTimeoutTimers.remove(channel)?.cancel();
    _joinTimedOut.remove(channel);
    // The write socket never JOINs, so a PART there is an error NOTICE.
    if (this.channel != null && joined) {
      sendLine('PART #$channel');
    }
  }

  /// Queues this socket's JOIN for [channel] behind the shared rate limiter.
  /// No-ops while this socket is down (the connect path re-queues every
  /// [_channels] entry after the handshake), so dead-socket dispatch attempts
  /// don't spam the pump. The rejoin sweep/retry pass [force]: they run while
  /// the socket is live and exist because a JOIN was lost.
  void _queueJoin(String channel, {bool force = false}) {
    if (!force && this.channel == null) return;
    _joinBudget.registerHandler(role, sendJoinNowBatch);
    _joinBudget.enqueue(channel, role, force: force);
  }

  /// Sends one batched JOIN line immediately. Called by the limiter's pump;
  /// returns false when the socket is down so the entries stay queued.
  @visibleForTesting
  bool sendJoinNowBatch(List<String> channels) {
    if (channel == null) return false;
    sendLine('JOIN ${channels.map((c) => '#$c').join(',')}');
    _joinPending.addAll(channels);
    for (final c in channels) {
      _armJoinTimeout(c);
    }
    return true;
  }

  void _armJoinTimeout(String channel) {
    if (_joinTimedOut.contains(channel) ||
        _joinTimeoutTimers.containsKey(channel) ||
        _joinConfirmed.contains(channel)) {
      return;
    }
    _joinTimeoutTimers[channel] = Timer(_joinTimeout, () {
      _joinTimeoutTimers.remove(channel);
      if (_disposed ||
          !_channels.contains(channel) ||
          _joinConfirmed.contains(channel) ||
          _joinFailed.contains(channel)) {
        return;
      }
      _joinTimedOut.add(channel);
      logDebug('[$debugPrefix] join timed out: $channel');
      _joinTimedOutController.add(channel);
    });
  }

  void _cancelJoinTimeouts() {
    for (final t in _joinTimeoutTimers.values) {
      t.cancel();
    }
    _joinTimeoutTimers.clear();
  }

  /// Watches for JOINs the server never confirmed (no ROOMSTATE echoed back).
  /// Runs a few rounds of re-queueing unconfirmed channels, then stops.
  void _startJoinSweep() {
    _joinSweepRound = 0;
    _joinSweepTimer?.cancel();
    _joinSweepTimer = Timer.periodic(_joinConfirmInterval, (_) {
      _runJoinSweep();
    });
  }

  void _runJoinSweep() {
    _joinSweepRound++;
    final unconfirmed = _channels
        .where((c) => !_joinConfirmed.contains(c) && !_joinFailed.contains(c))
        .toList();
    if (_joinSweepRound > _joinSweepMaxRounds) {
      // Fast sweep gave up: surface every channel that still never confirmed,
      // then keep trying them on the slow retry loop (still routed through
      // the rate-limited queue) for a bounded window before going silent.
      _stopJoinSweep();
      for (final ch in unconfirmed) {
        logDebug('[$debugPrefix] join never confirmed: $ch');
        _emitJoinFailed(ch, JoinFailureReason.noResponse);
      }
      _startJoinRetry(unconfirmed);
      return;
    }
    if (unconfirmed.isEmpty) {
      _stopJoinSweep();
      return;
    }
    for (final ch in unconfirmed) {
      _queueJoin(ch, force: true);
    }
  }

  /// Probes channels the fast sweep gave up on, once per [_joinRetryInterval],
  /// up to [_joinRetryMaxAttempts] attempts before going silent. Sends via
  /// [_queueJoin], so retries share the same rate limiter as every other
  /// JOIN. Stops early once each channel confirms, fails explicitly, or is
  /// parted; the socket going down tears the loop down with everything else
  /// and the fresh socket restarts the fast sweep.
  void _startJoinRetry(List<String> channels) {
    if (channels.isEmpty) return;
    final pending = Set<String>.of(channels);
    _joinRetryAttempt = 0;
    _joinRetryTimer?.cancel();
    _joinRetryTimer = Timer.periodic(_joinRetryInterval, (_) {
      pending.removeWhere(
        (c) =>
            _joinConfirmed.contains(c) ||
            _joinFailed.contains(c) ||
            !_channels.contains(c),
      );
      if (pending.isEmpty) {
        _stopJoinRetry();
        return;
      }
      // Socket down: the connect path re-queues every channel itself.
      if (channel == null) return;
      _joinRetryAttempt++;
      if (_joinRetryAttempt > _joinRetryMaxAttempts) {
        // Capped out: stop probing a channel that never answers. A fresh
        // socket (reconnect) restarts the whole cycle anyway.
        logDebug(
          '[$debugPrefix] join retry gave up after '
          '$_joinRetryMaxAttempts attempts: $pending',
        );
        _stopJoinRetry();
        return;
      }
      for (final ch in pending) {
        _queueJoin(ch, force: true);
      }
    });
  }

  void _stopJoinRetry() {
    _joinRetryTimer?.cancel();
    _joinRetryTimer = null;
  }

  void _emitJoinFailed(String channel, JoinFailureReason reason) {
    if (_disposed) return;
    _joinFailedController.add(
      IrcJoinFailureEvent(channel: channel, reason: reason),
    );
  }

  void _stopJoinSweep() {
    _joinSweepTimer?.cancel();
    _joinSweepTimer = null;
  }

  @mustCallSuper
  void dispose() {
    _disposed = true;
    _loop.dispose();
    // A privately-owned bucket dies with the connection; a shared one stays
    // (its owner clears this socket's role via dropRole below).
    if (_joinBudgetIsPrivate) {
      _joinBudgetInstance?.clear();
    } else {
      _injectedJoinBudget?.dropRole(role);
    }
    _disconnect();
    _signalDeath(_DeathReason.closed);
    _statusController.close();
    _joinFailedController.close();
    _joinTimedOutController.close();
    _ircMessageController.close();
    _authFailedController.close();
  }
}

enum _DeathReason { error, closed, reconnect, authFailed }
