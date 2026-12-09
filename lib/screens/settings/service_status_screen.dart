import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../../l10n/l10n.dart';
import '../../providers/chat_pipeline.dart';
import '../../providers/feature_providers.dart';
import '../../services/chat_connection_manager.dart';
import '../../services/seven_tv_event_client.dart';
import '../../twitch_config.dart';
import 'settings_page.dart';

/// Live socket state plus reachability checks for the services chat depends
/// on. Server checks run when the screen opens and on demand, so no traffic
/// follows while it is closed.
class ServiceStatusScreen extends ConsumerStatefulWidget {
  const ServiceStatusScreen({super.key});

  @override
  ConsumerState<ServiceStatusScreen> createState() => _ServiceStatusScreenState();
}

class _ServiceStatusScreenState extends ConsumerState<ServiceStatusScreen> {
  static const _probeTimeout = Duration(seconds: 5);
  static const _endpoints = <_Endpoint>[
    _Endpoint('Twitch', 'https://api.twitch.tv/helix/users', auth: true),
    _Endpoint('7TV', 'https://7tv.io/v3/emote-sets/global'),
    _Endpoint('BTTV', 'https://api.betterttv.net/3/cached/emotes/global'),
    _Endpoint('FFZ', 'https://api.frankerfacez.com/v1/set/global'),
    _Endpoint('Recent messages', 'https://recent-messages.robotty.de/api/v2/recent-messages/test'),
  ];

  final _results = <String, _ProbeResult>{};
  Timer? _ticker;
  bool _probing = false;

  @override
  void initState() {
    super.initState();
    // Socket getters are plain reads, so poll them while the screen is open.
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _probeAll();
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  Future<void> _probe(_Endpoint endpoint) async {
    Map<String, String>? headers;
    if (endpoint.auth) {
      final token = ref.read(twitchAuthProvider).accessToken;
      if (token == null) return;
      headers = {'Client-ID': TwitchConfig.clientId, 'Authorization': 'Bearer $token'};
    }
    final client = http.Client();
    final watch = Stopwatch()..start();
    _ProbeResult result;
    try {
      final res = await client.get(Uri.parse(endpoint.url), headers: headers).timeout(_probeTimeout);
      result = _ProbeResult(status: res.statusCode, ms: watch.elapsedMilliseconds);
    } catch (_) {
      result = _ProbeResult(ms: watch.elapsedMilliseconds);
    } finally {
      client.close();
    }
    if (!mounted) return;
    setState(() => _results[endpoint.name] = result);
  }

  Future<void> _probeAll() async {
    if (_probing) return;
    final signedIn = ref.read(twitchAuthProvider).accessToken != null;
    setState(() => _probing = true);
    await Future.wait([
      for (final e in _endpoints)
        if (!e.auth || signedIn) _probe(e),
    ]);
    if (mounted) setState(() => _probing = false);
  }

  /// Last event age while healthy, otherwise the subscription counts.
  /// Acked below sent means a capped or dead subscription write.
  String _sevenTvDetail(AppLocalizations l, SevenTvEventClient client) {
    final acked = client.subscriptionAckCount;
    final sent = client.subscriptionSentCount;
    if (!client.isConnected) return l.serviceSubs(acked, sent);
    final missing = client.missingSubscriptionCount;
    if (missing > 0) return l.serviceSubsMissing(acked, sent, missing);
    final last = client.lastDispatch;
    return last == null ? l.serviceNoEvents : l.serviceLastEvent(_compactAge(DateTime.now().difference(last)));
  }

  String _compactAge(Duration age) {
    if (age.isNegative) return '0s';
    if (age.inSeconds < 60) return '${age.inSeconds}s';
    if (age.inMinutes < 60) return '${age.inMinutes}m';
    if (age.inHours < 24) return '${age.inHours}h';
    return '${age.inDays}d';
  }

  /// Rows that matter to this user. EventSub needs an account, and PubSub
  /// stays quiet until a channel asks for it.
  List<Widget> _connectionRows(AppLocalizations l, ChatConnectionManager manager, bool signedIn) {
    final services = manager.config.services;
    final eventSub = services.eventSub;
    final pubSub = services.pubSub;
    final sevenTv = services.sevenTvClient;
    return [
      _StatusRow(
        name: 'Chat',
        status: _connectionState(
          l,
          connected: manager.isChatPipeConnected,
          connecting: manager.connectPhase == ChatPhase.connecting,
          reconnecting: manager.connectPhase == ChatPhase.reconnecting,
        ),
        detail: l.serviceChannels(manager.config.chat.names.length),
      ),
      if (signedIn)
        _StatusRow(
          name: 'EventSub',
          status: _connectionState(
            l,
            connected: eventSub.isConnected,
            reconnecting: eventSub.isReconnecting,
            stale: eventSub.isStale,
          ),
        ),
      if (pubSub != null && (pubSub.isConnected || pubSub.isReconnecting))
        _StatusRow(
          name: 'PubSub',
          status: _connectionState(
            l,
            connected: pubSub.isConnected,
            reconnecting: pubSub.isReconnecting,
            stale: pubSub.isStale,
          ),
        ),
      if (sevenTv != null && sevenTv.enabled)
        _StatusRow(
          name: '7TV events',
          status: _connectionState(
            l,
            connected: sevenTv.isConnected,
            reconnecting: sevenTv.isReconnecting,
            stale: sevenTv.isStale,
          ),
          detail: _sevenTvDetail(l, sevenTv),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(twitchAuthTickProvider);
    final signedIn = ref.read(twitchAuthProvider).accessToken != null;
    final manager = ref.watch(chatPipelineProvider);
    final l = context.l10n;

    return SettingsPage(
      title: Text(l.serviceStatus),
      actions: [
        IconButton(
          icon: _probing
              ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.refresh),
          tooltip: l.servicePingAll,
          onPressed: _probing ? null : _probeAll,
        ),
      ],
      body: ListView(
        children: [
          SettingsSectionHeader(l.serviceConnections),
          ..._connectionRows(l, manager, signedIn),
          SettingsSectionHeader(l.serviceServers),
          for (final endpoint in _endpoints)
            _StatusRow(
              name: endpoint.name,
              status: _probeState(l, _results[endpoint.name], enabled: !endpoint.auth || signedIn),
            ),
        ],
      ),
    );
  }
}

enum _Tone { good, warn, bad, idle }

typedef _Status = ({_Tone tone, String label});

_Status _connectionState(
  AppLocalizations l, {
  required bool connected,
  required bool reconnecting,
  bool connecting = false,
  bool stale = false,
}) {
  if (connected && stale) return (tone: _Tone.warn, label: l.serviceStale);
  if (connected) return (tone: _Tone.good, label: l.connected);
  if (connecting) return (tone: _Tone.warn, label: l.connectingHint);
  if (reconnecting) return (tone: _Tone.warn, label: l.reconnectingHint);
  return (tone: _Tone.bad, label: l.statusDisconnected);
}

_Status _probeState(AppLocalizations l, _ProbeResult? result, {required bool enabled}) {
  if (!enabled) return (tone: _Tone.idle, label: l.serviceSignInRequired);
  if (result == null) return (tone: _Tone.idle, label: '');
  if (!result.ok) return (tone: _Tone.bad, label: '${l.servicePingFailed} · ${result.ms}ms');
  final tone = result.status! < 400 ? _Tone.good : _Tone.warn;
  return (tone: tone, label: 'HTTP ${result.status} · ${result.ms}ms');
}

class _Endpoint {
  const _Endpoint(this.name, this.url, {this.auth = false});
  final String name;
  final String url;

  /// Whether the probe needs the signed-in account's token.
  final bool auth;
}

class _ProbeResult {
  const _ProbeResult({this.status, required this.ms});
  final int? status;
  final int ms;

  bool get ok => status != null;
}

class _StatusRow extends StatelessWidget {
  const _StatusRow({required this.name, required this.status, this.detail});

  final String name;
  final _Status status;
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = switch (status.tone) {
      _Tone.good => Colors.green,
      _Tone.warn => Colors.orange,
      _Tone.bad => theme.colorScheme.error,
      _Tone.idle => theme.colorScheme.onSurfaceVariant,
    };
    return ListTile(
      dense: true,
      leading: Icon(Icons.circle, size: 10, color: color),
      title: Text(name),
      subtitle: detail == null ? null : Text(detail!, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: status.label.isEmpty ? null : Text(status.label, style: theme.textTheme.bodySmall),
    );
  }
}
