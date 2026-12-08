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

/// One Twitch IRC connection per socket; both share this class, differing in [role].
/// Initial connect and every reconnect run as one [SocketLoop] with capped
/// backoff; exactly one loop runs at a time and a new connect replaces it.
abstract class IrcConnection {
  static const _wsUrl = 'wss://irc-ws.chat.twitch.tv:443';
  // DankChat-style backoff: 1s, 2s, 4s, capped at 8s, retrying forever.
  static const _maxReconnectDelayAttempts = 4;
  // Keepalive PING every ~60s; keeps NAT paths warm and detects dead
  // sockets within ~90s instead of the OS 5-10 minute blind spot.
  static const _pingInterval = Duration(seconds: 60);
  static const _pongTimeout = Duration(seconds: 5);
  // Unanswered keepalive PING budget before reconnect.
  static const _keepalivePongTimeout = Duration(seconds: 30);
  // Connect handshake bound; a dead network must not hang the loop.
  static const _connectTimeout = Duration(seconds: 10);
  // JOINs go through a token bucket, shared across sockets when wired
  // together, private otherwise.
  static const _joinPumpInterval = Duration(seconds: 3);
  // ROOMSTATE confirms a JOIN; unconfirmed channels are re-sent a few rounds.
  static const _joinConfirmInterval = Duration(seconds: 10);
  static const _joinSweepMaxRounds = 4;
  // Unconfirmed JOINs report once via [onJoinTimedOut]; sweep and retry continue.
  static const _joinTimeout = Duration(seconds: 10);

  final ConnectivityService? connectivityService;
  final IrcSocketRole role;

  /// Proxy URL override for the read socket; write socket never sets it.
  final String? wsUrlOverride;

  /// Current connect goes through [wsUrlOverride]; proxy rejects anonymous nicks.
  bool _viaProxy = false;

  /// Run wants the proxy; falls back to Twitch when unreachable, retried after [_proxyRetryAt].
  bool _proxyWanted = false;
  int _proxyFailures = 0;
  DateTime? _proxyRetryAt;
  static const _proxyFailuresBeforeFallback = 2;
  static const _proxyRetryAfter = Duration(minutes: 10);

  /// Shared JOIN pacing; null injection falls back to a private bucket.
  final JoinRateLimiter? _injectedJoinBudget;
  JoinRateLimiter? _joinBudgetInstance;

  /// True while the private bucket exists; torn down with this connection.
  bool get _joinBudgetIsPrivate => _injectedJoinBudget == null;

  JoinRateLimiter get _joinBudget =>
      _injectedJoinBudget ?? (_joinBudgetInstance ??= JoinRateLimiter(pumpInterval: _joinPumpInterval));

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
  // Liveness probes keyed by PING token; PONG matches its exact token.
  final _pingAwaiters = <String, Completer<bool>>{};
  int _pingSeq = 0;
  final _channels = <String>{};
  // JOIN sent but unconfirmed; burst JOINs may drop, so the sweep re-sends.
  final _joinPending = <String>{};
  // Server confirmed via ROOMSTATE for this socket.
  final _joinConfirmed = <String>{};
  // One timer per channel from first JOIN; timed-out channels never re-arm.
  final _joinTimeoutTimers = <String, Timer>{};
  final _joinTimedOut = <String>{};
  Timer? _joinSweepTimer;
  int _joinSweepRound = 0;
  // Server refused (msg_channel_suspended); excluded from sweeps/retries.
  final _joinFailed = <String>{};
  // Slow retry after the fast sweep gives up; bounded window, then silent.
  Timer? _joinRetryTimer;

  /// Channels the slow retry still probes. Failed ones keep the join
  /// spinner until this empties, so a visible channel never goes dark
  /// while a rejoin is still scheduled.
  final Set<String> _retryPending = {};
  static const _joinRetryInterval = Duration(seconds: 60);
  static const _joinRetryMaxAttempts = 5;
  int _joinRetryAttempt = 0;

  StreamSubscription<dynamic>? _streamSub;
  Timer? _pingTimer;
  Timer? _pongTimer;
  // Completes when the serving socket dies; _attempt awaits the attempt end.
  Completer<_DeathReason>? _socketDeath;

  final _statusController = StreamController<IrcConnectionStatus>.broadcast(sync: true);

  Stream<IrcConnectionStatus> get onStatus => _statusController.stream;
  bool get isConnected => channel != null;

  /// Down, but the loop is already dialing or waiting to retry.
  bool get isReconnecting => !isConnected && _loop.running;

  /// The current attempt is still waiting for its handshake.
  bool get isDialing => _loop.dialing;

  /// The login was rejected and no retry can help until credentials change.
  bool get hasFatalAuth => _fatalAuth;

  final _joinFailedController = StreamController<IrcJoinFailureEvent>.broadcast(sync: true);

  /// JOIN permanently failed: suspended notice or no ROOMSTATE after the sweep.
  Stream<IrcJoinFailureEvent> get onJoinFailed => _joinFailedController.stream;

  final _joinTimedOutController = StreamController<String>.broadcast(sync: true);

  /// First JOIN went unconfirmed for [_joinTimeout]; retries continue.
  Stream<String> get onJoinTimedOut => _joinTimedOutController.stream;

  final _ircMessageController = StreamController<IrcMessage>.broadcast(sync: true);

  /// Raw frames the transport skips; the decode layer lifts typed events.
  Stream<IrcMessage> get onIrcMessage => _ircMessageController.stream;

  final _authFailedController = StreamController<void>.broadcast();

  /// Twitch rejected the login; a connection outcome, kept on the transport.
  Stream<void> get onAuthFailed => _authFailedController.stream;

  String get debugPrefix;

  IrcConnection({
    this.connectivityService,
    this.role = IrcSocketRole.write,
    JoinRateLimiter? joinBudget,
    this.wsUrlOverride,
  }) : _injectedJoinBudget = joinBudget {
    // Register both sockets from birth, so a handshake race keeps the read role in place.
    _injectedJoinBudget?.registerHandler(role, sendJoinNowBatch);
  }

  /// Emits a status event, no-oping after [dispose] for racing connects.
  void _emitStatus(IrcConnectionStatus status) {
    if (_disposed) return;
    _statusController.add(status);
  }

  /// Starts the loop; completes once the first attempt settles, then retries in backoff.
  Future<void> connect({required String username, required String accessToken, bool useProxy = true}) {
    if (_disposed) return Future.value();
    final nextUsername = username.toLowerCase();
    final credentialsChanged = this.username != null && (this.username != nextUsername || token != accessToken);
    if (isConnected) {
      if (!credentialsChanged) return Future.value();
      // Drop the stale live socket first, or bookkeeping would claim the new
      // credentials while the old socket stays up.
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
      // Claim the socket only after the handshake; isConnected stays false until then.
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
      // A dead write half hides from the inbound stream; watch sink.done too.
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
      // Re-JOINs go through the limiter; bursts are what Twitch drops.
      // Fresh sockets force past completion-memory so bounces re-join.
      for (final channelName in _channels) {
        _queueJoin(channelName, force: true);
      }
      _startJoinSweep();

      _emitStatus(IrcConnectionStatus.connected);
      _proxyFailures = 0;
      _startPingTimer();

      // Serve until the socket dies.
      final deathReason = await death.future;
      // A restart already tore this socket down; the next run may own it.
      if (!run.live) return SocketEnd.dropped;
      // Clear the socket before the status so rebuilds never flash connected.
      _disconnect();
      _emitStatus(IrcConnectionStatus.disconnected);
      return switch (deathReason) {
        _DeathReason.authFailed => SocketEnd.fatal,
        _DeathReason.reconnect => SocketEnd.reconnectNow,
        _DeathReason.error || _DeathReason.closed => SocketEnd.dropped,
      };
    } catch (e) {
      logDebug('$debugPrefix connect error: $e');
      // A failed attempt must not leave a socket behind, or reconnects bail out.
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
  Future<WebSocketChannel> openChannel() async => WebSocketChannel.connect(socketUri);

  @visibleForTesting
  Uri get socketUri => Uri.parse(_viaProxy ? wsUrlOverride! : _wsUrl);

  // DankChat-style keepalive: PING every ~60s with jitter; missing PONG reconnects.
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
    // Clear the socket before the status; the serving loop emits after teardown.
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
    // Queued units stay put; the reconnect path re-queues after the handshake.
    _stopJoinSweep();
    _stopJoinRetry();
    _joinPending.clear();
    _joinConfirmed.clear();
    _joinFailed.clear();
    _cancelJoinTimeouts();
    _joinTimedOut.clear();
    _joinSweepRound = 0;
  }

  /// Tears down the socket and stops the loop; lets account switch attach the new account.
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
      // End the run first, then clear the zombie socket before the status.
      _loop.stop();
      _disconnect();
      _signalDeath(_DeathReason.closed);
      _emitStatus(IrcConnectionStatus.disconnected);
      unawaited(_loop.start());
      return;
    }
    // Socket down: a manual reconnect still starts a connection; keep the stored route.
    final name = username;
    if (name == null) return;
    unawaited(connect(username: name, accessToken: token ?? '', useProxy: _proxyWanted));
  }

  void sendLine(String message) {
    try {
      DataUsageStats.I.recordIrcWrite(DataUsageStats.utf8Length(message));
      channel?.sink.add(message);
    } catch (e) {
      logDebug('$debugPrefix send failed: $e');
    }
  }

  /// Pings and waits for PONG; a socket can look alive while dead (frozen OS).
  Future<bool> checkAlive({Duration timeout = _pongTimeout}) async {
    final probe = channel;
    if (probe == null) return false;
    // Token the probe; stale PONGs from a frozen app cannot false-positive it.
    final token = 'alive-check-${_pingSeq++}';
    final completer = Completer<bool>();
    _pingAwaiters[token] = completer;
    try {
      sendLine('PING :$token');
      final alive = await completer.future.timeout(timeout, onTimeout: () => false);
      // The probe only speaks for its own socket; reconnects may replace it.
      return alive || !identical(channel, probe);
    } finally {
      _pingAwaiters.remove(token);
    }
  }

  /// Trailing of a PONG line, echoing our PING text.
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
        // Only a PONG echoing an in-flight probe token satisfies it.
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

      // ROOMSTATE confirms a JOIN; the sweep separates dropped from confirmed.
      if (cmd == 'ROOMSTATE' && msg.params.isNotEmpty) {
        final channel = msg.params.last.replaceFirst('#', '');
        if (_channels.contains(channel)) {
          _joinPending.remove(channel);
          _joinConfirmed.add(channel);
          _joinTimeoutTimers.remove(channel)?.cancel();
          _joinTimedOut.remove(channel);
        }
      }

      // Suspended channels answer NOTICE and never ROOMSTATE; stop re-JOINing them.
      // Dead logins stop the loop instead of retrying a rejected token.
      if (cmd == 'NOTICE') {
        if (msg.tags['msg-id'] == 'msg_channel_suspended' && msg.params.isNotEmpty && msg.params[0].startsWith('#')) {
          final channel = msg.params[0].substring(1);
          if (_channels.contains(channel) && !_joinFailed.contains(channel)) {
            _joinFailed.add(channel);
            _joinPending.remove(channel);
            logDebug('[$debugPrefix] join refused: $channel is suspended');
            _emitJoinFailed(channel, JoinFailureReason.suspended);
          }
        }
        if (msg.trailing != null && msg.trailing!.contains('Login authentication failed')) {
          if (!_disposed) _authFailedController.add(null);
          signalFatalAuthFailure();
          // No serving socket; keep the batch going.
          if (_fatalAuth) return;
          continue;
        }
      }

      if (!_disposed) _ircMessageController.add(msg);

      // A fatal auth failure stops the rest of the batch.
      if (_fatalAuth) return;
    }
  }

  @visibleForTesting
  void handleLine(String raw) => _handleLine(raw);

  /// Flags a dead login; the socket dies as auth-failed and the loop stops.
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

  /// Queued JOINs, next first.
  List<String> get queuedJoins => _joinBudget.queued(role);

  bool joinSent(String channel) => _joinPending.contains(channel) || _joinConfirmed.contains(channel);

  void part(String channel) {
    final joined = _joinConfirmed.contains(channel) || _joinPending.contains(channel);
    _channels.remove(channel);
    _joinConfirmed.remove(channel);
    _joinPending.remove(channel);
    _joinBudget.removeEntry(channel);
    _joinBudget.forget(channel);
    _joinFailed.remove(channel);
    _retryPending.remove(channel);
    _joinTimeoutTimers.remove(channel)?.cancel();
    _joinTimedOut.remove(channel);
    // The write socket never JOINs, so a PART there is an error NOTICE.
    if (this.channel != null && joined) {
      sendLine('PART #$channel');
    }
  }

  /// Whether [channel] failed but the slow retry still probes it.
  bool isChannelJoinRetrying(String channel) => _retryPending.contains(channel);

  /// Queues this socket's JOIN behind the shared limiter; no-op while down.
  void _queueJoin(String channel, {bool force = false}) {
    if (!force && this.channel == null) return;
    _joinBudget.registerHandler(role, sendJoinNowBatch);
    _joinBudget.enqueue(channel, role, force: force);
  }

  /// Sends one batched JOIN now; false keeps entries queued while down.
  @visibleForTesting
  bool sendJoinNowBatch(List<String> channels) {
    if (channel == null) return false;
    logDebug('[$debugPrefix] JOIN ${channels.map((c) => '#$c').join(',')}');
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

  /// Re-queues unconfirmed JOINs for a few rounds, then stops.
  void _startJoinSweep() {
    _joinSweepRound = 0;
    _joinSweepTimer?.cancel();
    _joinSweepTimer = Timer.periodic(_joinConfirmInterval, (_) {
      _runJoinSweep();
    });
  }

  void _runJoinSweep() {
    _joinSweepRound++;
    final unconfirmed = _channels.where((c) => !_joinConfirmed.contains(c) && !_joinFailed.contains(c)).toList();
    if (_joinSweepRound > _joinSweepMaxRounds) {
      // Sweep gave up; surface the never-confirmed channels for slow retry.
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

  /// Slow-probes sweep leftovers via [_queueJoin]; stops on confirm, fail, or part.
  void _startJoinRetry(List<String> channels) {
    if (channels.isEmpty) return;
    _retryPending
      ..clear()
      ..addAll(channels);
    _joinRetryAttempt = 0;
    _joinRetryTimer?.cancel();
    _joinRetryTimer = Timer.periodic(_joinRetryInterval, (_) {
      _retryPending.removeWhere((c) => _joinConfirmed.contains(c) || _joinFailed.contains(c) || !_channels.contains(c));
      if (_retryPending.isEmpty) {
        _stopJoinRetry();
        return;
      }
      // Socket down: the connect path re-queues every channel itself.
      if (channel == null) return;
      _joinRetryAttempt++;
      if (_joinRetryAttempt > _joinRetryMaxAttempts) {
        // Capped out; a fresh socket restarts the cycle anyway.
        logDebug(
          '[$debugPrefix] join retry gave up after '
          '$_joinRetryMaxAttempts attempts: $_retryPending',
        );
        _stopJoinRetry();
        return;
      }
      for (final ch in _retryPending) {
        _queueJoin(ch, force: true);
      }
    });
  }

  void _stopJoinRetry() {
    _retryPending.clear();
    _joinRetryTimer?.cancel();
    _joinRetryTimer = null;
  }

  void _emitJoinFailed(String channel, JoinFailureReason reason) {
    if (_disposed) return;
    _joinFailedController.add(IrcJoinFailureEvent(channel: channel, reason: reason));
  }

  void _stopJoinSweep() {
    _joinSweepTimer?.cancel();
    _joinSweepTimer = null;
  }

  @mustCallSuper
  void dispose() {
    _disposed = true;
    _loop.dispose();
    // Private buckets die here; shared ones drop this role instead.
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
