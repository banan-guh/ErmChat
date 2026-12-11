import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/widgets.dart' show basicLocaleListResolution;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../chat/channel/messages.dart' show SystemLine;
import '../chat/chat.dart';
import '../client/session.dart';
import '../eventsub/transport/connection.dart';
import '../irc/join_rate_limiter.dart';
import '../irc/proxy_config.dart';
import '../irc/transport/read.dart';
import '../irc/transport/write.dart';
import '../l10n/l10n.dart';
import '../services/cache_db.dart';
import '../services/emote_manager.dart';
import '../services/ignore_manager.dart';
import '../services/ping_manager.dart';
import '../services/pip_service.dart';
import '../services/pubsub_service.dart';
import '../services/recent_messages.dart';
import '../services/seven_tv_event_client.dart';
import '../services/stream_player_controller.dart';
import '../util/perf_probe.dart';
import '../util/settings.dart';
import '../widgets/seven_tv_paint_service.dart';
import '../services/third_party_badge_service.dart';
import '../services/twitch_api.dart';
import '../services/twitch_badge_service.dart';
import '../services/user_store.dart';
import '../util/connectivity.dart';
import '../util/prefs.dart';
import 'emote_providers.dart';

// App-scope shared objects: transports, managers, and the mutable kernel.
// Providers own construction and teardown; consumers read them instead of
// constructing. The kernel ([Chat]) and [Session] are observed through their
// leaf `Listenable`s, the one sanctioned non-Riverpod observation path.

/// The loaded preferences store, for synchronous reads.
///
/// Reads are synchronous: SharedPreferences loads from disk once and then
/// serves from memory, so owners read prefs without an await. Throws if read
/// before [Prefs.load] has run, which startup does before any UI builds.
final prefsProvider = Provider<Prefs>((ref) {
  final prefs = Prefs.loaded;
  if (prefs == null) {
    throw StateError('prefsProvider read before Prefs.load()');
  }
  return prefs;
});

/// Current-language strings for services with no BuildContext. Reads the
/// language pref per call so a runtime switch applies; null follows the system.
final stringsProvider = Provider<AppLocalizations Function()>((ref) {
  return () {
    final chosen = parseLocalePref(Settings.locale.value);
    return lookupAppLocalizations(
      basicLocaleListResolution(
        chosen == null ? PlatformDispatcher.instance.locales : [chosen],
        AppLocalizations.supportedLocales,
      ),
    );
  };
});

final connectivityServiceProvider = Provider<ConnectivityService>((ref) {
  final service = ConnectivityService();
  ref.onDispose(service.dispose);
  return service;
});

final twitchApiProvider = Provider<TwitchApi>((ref) {
  final api = TwitchApi(strings: ref.read(stringsProvider));
  ref.onDispose(api.close);
  return api;
});

final eventSubServiceProvider = Provider<EventSubService>((ref) {
  final service = EventSubService(connectivityService: ref.watch(connectivityServiceProvider));
  ref.onDispose(service.dispose);
  return service;
});

/// Unauthenticated PubSub socket for channel-point redemption banners.
/// One app-scope socket shared by every joined channel.
final pubSubServiceProvider = Provider<PubSubService>((ref) {
  final service = PubSubService(connectivityService: ref.watch(connectivityServiceProvider));
  ref.onDispose(service.dispose);
  return service;
});

/// Shared by both IRC sockets: their combined JOIN rate stays inside Twitch's
/// ~20-commands-per-10s limit instead of each socket bursting independently.
final joinBudgetProvider = Provider<JoinRateLimiter>((ref) {
  final limiter = JoinRateLimiter();
  ref.onDispose(limiter.clear);
  return limiter;
});

final ircServiceProvider = Provider<IrcService>((ref) {
  final service = IrcService(
    connectivityService: ref.watch(connectivityServiceProvider),
    joinBudget: ref.watch(joinBudgetProvider),
  );
  ref.onDispose(service.dispose);
  return service;
});

final ircReadServiceProvider = Provider<IrcReadService>((ref) {
  final service = IrcReadService(
    connectivityService: ref.watch(connectivityServiceProvider),
    joinBudget: ref.watch(joinBudgetProvider),
    // Read once: a proxy change applies on restart. Watching would dispose
    // the live socket under the pipeline, which holds this instance.
    wsUrlOverride: ref.read(proxyConfigProvider).readWsUrl,
  );
  ref.onDispose(service.dispose);
  return service;
});

/// Chat proxy opt-in. Seeded from prefs before first build in main.dart;
/// the settings screen persists changes, which apply on app restart.
final proxyConfigProvider = Provider<ProxyConfig>((ref) => const ProxyConfig());

final sevenTvClientProvider = Provider<SevenTvEventClient>((ref) {
  final client = SevenTvEventClient(connectivityService: ref.watch(connectivityServiceProvider));
  ref.onDispose(client.dispose);
  return client;
});

final emoteManagerProvider = Provider<EmoteManager>((ref) {
  final manager = EmoteManager(
    store: ref.watch(emoteStoreProvider),
    visibility: ref.watch(emoteVisibilityProvider),
    fetcher: ref.watch(emoteFetcherProvider),
    images: ref.watch(emoteImagesProvider),
    usage: ref.watch(emoteUsageRegistryProvider),
    personalSets: ref.watch(sevenTvPersonalSetsProvider),
    twitchSets: ref.watch(twitchEmoteSetsProvider),
    persistence: ref.watch(emotePersistenceProvider),
    readTier: () => ref.read(emoteFetchTierProvider),
    writeTier: (value) => ref.read(emoteFetchTierProvider.notifier).set(value),
    writeCacheCap: (value) => ref.read(emoteCacheCapProvider.notifier).set(value),
    getChannelUserIds: ref.read(channelUserIdsProvider),
  );
  // The set's sender callback cannot read emoteManagerProvider from inside
  // sevenTvPersonalSetsProvider; that provider feeds this manager. Wire it
  // after construction so an entitlement arriving mid-build cannot cycle.
  ref.watch(sevenTvPersonalSetsProvider).onSendersChanged = manager.notifyPersonalSenders;
  ref.onDispose(manager.dispose);
  return manager;
});

/// Narrow read-only view of the emote manager for the render path. Consumers
/// (message builder) read only the catalog version, the sender lookup, and
/// the image owner instead of the whole manager.
final emoteLookupSourceProvider = Provider<EmoteLookupSource>((ref) {
  return ref.watch(emoteManagerProvider);
});

final badgeServiceProvider = Provider<TwitchBadgeService>((ref) {
  final service = TwitchBadgeService();
  ref.onDispose(service.close);
  return service;
});

final thirdPartyBadgeServiceProvider = Provider<ThirdPartyBadgeService>((ref) {
  final service = ThirdPartyBadgeService();
  ref.onDispose(service.dispose);
  return service;
});

final sevenTvPaintServiceProvider = Provider<SevenTvPaintService>((ref) {
  final service = SevenTvPaintService(db: CacheDb.I, images: ref.watch(emoteImagesProvider));
  PerfProbe.gauge('paintMB', () => service.cachedTextureBytes ~/ (1 << 20));
  PerfProbe.gauge('paints', () => service.cachedTextureCount);
  ref.onDispose(service.dispose);
  return service;
});

final userStoreProvider = Provider<UserStore>((ref) => UserStore());

final recentMessagesServiceProvider = Provider<RecentMessagesService>((ref) {
  final service = RecentMessagesService(
    strings: ref.read(stringsProvider),
    ownLogin: () => ref.read(sessionProvider).login,
  );
  ref.onDispose(service.dispose);
  return service;
});

final pipServiceProvider = Provider<PipService>((ref) {
  final service = PipService();
  ref.onDispose(service.dispose);
  return service;
});

/// Per-channel stream player state. App-scope so the session and the shell
/// share one instance; the shell still binds its [PipService] and listeners.
final streamPlayerProvider = Provider<StreamPlayerController>((ref) {
  final controller = StreamPlayerController();
  ref.onDispose(controller.dispose);
  return controller;
});

final pingManagerProvider = Provider<PingManager>((ref) => PingManager.instance);

final ignoreManagerProvider = Provider<IgnoreManager>((ref) => IgnoreManager.instance);

final chatProvider = Provider<Chat>((ref) {
  final strings = ref.read(stringsProvider);
  final chat = Chat(
    systemText: (line) {
      final l = strings();
      return switch (line) {
        SystemLine.connected => l.statusConnected,
        // Empty when anonymous, which keeps the plain Connected.
        SystemLine.signedIn => switch (ref.read(sessionProvider).login) {
          final login? => l.statusSignedIn(login),
          null => '',
        },
        SystemLine.reconnected => l.statusReconnected,
        SystemLine.disconnected => l.statusDisconnected,
        SystemLine.reconnecting => l.statusReconnecting,
        SystemLine.loadingHistory => l.loadingChatHistory,
        SystemLine.historyGap => l.historyGapNote,
      };
    },
  );
  ref.onDispose(chat.dispose);
  return chat;
});

/// Live open-channel -> broadcaster-id map. Returned as a callback so
/// consumers read it at use time, after late joins have resolved their ids.
final channelUserIdsProvider = Provider<Map<String, String> Function()>((ref) {
  final chat = ref.watch(chatProvider);
  return () {
    final out = <String, String>{};
    for (final name in chat.names) {
      final id = chat.channelFor(name)?.info.broadcasterId;
      if (id != null) out[name] = id;
    }
    return out;
  };
});

final sessionProvider = Provider<Session>((ref) {
  final session = Session();
  ref.onDispose(session.dispose);
  return session;
});
