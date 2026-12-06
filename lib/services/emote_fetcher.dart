import 'dart:async';
import '../emotes/emote.dart';
import '../emotes/emote_catalog.dart';
import '../models/emote_fetch_tier.dart';
import '../services/twitch_api.dart';
import '../services/twitch_auth.dart';
import '../util/log.dart';
import '../util/semaphore.dart';
import 'emote_providers/twitch_emotes.dart';
import 'emote_providers/bttv_emotes.dart';
import 'emote_providers/ffz_emotes.dart';
import 'emote_providers/seven_tv_emotes.dart';

/// Stagger before a fetch waits for a permit.
const defaultEmoteFetchStagger = Duration(milliseconds: 250);

/// Provider lists from one global fetch; empty lists are omitted so commits keep retained lists.
class GlobalEmoteFetch {
  const GlobalEmoteFetch({
    this.byProvider = const {},
    this.failed = const {},
    this.twitchCatalogUnlockIds = const {},
  });

  final Map<EmoteType, List<Emote>> byProvider;
  final Set<EmoteType> failed;

  /// Unlockable catalogue ids (broadcaster_id=0).
  final Set<String> twitchCatalogUnlockIds;
}

/// Provider lists from one channel fetch; empty lists are omitted.
class ChannelEmoteFetch {
  const ChannelEmoteFetch({
    this.byProvider = const {},
    this.failed = const {},
    this.sevenTvSetId,
    this.sevenTvUserId,
    this.sevenTvConnectionIndex,
  });

  final Map<EmoteType, List<Emote>> byProvider;
  final Set<EmoteType> failed;
  final String? sevenTvSetId;
  final String? sevenTvUserId;

  /// Index of the channel's Twitch connection, -1 when the payload had none.
  final int? sevenTvConnectionIndex;
}

/// Owns every emote network fetch and its policy for [EmoteManager].
/// Pure producer: fetch methods return typed results and never mutate catalog state.
class EmoteFetcher {
  // Refresh TTLs: hourly on unmetered, 24h on cellular.
  static const _wifiTtl = Duration(hours: 1);
  static const _mobileTtl = Duration(hours: 24);
  static const _infiniteTtl = Duration(days: 365000);

  // Bounds in-flight channel fetches so a full refresh never bursts the network.
  static const _maxConcurrentFetches = 4;
  final _fetchGate = Semaphore(_maxConcurrentFetches);

  // Twitch-only refreshes skip the 7TV queue; background 7TV work has its own lane.
  final _twitchGate = Semaphore(1);
  final _sevenTvGate = Semaphore(2);

  // Existence probes are bounded so a set-change storm cannot crowd out fetches.
  final _probeGate = Semaphore(2);

  // Drops queued work at teardown instead of retaining its closure.
  bool _disposed = false;

  late final EmoteFetchTier Function() _tier;
  late final bool Function(EmoteType) _isProviderEnabled;
  late final String? Function() _accessToken;

  final bool Function() _isMobile;
  late final Duration _fetchStagger;

  final Future<SevenTvChannelResponse> Function(String channelId)
  _sevenTvChannelFetcher;
  final Future<List<Emote>> Function() _sevenTvGlobalFetcher;
  final Future<List<String>> Function(String twitchId) _sevenTvOwnedSetIds;
  final Future<List<Emote>> Function(String setId) _sevenTvEmoteSetFetcher;
  final Future<bool?> Function(String emoteId) _sevenTvEmoteExists;
  final Future<Map<String, String>?> Function(TwitchAuth auth, List<String> ids)
  _resolveOwnerLogins;
  final Future<Map<String, List<Emote>>> Function(
    String userId, {
    String? accessToken,
  })
  _fetchUserEmotes;

  EmoteFetcher({
    required EmoteFetchTier Function() tier,
    required bool Function(EmoteType) isProviderEnabled,
    required String? Function() accessToken,
    bool Function()? isMobile,
    Duration fetchStagger = defaultEmoteFetchStagger,
    Future<SevenTvChannelResponse> Function(String channelId)?
    sevenTvChannelFetcher,
    Future<List<Emote>> Function()? sevenTvGlobalFetcher,
    Future<List<String>> Function(String twitchId)? sevenTvOwnedSetIds,
    Future<List<Emote>> Function(String setId)? sevenTvEmoteSetFetcher,
    Future<bool?> Function(String emoteId)? sevenTvEmoteExists,
    Future<Map<String, String>?> Function(TwitchAuth auth, List<String> ids)?
    resolveOwnerLogins,
    Future<Map<String, List<Emote>>> Function(
      String userId, {
      String? accessToken,
    })?
    fetchUserEmotes,
  }) : _isMobile = isMobile ?? (() => false),
       _sevenTvChannelFetcher =
           sevenTvChannelFetcher ??
           ((String channelId) =>
               SevenTvEmoteProvider.fetchChannelResponse(channelId)),
       _sevenTvGlobalFetcher =
           sevenTvGlobalFetcher ?? (() => SevenTvEmoteProvider.fetchGlobal()),
       _sevenTvOwnedSetIds =
           sevenTvOwnedSetIds ?? SevenTvEmoteProvider.fetchOwnedSetIds,
       _sevenTvEmoteSetFetcher =
           sevenTvEmoteSetFetcher ??
           ((String setId) => SevenTvEmoteProvider.fetchEmoteSet(setId)),
       _sevenTvEmoteExists = sevenTvEmoteExists ?? SevenTvEmoteProvider.exists,
       _resolveOwnerLogins =
           resolveOwnerLogins ?? TwitchApi().getUserLoginsByIds,
       _fetchUserEmotes =
           fetchUserEmotes ?? TwitchEmoteProvider.fetchUserEmotes {
    _tier = tier;
    _isProviderEnabled = isProviderEnabled;
    _accessToken = accessToken;
    _fetchStagger = fetchStagger;
  }

  /// Runs [action] behind the shared gate after the stagger; queued work at teardown is dropped.
  Future<T> enqueue<T>(Future<T> Function() action) =>
      _enqueueOn(_fetchGate, action);

  Future<T> enqueueTwitch<T>(Future<T> Function() action) =>
      _enqueueOn(_twitchGate, action);

  Future<T> enqueueSevenTv<T>(Future<T> Function() action) =>
      _enqueueOn(_sevenTvGate, action);

  Future<T> _enqueueOn<T>(Semaphore gate, Future<T> Function() action) {
    if (_disposed) {
      return Future<T>.error(StateError('EmoteFetcher disposed'));
    }
    Future<void> stagger() => Future<void>.delayed(_fetchStagger);

    return stagger().then((_) {
      if (_disposed) {
        throw StateError('EmoteFetcher disposed');
      }
      return gate.withPermit(() {
        if (_disposed) {
          throw StateError('EmoteFetcher disposed');
        }
        return action();
      });
    });
  }

  void dispose() {
    _disposed = true;
  }

  /// Fetches every enabled global provider list plus catalogue unlock ids.
  Future<GlobalEmoteFetch> fetchAllGlobal({
    void Function(GlobalEmoteFetch landed)? onProvider,
    void Function()? onSettled,
  }) async {
    final results = <EmoteType, List<Emote>>{};
    var unlockIds = const <String>{};
    void landed(EmoteType type, List<Emote> emotes) {
      results[type] = emotes;
      onProvider?.call(
        GlobalEmoteFetch(
          byProvider: {type: emotes},
          twitchCatalogUnlockIds: type == EmoteType.twitch
              ? unlockIds
              : const {},
        ),
      );
    }

    final fetches = <(EmoteType, Future<List<Emote>> Function())>[
      (
        EmoteType.twitch,
        () async {
          final twitch = await _fetchTwitchGlobal();
          unlockIds = twitch.unlockIds;
          return twitch.emotes;
        },
      ),
      (EmoteType.bttv, BttvEmoteProvider.fetchGlobal),
      (EmoteType.ffz, FfzEmoteProvider.fetchGlobal),
      (EmoteType.sevenTv, _sevenTvGlobalFetcher),
    ];
    final failed = await _fetchConcurrent(
      _providerCalls(fetches, landed, onSettled: onSettled),
      maxConcurrent: 2,
    );
    return GlobalEmoteFetch(
      byProvider: results,
      failed: failed,
      twitchCatalogUnlockIds: unlockIds,
    );
  }

  /// Fetches every enabled channel provider list plus the 7TV identity.
  Future<ChannelEmoteFetch> fetchAllChannel(
    String? broadcasterId, {
    String? channelName,
    void Function(ChannelEmoteFetch landed)? onProvider,
    void Function()? onSettled,
  }) async {
    if (broadcasterId == null) {
      // No broadcaster id: nothing to fetch; the commit keeps retained lists.
      return const ChannelEmoteFetch();
    }
    final results = <EmoteType, List<Emote>>{};
    String? sevenTvSetId;
    String? sevenTvUserId;
    int? sevenTvConnectionIndex;
    void landed(EmoteType type, List<Emote> emotes) {
      results[type] = emotes;
      onProvider?.call(
        ChannelEmoteFetch(
          byProvider: {type: emotes},
          sevenTvSetId: type == EmoteType.sevenTv ? sevenTvSetId : null,
          sevenTvUserId: type == EmoteType.sevenTv ? sevenTvUserId : null,
          sevenTvConnectionIndex: type == EmoteType.sevenTv
              ? sevenTvConnectionIndex
              : null,
        ),
      );
    }

    // Each entry only fetches its provider.
    final fetches = <(EmoteType, Future<List<Emote>> Function())>[
      (
        EmoteType.twitch,
        () async {
          final fetched = await TwitchEmoteProvider.fetchChannel(
            broadcasterId,
            accessToken: _accessToken(),
            channelName: channelName,
          );
          // Subs live in twitchSubs, not the provider lists.
          return fetched.where((e) => !isTwitchSub(e)).toList();
        },
      ),
      (EmoteType.bttv, () => BttvEmoteProvider.fetchChannel(broadcasterId)),
      (EmoteType.ffz, () => FfzEmoteProvider.fetchChannel(broadcasterId)),
      (
        EmoteType.sevenTv,
        () async {
          final resp = await _sevenTvChannelFetcher(broadcasterId);
          sevenTvSetId = resp.emoteSetId;
          sevenTvUserId = resp.userId;
          sevenTvConnectionIndex = resp.connectionIndex >= 0
              ? resp.connectionIndex
              : null;
          return resp.emotes;
        },
      ),
    ];
    final failed = await _fetchConcurrent(
      _providerCalls(fetches, landed, onSettled: onSettled),
      maxConcurrent: 3,
    );
    return ChannelEmoteFetch(
      byProvider: results,
      failed: failed,
      sevenTvSetId: sevenTvSetId,
      sevenTvUserId: sevenTvUserId,
      sevenTvConnectionIndex: sevenTvConnectionIndex,
    );
  }

  /// Twitch-only global refresh. Null on skip or failure.
  Future<GlobalEmoteFetch?> refreshTwitchGlobal() async {
    if (!_isProviderEnabled(EmoteType.twitch)) return null;
    try {
      final twitch = await _fetchTwitchGlobal();
      if (twitch.emotes.isEmpty) return null;
      return GlobalEmoteFetch(
        byProvider: {EmoteType.twitch: twitch.emotes},
        twitchCatalogUnlockIds: twitch.unlockIds,
      );
    } catch (e) {
      logDebug('[EmoteFetcher] twitch global refresh failed: $e');
      return null;
    }
  }

  /// Twitch-only channel refresh. Null on skip or failure.
  Future<ChannelEmoteFetch?> refreshTwitchChannel(
    String channel,
    String? broadcasterId,
  ) async {
    if (broadcasterId == null) return null;
    if (!_isProviderEnabled(EmoteType.twitch)) return null;
    try {
      final emotes = await TwitchEmoteProvider.fetchChannel(
        broadcasterId,
        accessToken: _accessToken(),
        channelName: channel,
      );
      if (emotes.isEmpty) return null;
      final nonSub = emotes.where((e) => !isTwitchSub(e)).toList();
      if (nonSub.isEmpty) return null;
      return ChannelEmoteFetch(byProvider: {EmoteType.twitch: nonSub});
    } catch (e) {
      logDebug('[EmoteFetcher] twitch refresh failed for $channel: $e');
      return null;
    }
  }

  /// Current 7TV set for reconcile (medium/high).
  Future<ChannelEmoteFetch?> reconcileSevenTv(
    String channel,
    String broadcasterId,
  ) async {
    if (_tier().index < EmoteFetchTier.medium.index) return null;
    if (!_isProviderEnabled(EmoteType.sevenTv)) return null;
    try {
      final resp = await _sevenTvChannelFetcher(broadcasterId);
      return ChannelEmoteFetch(
        byProvider: _providerMap(EmoteType.sevenTv, resp.emotes),
        sevenTvSetId: resp.emoteSetId,
        sevenTvUserId: resp.userId,
        sevenTvConnectionIndex: resp.connectionIndex >= 0
            ? resp.connectionIndex
            : null,
      );
    } catch (e) {
      logDebug('[EmoteFetcher] 7TV reconcile failed for $channel: $e');
      return null;
    }
  }

  /// One provider's global list; empty result retains the previous list.
  Future<GlobalEmoteFetch> fetchGlobalForProvider(EmoteType type) async {
    switch (type) {
      case EmoteType.twitch:
        final twitch = await _fetchTwitchGlobal();
        return GlobalEmoteFetch(
          byProvider: _providerMap(EmoteType.twitch, twitch.emotes),
          twitchCatalogUnlockIds: twitch.unlockIds,
        );
      case EmoteType.bttv:
        final emotes = await BttvEmoteProvider.fetchGlobal();
        return GlobalEmoteFetch(
          byProvider: _providerMap(EmoteType.bttv, emotes),
        );
      case EmoteType.ffz:
        final emotes = await FfzEmoteProvider.fetchGlobal();
        return GlobalEmoteFetch(
          byProvider: _providerMap(EmoteType.ffz, emotes),
        );
      case EmoteType.sevenTv:
        final emotes = await _sevenTvGlobalFetcher();
        return GlobalEmoteFetch(
          byProvider: _providerMap(EmoteType.sevenTv, emotes),
        );
    }
  }

  Future<ChannelEmoteFetch> fetchChannelForProvider(
    EmoteType type,
    String broadcasterId, {
    String? channelName,
  }) async {
    switch (type) {
      case EmoteType.twitch:
        final fetched = await TwitchEmoteProvider.fetchChannel(
          broadcasterId,
          accessToken: _accessToken(),
          channelName: channelName,
        );
        final nonSub = fetched.where((e) => !isTwitchSub(e)).toList();
        return ChannelEmoteFetch(
          byProvider: _providerMap(EmoteType.twitch, nonSub),
        );
      case EmoteType.bttv:
        final emotes = await BttvEmoteProvider.fetchChannel(broadcasterId);
        return ChannelEmoteFetch(
          byProvider: _providerMap(EmoteType.bttv, emotes),
        );
      case EmoteType.ffz:
        final emotes = await FfzEmoteProvider.fetchChannel(broadcasterId);
        return ChannelEmoteFetch(
          byProvider: _providerMap(EmoteType.ffz, emotes),
        );
      case EmoteType.sevenTv:
        final resp = await _sevenTvChannelFetcher(broadcasterId);
        return ChannelEmoteFetch(
          byProvider: _providerMap(EmoteType.sevenTv, resp.emotes),
          sevenTvSetId: resp.emoteSetId,
          sevenTvUserId: resp.userId,
          sevenTvConnectionIndex: resp.connectionIndex >= 0
              ? resp.connectionIndex
              : null,
        );
    }
  }

  /// Single-provider map; empty lists retain the previous list.
  static Map<EmoteType, List<Emote>> _providerMap(
    EmoteType type,
    List<Emote> emotes,
  ) => emotes.isEmpty ? const {} : {type: emotes};

  /// TTL varies by tier and connectivity (longer on cellular).
  Duration effectiveTtl() {
    switch (_tier()) {
      case EmoteFetchTier.low:
      case EmoteFetchTier.nothing:
        return _infiniteTtl;
      case EmoteFetchTier.medium:
        return const Duration(hours: 24);
      case EmoteFetchTier.high:
        return _isMobile() ? _mobileTtl : _wifiTtl;
    }
  }

  Future<List<Emote>> fetchSevenTvEmoteSet(String setId) =>
      _sevenTvGate.withPermit(() => _sevenTvEmoteSetFetcher(setId));

  /// Whether 7TV still has [emoteId]: true/false, null when unknown.
  Future<bool?> probeSevenTvEmote(String emoteId) {
    if (_disposed || emoteId.isEmpty) return Future.value(null);
    return _probeGate.withPermit(() {
      if (_disposed) return Future<bool?>.value(null);
      return _sevenTvEmoteExists(emoteId);
    });
  }

  Future<List<String>> fetchSevenTvOwnedSetIds(String twitchId) =>
      _sevenTvOwnedSetIds(twitchId);

  Future<Map<String, List<Emote>>> fetchUserEmotes(
    String userId, {
    String? accessToken,
  }) => _fetchUserEmotes(userId, accessToken: accessToken);

  Future<Map<String, String>?> resolveOwnerLogins(
    TwitchAuth auth,
    List<String> ids,
  ) => _resolveOwnerLogins(auth, ids);

  /// Defaults plus the unlockable catalogue (broadcaster_id=0).
  Future<({List<Emote> emotes, Set<String> unlockIds})>
  _fetchTwitchGlobal() async {
    List<Emote> defaults = const [];
    Object? defaultsError;
    List<Emote> unlockable = const [];
    Future<List<Emote>> getDefaults() async {
      try {
        return await TwitchEmoteProvider.fetchGlobal(
          accessToken: _accessToken(),
        );
      } catch (e) {
        defaultsError = e;
        return const [];
      }
    }

    Future<List<Emote>> getUnlockable() async {
      try {
        return await TwitchEmoteProvider.fetchGlobalUnlockable(
          accessToken: _accessToken(),
        );
      } catch (e) {
        logDebug('[EmoteFetcher] global unlockable emotes failed: $e');
        return const [];
      }
    }

    final results = await Future.wait([
      getDefaults(),
      getUnlockable(),
    ], eagerError: false);
    defaults = results[0];
    unlockable = results[1];
    if (defaultsError != null && defaults.isEmpty && unlockable.isEmpty) {
      throw defaultsError!;
    }
    final keys = emoteOverlayKeys(unlockable);
    if (unlockable.isEmpty) return (emotes: defaults, unlockIds: keys.ids);
    // Unlockable wins on code collision; dedup by id too.
    final merged = <Emote>[
      for (final e in defaults)
        if (!overlayCollides(e, keys)) e,
      ...unlockable,
    ];
    final seen = <String>{};
    return (
      emotes: [
        for (final e in merged)
          if (e.id.isEmpty || seen.add(e.id)) e,
      ],
      unlockIds: keys.ids,
    );
  }

  /// Builds the concurrent provider table for one fetch path.
  Map<EmoteType, Future<List<Emote>> Function()> _providerCalls(
    List<(EmoteType, Future<List<Emote>> Function())> fetches,
    void Function(EmoteType type, List<Emote> emotes) landed, {
    void Function()? onSettled,
  }) {
    final providers = <EmoteType, Future<List<Emote>> Function()>{};
    for (final (type, fetch) in fetches) {
      providers[type] = () async {
        try {
          if (!_isProviderEnabled(type)) return <Emote>[];
          final emotes = await fetch();
          if (emotes.isNotEmpty) landed(type, emotes);
          return emotes;
        } finally {
          onSettled?.call();
        }
      };
    }
    return providers;
  }

  /// Runs each provider, returning the types that threw.
  Future<Set<EmoteType>> _fetchConcurrent(
    Map<EmoteType, Future<List<Emote>> Function()> providers, {
    required int maxConcurrent,
  }) async {
    final sem = Semaphore(maxConcurrent);
    final failed = <EmoteType>{};
    final futures = <Future<void>>[];
    for (final entry in providers.entries) {
      futures.add(
        sem.withPermit(() async {
          try {
            await entry.value();
          } catch (e) {
            failed.add(entry.key);
            logDebug('[EmoteFetcher] ${entry.key.name} failed: $e');
          }
        }),
      );
    }
    await Future.wait(futures, eagerError: false);
    return failed;
  }
}
