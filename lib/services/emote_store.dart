import 'dart:collection';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../emotes/emote.dart';
import '../emotes/emote_catalog.dart';
import '../models/twitch_message.dart';
import '../util/signal.dart';
import 'emote_fetcher.dart';

/// One typed catalog change emitted by [EmoteStore].
///
/// [channel] null means a global change. A non-null [deltaCodes] marks a live
/// 7TV delta (typing, picker, and menus read it live). A null [deltaCodes] on
/// a channel change is a full refetch. [deadIds] are emotes a probe confirmed
/// gone from 7TV, and [addedCodes] are codes a live delta introduced.
class EmoteChange {
  const EmoteChange({
    required this.version,
    this.channel,
    this.deltaCodes,
    this.deadIds,
    this.addedCodes,
  });

  final int version;
  final String? channel;
  final Set<String>? deltaCodes;

  /// Emote ids 7TV reports as gone. Rows drop them and archive reads skip
  /// them, because their files no longer serve.
  final Set<String>? deadIds;

  /// Codes a live 7TV delta added. Rows baked before the emote existed can
  /// pick them up additively.
  final Set<String>? addedCodes;

  bool get isGlobal => channel == null;
}

/// Owns the emote catalog state: provider lists per scope, 7TV identity and
/// live sets, the merged lookup caches, and the id index.
///
/// Plain Dart object (no Riverpod, no Flutter). The manager feeds it fetches
/// and observes [EmoteChange]; the Riverpod notifier bridges that stream to
/// widgets. Personal 7TV emotes and account unlocks stay in the manager and
/// arrive as overlay parameters on the lookup methods.
class EmoteStore {
  // ── Change stream ───────────────────────────────────────────────────
  final _listeners = <void Function(EmoteChange)>[];
  bool _disposed = false;
  int _version = 0;
  EmoteChange? _lastChange;

  /// Catalog version. Rendered rows ignore it (tokens bake at ingest);
  /// typing, picker, and menus observe it through [lastChange].
  int get version => _version;

  /// Most recent change, or null before the first one.
  EmoteChange? get lastChange => _lastChange;

  void addListener(void Function(EmoteChange) listener) =>
      _listeners.add(listener);

  void removeListener(void Function(EmoteChange) listener) =>
      _listeners.remove(listener);

  /// Each provider list a fetch returned, for the archive's set history.
  /// Cache seeds, evictions and dropped providers never fire it.
  final fetched =
      ChatSignal<({String? channel, EmoteType provider, List<Emote> emotes})>();

  /// Each 7TV live change as it arrives; [renamed] maps id to new name.
  final sevenTvChanged =
      ChatSignal<
        ({
          String channel,
          List<Emote> added,
          List<String> removedIds,
          Map<String, String> renamed,
        })
      >();

  void dispose() {
    _disposed = true;
    _listeners.clear();
    fetched.clear();
    sevenTvChanged.clear();
  }

  /// Records a catalog change. [bumpVersion] false is the live 7TV delta
  /// path: derived lookups drop so new messages and typing see it, while
  /// rendered rows keep their baked tokens. Drops the affected merged cache
  /// and notifies.
  void emitChange({
    String? channel,
    Set<String>? deltaCodes,
    Set<String>? deadIds,
    Set<String>? addedCodes,
    bool bumpVersion = true,
  }) {
    if (_disposed) return;
    if (bumpVersion) _version++;
    final change = EmoteChange(
      version: _version,
      channel: channel,
      deltaCodes: deltaCodes,
      deadIds: deadIds,
      addedCodes: addedCodes,
    );
    _lastChange = change;
    _dropEmoteIndex();
    if (channel != null) {
      _dropMergedCaches(channel);
    } else {
      _clearMergedCaches();
      _foreignOverlayCache.clear();
    }
    for (final listener in List.of(_listeners)) {
      listener(change);
    }
  }

  /// Emits a global full change (fetch, personal set, visibility, account
  /// reset, additive grant). Rendered rows ignore it; live surfaces re-read.
  void notifyCatalogChanged() => emitChange(channel: null);

  /// Records a config-only update (tier, auto mode) without bumping the
  /// version: catalog data is unchanged, live surfaces just re-read.
  void notifyConfigChanged() => emitChange(channel: null, bumpVersion: false);

  /// Clears derived visibility caches and emits: disabled providers and
  /// unlisted 7TV change what new messages, typing, and picker resolve.
  void notifyVisibilityChanged() {
    _subsByChannelCache = null;
    emitChange(channel: null);
  }

  final _deadIds = <String>{};

  /// Emote ids a probe confirmed gone from 7TV. Reads and rendered rows treat
  /// them as absent for the rest of the session.
  Set<String> get deadIds => _deadIds;

  List<Emote> _liveSevenTv(Iterable<Emote> emotes) => [
    for (final e in emotes)
      if (!_deadIds.contains(e.id)) e,
  ];

  EmoteCatalog _withoutDead(EmoteCatalog catalog) {
    if (_deadIds.isEmpty) return catalog;
    return catalog.copyWith(
      sevenTvGlobal: _liveSevenTv(catalog.sevenTvGlobal),
      sevenTvChannel: _liveSevenTv(catalog.sevenTvChannel),
    );
  }

  /// Drops [ids] from every 7TV list and the pool, then emits a global change
  /// carrying them so buffered rows and archive reads skip the dead emotes.
  void markDead(Iterable<String> ids) {
    if (_disposed) return;
    final dead = {
      for (final id in ids)
        if (id.isNotEmpty && _deadIds.add(id)) id,
    };
    if (dead.isEmpty) return;
    _pool.removeWhere((id, _) => dead.contains(id));
    List<Emote> live(List<Emote> list) => [
      for (final e in list)
        if (!dead.contains(e.id)) e,
    ];
    _globalCatalog = _globalCatalog.withList(
      EmoteScope.global,
      EmoteType.sevenTv,
      live(_globalCatalog.sevenTvGlobal),
    );
    for (final channel in _channelCatalogs.keys.toList()) {
      final catalog = _channelCatalogs[channel]!;
      _channelCatalogs[channel] = catalog.withList(
        EmoteScope.channel,
        EmoteType.sevenTv,
        live(catalog.sevenTvChannel),
      );
      final stash = _sevenTvLive[channel];
      if (stash != null) _sevenTvLive[channel] = live(stash);
    }
    emitChange(channel: null, deadIds: dead);
  }

  // ── Catalog state ───────────────────────────────────────────────────
  // Global provider catalog plus an attempted flag. The catalog persists
  // list-for-list, so per-provider retention and toggle rebuilds need no
  // lossy reconstruction.
  EmoteCatalog _globalCatalog = EmoteCatalog();
  bool _globalAttempted = false;
  // Epoch per scope: a forced refresh or evict bumps it, so a commit from an
  // older in-flight fetch is dropped instead of overwriting newer state.
  int _globalEpoch = 0;
  // Per-channel emote metadata (code maps, not image bytes: decoded pixels
  // and disk files are shared by URL across channels). One catalog per joined
  // channel; evictChannel frees it on leave, so no cap is kept.
  final _channelCatalogs = <String, EmoteCatalog>{};
  final _channelEpoch = <String, int>{};
  // Account generation folded into every channel epoch, so an account switch
  // drops all in-flight channel commits without tracking each one.
  int _channelEpochBase = 0;
  final _channelFetchTimes = <String, DateTime>{};
  // Channels holding a full provider catalog (fetch or disk seed). Subs from
  // USERSTATE or a stray 7TV delta create a catalog without filling it.
  final _channelLoaded = <String>{};
  final _emotesResolvedChannels = <String>{};
  final _sevenTvEmoteSetIds = <String, String>{};
  final _sevenTvUserIds = <String, String>{};
  // Index of the channel's Twitch connection in the 7TV user's list, so a set
  // switch on another platform is not applied to this channel.
  final _sevenTvConnectionIndexes = <String, int>{};
  // Live 7TV list; re-applied after fetch rebuilds to avoid clobbering.
  final _sevenTvLive = <String, List<Emote>>{};
  // Channels whose 7TV list came from a full fetch (or a disk seed), so a
  // live delta can be stashed and re-applied over later rebuilds.
  final _sevenTvFull = <String>{};
  // Merged emotes: channel overrides global, personal 7TV merges everywhere.
  // Cached until the next emit clears it. Split from the personal variant so
  // other senders never inherit the viewer's private emotes from the cache.
  final _mergedCache = <String, EmoteLookup?>{};
  final _mergedPersonalCache = <String, EmoteLookup?>{};
  // Per-sender foreign overlays keyed by the sender's lookup object. The
  // overlay depends only on global visibility settings, not the channel, so
  // one global cache serves every channel. The merged view wraps the current
  // channel's base at read time.
  final _foreignOverlayCache = <EmoteLookup, Map<String, Emote>>{};

  /// Cache bound. An entry is one sender's own set, not the channel map, so a
  /// few dozen ride out a busy chat while the bound stays small.
  static const maxForeignOverlays = 32;

  /// Cached foreign overlays, for the bound test.
  @visibleForTesting
  int get foreignOverlayCount => _foreignOverlayCache.length;

  // Locked Twitch emotes (subs/bits) the account actually unlocked, from the
  // entitlement fetch. The channel list also contains bits the viewer never
  // cheered; those stay for rendering the sender but are never shared into
  // other channels' autocomplete or picker.
  final _ownedTwitchIds = <String>{};
  Map<String, List<Emote>>? _subsByChannelCache;

  final Set<EmoteType> _disabledProviders = {};
  bool _allowUnlisted7tv = false;

  int get globalEpoch => _globalEpoch;

  int bumpGlobalEpoch() => _globalEpoch = _globalEpoch + 1;

  int channelEpoch(String channel) =>
      (_channelEpoch[channel] ?? 0) + _channelEpochBase;

  int bumpChannelEpoch(String channel) {
    _channelEpoch[channel] = (_channelEpoch[channel] ?? 0) + 1;
    return channelEpoch(channel);
  }

  DateTime? channelFetchTime(String channel) => _channelFetchTimes[channel];

  bool get hasGlobalCache => _globalAttempted;

  EmoteCatalog get globalCatalog => _globalCatalog;

  EmoteCatalog? channelCatalog(String channel) => _channelCatalogs[channel];

  List<String> get channelNames => _channelCatalogs.keys.toList();

  bool hasChannelCache(String channel) => _channelCatalogs.containsKey(channel);

  /// Whether a message parsed for [channel] now sees every catalog it can:
  /// globals attempted and the channel's providers loaded.
  bool catalogComplete(String channel) =>
      _globalAttempted && _channelLoaded.contains(channel);

  // ── Provider visibility ─────────────────────────────────────────────
  void setProviderVisibility(Set<EmoteType> disabled, bool allowUnlisted) {
    _disabledProviders
      ..clear()
      ..addAll(disabled);
    _allowUnlisted7tv = allowUnlisted;
  }

  bool isProviderEnabled(EmoteType type) => !_disabledProviders.contains(type);

  Set<EmoteType> get disabledProviders => Set.unmodifiable(_disabledProviders);

  bool get allowUnlisted7tv => _allowUnlisted7tv;

  /// Sets unlisted 7TV rendering; true when the value actually changed.
  bool setAllowUnlisted(bool allowed) {
    if (allowed == _allowUnlisted7tv) return false;
    _allowUnlisted7tv = allowed;
    return true;
  }

  // ── Canonical pool ────────────────────────────────────────────────
  // Every Emote instance live surfaces share, keyed by id. Merge exits,
  // commits, seeds, deltas, and the tokenizer all intern through here, so
  // repeated lookups, picker tabs, and baked message tokens
  // hold identical() instances for the same id. Last write wins; merge
  // order is deterministic, so the pool converges to the merge winner on
  // every read, and every pool write coincides with merged-cache
  // invalidation. Empty ids are never pooled and pass through untouched.
  final _pool = <String, Emote>{};

  /// Returns the canonical instance for [e]'s id, storing it first when the
  /// pool holds a different object. Pass every externally built emote
  /// (fetch decode, disk decode, fallback synthesis, renames, overlays)
  /// through here before serving it.
  Emote intern(Emote e) {
    if (e.id.isEmpty) return e;
    final existing = _pool[e.id];
    if (identical(existing, e)) return e;
    _pool[e.id] = e;
    return e;
  }

  List<Emote> _internAll(List<Emote> emotes) {
    if (emotes.isEmpty) return emotes;
    return [for (final e in emotes) intern(e)];
  }

  EmoteLookup _internLookup(EmoteLookup lookup) => EmoteLookup(
    byCode: {
      for (final entry in lookup.byCode.entries) entry.key: intern(entry.value),
    },
    suggestions: [for (final e in lookup.suggestions) intern(e)],
  );

  /// Drops pooled ids no retained catalog references, and the id index that
  /// mirrors them, so a closed channel frees here. Memory hygiene only: served
  /// identical() across an evict is best-effort, baked tokens keep their ref.
  void _prunePool() {
    _dropEmoteIndex();
    if (_pool.isEmpty) return;
    final live = <String>{};
    void addAll(Iterable<Emote> emotes) {
      for (final e in emotes) {
        if (e.id.isNotEmpty) live.add(e.id);
      }
    }

    addAll(_globalCatalog.globalProviderEmotes());
    for (final catalog in _channelCatalogs.values) {
      addAll(catalog.twitchSubs);
      addAll(catalog.channelProviderEmotes());
    }
    _pool.removeWhere((id, _) => !live.contains(id));
  }

  // ── Static emote helpers ────────────────────────────────────────────
  /// Twitch emotes that need sender proof: they render only from the IRC
  /// `emotes` tag, never from a bare word match. Covers sub, follower, and
  /// bits tiers. Globals and unlockables stay word-matchable.
  static bool isTwitchLocked(Emote e) =>
      e.meta is TwitchMeta &&
      (e.meta as TwitchMeta).kind != TwitchEmoteKind.standard;

  /// Fallback image URL for a Twitch emote id the API map does not contain.
  static String twitchFallbackUrl(String id) =>
      'https://static-cdn.jtvnw.net/emoticons/v2/$id/default/dark/3.0';

  /// Shared tokenizer: Twitch positional emotes first, then word matches.
  /// Locked Twitch emotes never match by word; everything else does.
  /// [intern] canonicalizes served instances (store pool); omitted outside
  /// the mixer, where identity does not matter. [emotesOnly] drops the plain
  /// text tokens, for callers that keep only emote positions (message stamps).
  static List<EmoteToken> tokenize({
    required String text,
    required List<EmotePosition>? positions,
    required Map<String, Emote> byCode,
    Emote Function(Emote)? intern,
    bool emotesOnly = false,
  }) {
    final tokens = <EmoteToken>[];
    final sortedPos = positions ?? const <EmotePosition>[];
    var twitchIdx = 0;
    final canonical = intern ?? _identityEmote;

    EmotePosition? posAt(int i) {
      while (twitchIdx < sortedPos.length &&
          sortedPos[twitchIdx].endIndex <= i) {
        twitchIdx++;
      }
      if (twitchIdx < sortedPos.length &&
          i >= sortedPos[twitchIdx].startIndex) {
        return sortedPos[twitchIdx];
      }
      return null;
    }

    var i = 0;
    while (i < text.length) {
      final pos = posAt(i);
      if (pos != null) {
        // Resolve by id so a same-code third-party emote cannot replace it.
        final known = byCode[pos.emoteCode];
        final emote = canonical(
          (known != null && known.id == pos.emoteId ? known : null) ??
              Emote(
                id: pos.emoteId,
                code: pos.emoteCode,
                meta: const TwitchMeta(kind: TwitchEmoteKind.standard),
                scales: {EmoteScale.large: twitchFallbackUrl(pos.emoteId)},
              ),
        );
        tokens.add(
          EmoteToken(
            emote: emote,
            text: text.substring(i, pos.endIndex),
            start: i,
            end: pos.endIndex,
          ),
        );
        i = pos.endIndex;
        continue;
      }

      if (text[i] == ' ' || text[i] == '\t' || text[i] == '\n') {
        final start = i;
        while (i < text.length &&
            (text[i] == ' ' || text[i] == '\t' || text[i] == '\n')) {
          i++;
        }
        if (!emotesOnly) {
          tokens.add(
            EmoteToken(text: text.substring(start, i), start: start, end: i),
          );
        }
        continue;
      }

      final start = i;
      while (i < text.length &&
          text[i] != ' ' &&
          text[i] != '\t' &&
          text[i] != '\n' &&
          posAt(i) == null) {
        i++;
      }
      final word = text.substring(start, i);
      final emote = byCode[word];
      if (emote != null && !isTwitchLocked(emote)) {
        tokens.add(
          EmoteToken(emote: canonical(emote), text: word, start: start, end: i),
        );
      } else if (!emotesOnly) {
        tokens.add(EmoteToken(text: word, start: start, end: i));
      }
    }
    return tokens;
  }

  static Emote _identityEmote(Emote e) => e;

  // ── Lookups ─────────────────────────────────────────────────────────
  /// Merged emotes for [channel]: channel overrides global, personal 7TV and
  /// account unlocks overlay everywhere. Cached until the next emit.
  EmoteLookup? byCode(
    String channel, {
    Iterable<Emote> personal = const [],
    Iterable<Emote> unlocks = const [],
  }) {
    final cache = personal.isEmpty ? _mergedCache : _mergedPersonalCache;
    final cached = cache[channel];
    if (cached != null) return cached;
    final channelCatalog = _withSharedSubs(channel);
    final hasGlobalData =
        _globalCatalog.isNotEmpty || unlocks.isNotEmpty || personal.isNotEmpty;
    EmoteLookup? result;
    if (channelCatalog == null && !hasGlobalData) {
      result = null;
    } else {
      result = _buildLookup(
        global: _globalCatalog,
        channel: channelCatalog,
        personal: personal,
        unlocks: unlocks,
      );
    }
    cache[channel] = result;
    return result;
  }

  // Drops both merged variants for [channel]; they differ only by the
  // viewer's personal overlay.
  void _dropMergedCaches(String channel) {
    _mergedCache.remove(channel);
    _mergedPersonalCache.remove(channel);
  }

  void _clearMergedCaches() {
    _mergedCache.clear();
    _mergedPersonalCache.clear();
  }

  /// [channel]'s catalog with the subs and bits emotes stored under every
  /// other channel added, so they resolve wherever the account can send
  /// them. Follower emotes stay in their home channel.
  EmoteCatalog? _withSharedSubs(String channel) {
    final own = _channelCatalogs[channel];
    List<Emote>? merged;
    Set<String>? seenCodes;
    Set<String>? seenIds;
    for (final entry in _channelCatalogs.entries) {
      if (entry.key == channel) continue;
      for (final e in entry.value.twitchSubs) {
        final meta = e.meta;
        if (meta is! TwitchMeta || isTwitchFollower(e)) {
          continue;
        }
        // A channel's list holds bits/subs the viewer never unlocked. Only
        // the entitlement fetch grants cross-channel use; the rest stay in
        // their home channel for rendering other senders' messages.
        if (isTwitchLocked(e) && !_ownedTwitchIds.contains(e.id)) {
          continue;
        }
        if (merged == null) {
          merged = [...?own?.twitchSubs];
          seenCodes = {for (final s in merged) s.code};
          seenIds = {for (final s in merged) s.id};
        }
        if (!seenIds!.contains(e.id) && seenCodes!.add(e.code)) {
          seenIds.add(e.id);
          merged.add(e);
        }
      }
    }
    if (merged == null) return own;
    return (own ?? EmoteCatalog()).copyWith(twitchSubs: merged);
  }

  /// Map for one message: channel sets plus the sender's personal 7TV emotes
  /// underneath. Foreign codes never leak into other senders' messages.
  /// [foreign] is the caller's per-sender lookup, null when unknown.
  EmoteLookup? byCodeForSender(
    String channel, {
    Iterable<Emote> personal = const [],
    Iterable<Emote> unlocks = const [],
    EmoteLookup? foreign,
  }) {
    final base = byCode(channel, personal: personal, unlocks: unlocks);
    if (foreign == null || foreign.byCode.isEmpty) return base;
    final overlay = _foreignOverlayCache[foreign] ??= _buildForeignOverlay(
      foreign,
    );
    if (overlay.isEmpty) return base;
    final mergedByCode = base == null
        ? overlay
        : _ForeignByCode(base.byCode, overlay);
    return EmoteLookup(
      byCode: mergedByCode,
      suggestionsBuilder: () =>
          mergedByCode.values.toList()
            ..sort((a, b) => a.code.compareTo(b.code)),
    );
  }

  Map<String, Emote> _buildForeignOverlay(EmoteLookup foreign) {
    final visible = _filterVisible(foreign);
    if (visible == null || visible.byCode.isEmpty) return const {};
    if (_foreignOverlayCache.length >= maxForeignOverlays) {
      _foreignOverlayCache.remove(_foreignOverlayCache.keys.first);
    }
    return {
      for (final entry in visible.byCode.entries)
        entry.key: intern(entry.value),
    };
  }

  // Catalog merge plus the per-account unlock overlay and visibility
  // filters. Winners are interned so every served lookup shares the pool.
  // Callers cache the result in one of the merged caches.
  EmoteLookup _buildLookup({
    required EmoteCatalog global,
    EmoteCatalog? channel,
    Iterable<Emote> personal = const [],
    Iterable<Emote> unlocks = const [],
  }) => _internLookup(
    mergeEmoteLookup(
      global: global,
      channel: channel,
      personal: personal,
      accountUnlocks: unlocks,
      disabledProviders: _disabledProviders,
      allowUnlisted7tv: _allowUnlisted7tv,
    ),
  );

  /// What the viewer can type in [channel]: the merged, visibility-filtered
  /// suggestion list. Owned subs are already fanned into every channel, and
  /// follower emotes only exist in their home channel, so no extra merge.
  List<Emote> sendableEmotes(
    String channel, {
    Iterable<Emote> personal = const [],
    Iterable<Emote> unlocks = const [],
  }) =>
      byCode(channel, personal: personal, unlocks: unlocks)?.suggestions ??
      const [];

  /// Subscriber emotes grouped by owner, with [pinnedChannel] first.
  /// Follower emotes are home-channel only: only the focused channel keeps
  /// its followers, so swiping away hides them. Subs and bits stay global.
  /// A null or empty [pinnedChannel] hides all followers.
  Map<String, List<Emote>> subsGrouped({String? pinnedChannel}) {
    final grouped = Map<String, List<Emote>>.of(subscriberEmotesByChannel());
    final channel = pinnedChannel;
    if (channel == null || channel.isEmpty) {
      return _withoutFollowers(grouped);
    }
    final lower = channel.toLowerCase();
    final filtered = <String, List<Emote>>{};
    for (final entry in grouped.entries) {
      final list = entry.value
          .where(
            (e) =>
                !isTwitchFollower(e) ||
                _followerOwner(e, entry.key).toLowerCase() == lower,
          )
          .toList();
      if (list.isNotEmpty) filtered[entry.key] = list;
    }
    final pinned = filtered.remove(channel);
    if (pinned == null) return filtered;
    return {channel: pinned, ...filtered};
  }

  static String _followerOwner(Emote e, String groupKey) {
    final meta = e.meta as TwitchMeta;
    return meta.ownerChannel ?? meta.ownerId ?? groupKey;
  }

  static Map<String, List<Emote>> _withoutFollowers(
    Map<String, List<Emote>> grouped,
  ) {
    final result = <String, List<Emote>>{};
    for (final entry in grouped.entries) {
      final list = entry.value.where((e) => !isTwitchFollower(e)).toList();
      if (list.isNotEmpty) result[entry.key] = list;
    }
    return result;
  }

  /// Channel picker tab: slice of the same base mixer chat renders from,
  /// filtered to channel scope. Status-gated Twitch emotes (subs, followers,
  /// bitstier) live in the subs tab instead: they only render from the IRC
  /// tag, so listing them here implies anyone can use them. Visibility
  /// matches chat: disabled providers and hidden unlisted 7TV stay out.
  List<Emote> channelTabEmotes(
    String channel, {
    Iterable<Emote> personal = const [],
    Iterable<Emote> unlocks = const [],
  }) {
    final base = byCode(channel, personal: personal, unlocks: unlocks);
    if (base == null) return [];
    return base.suggestions
        .where((e) => e.scope == EmoteScope.channel && !isTwitchLocked(e))
        .toList();
  }

  // Global emotes by provider, in display order, sorted by code.
  Map<String, List<Emote>> globalEmotesByProvider({
    Iterable<Emote> personal = const [],
    Iterable<Emote> unlocks = const [],
  }) {
    final lookup = _buildLookup(
      global: _globalCatalog,
      personal: personal,
      unlocks: unlocks,
    );
    return _byProvider(lookup.suggestions);
  }

  /// The channel tab grouped like [globalEmotesByProvider].
  Map<String, List<Emote>> channelEmotesByProvider(
    String channel, {
    Iterable<Emote> personal = const [],
    Iterable<Emote> unlocks = const [],
  }) => _byProvider(
    channelTabEmotes(channel, personal: personal, unlocks: unlocks),
  );

  // Provider sections in display order, each keeping the input order. Hype
  // Train rewards follow Twitch in their own section.
  static Map<String, List<Emote>> _byProvider(Iterable<Emote> emotes) {
    final grouped = <EmoteType, List<Emote>>{};
    final hypeTrain = <Emote>[];
    for (final e in emotes) {
      if (e.meta case TwitchMeta(hypeTrain: true)) {
        hypeTrain.add(e);
      } else {
        (grouped[e.type] ??= []).add(e);
      }
    }
    final result = <String, List<Emote>>{};
    for (final t in _globalSortPriority.keys) {
      final list = grouped[t];
      if (list != null && list.isNotEmpty) {
        result[_globalProviderLabels[t] ?? ''] = list;
      }
      if (t == EmoteType.twitch && hypeTrain.isNotEmpty) {
        result['Hype Train'] = hypeTrain;
      }
    }
    return result;
  }

  Map<String, List<Emote>> subscriberEmotesByChannel() {
    if (!isProviderEnabled(EmoteType.twitch)) return {};
    final cached = _subsByChannelCache;
    if (cached != null) return cached;
    // Group status-gated emotes (subs, followers, bitstier) by
    // ownerChannel (or ownerId), dedup by id.
    final byOwner = <String, Emote>{};
    final ownerOf = <String, String>{};
    final keys = _channelCatalogs.keys.toList()..sort();
    for (final channel in keys) {
      final raw = _channelCatalogs[channel]?.twitchSubs;
      if (raw == null) continue;
      // Served to the subs tab: intern so cells hold pool instances
      // identical() to the merged lookups and baked tokens.
      for (final e in _internAll(raw)) {
        if (!isTwitchLocked(e)) continue;
        // Channel lists carry bits/subs the account never unlocked. The
        // Subs tab is the account's grants, not every channel's catalogue.
        // Followers stay grouped under their home channel.
        if (!isTwitchFollower(e) && !_ownedTwitchIds.contains(e.id)) continue;
        final meta = e.meta as TwitchMeta;
        final key = e.id.isNotEmpty
            ? e.id
            : '${e.code}|${meta.ownerChannel ?? channel}';
        if (byOwner.containsKey(key)) continue;
        byOwner[key] = e;
        ownerOf[key] = meta.ownerChannel ?? meta.ownerId ?? channel;
      }
    }
    final grouped = <String, List<Emote>>{};
    for (final entry in byOwner.entries) {
      (grouped[ownerOf[entry.key] ?? ''] ??= []).add(entry.value);
    }
    final owners = grouped.keys.toList()..sort();
    final result = <String, List<Emote>>{};
    for (final owner in owners) {
      result[owner] = grouped[owner]!;
    }
    for (final list in result.values) {
      list.sort((a, b) => a.code.compareTo(b.code));
    }
    return _subsByChannelCache = result;
  }

  /// Resolve an emote by ID. Explicit overlay params win (caller's freshest
  /// context), then the pool, after a lazy index rebuild when a catalog
  /// changed. Served instances are always pooled.
  Emote? emoteById(
    String id, {
    Iterable<Emote> personal = const [],
    Iterable<Emote> unlocks = const [],
  }) {
    for (final e in personal) {
      if (e.id == id) return intern(e);
    }
    for (final e in unlocks) {
      if (e.id == id) return intern(e);
    }
    if (_emoteIndexDirty) _rebuildEmoteIndex();
    return _pool[id];
  }

  // Hot-path id index; rebuilt lazily after a catalog change.
  Map<String, Emote> _emoteIndex = {};
  bool _emoteIndexDirty = true;

  /// Drops the index and marks it stale. A kept stale index holds every emote
  /// of a closed channel or a replaced provider list alive until the next
  /// [emoteById] rebuilds it.
  void _dropEmoteIndex() {
    _emoteIndex = <String, Emote>{};
    _emoteIndexDirty = true;
  }

  /// Whether the id index holds [id], for the retention test.
  @visibleForTesting
  bool indexesEmote(String id) => _emoteIndex.containsKey(id);

  void _rebuildEmoteIndex() {
    final index = <String, Emote>{};
    void addAll(Iterable<Emote> emotes) {
      for (final e in emotes) {
        if (e.id.isEmpty) continue;
        if (_deadIds.contains(e.id)) continue;
        // putIfAbsent keeps scan-order precedence on id collisions; the
        // intern converges the pool to the same winner.
        index.putIfAbsent(e.id, () => intern(e));
      }
    }

    addAll(_globalCatalog.globalProviderEmotes());
    for (final catalog in _channelCatalogs.values) {
      addAll(catalog.twitchSubs);
      addAll(catalog.channelProviderEmotes());
    }
    _emoteIndex = index;
    _emoteIndexDirty = false;
  }

  // Filters disabled providers and unlisted 7TV from an already-merged lookup.
  EmoteLookup? _filterVisible(EmoteLookup? lookup) {
    if (lookup == null) return null;
    final hideUnlisted = !_allowUnlisted7tv;
    if (_disabledProviders.isEmpty && !hideUnlisted) return lookup;
    final visible = lookup.suggestions.where((e) {
      if (_disabledProviders.contains(e.type)) return false;
      final meta = e.meta;
      if (hideUnlisted && meta is SevenTvMeta && meta.unlisted) return false;
      return true;
    }).toList();
    return EmoteLookup(
      byCode: {for (final e in visible) e.code: e},
      suggestions: visible,
    );
  }

  // Channel-only merged view for live 7TV delta diffs (no global, no
  // personal, unlisted included). Winners are interned for pool convergence.
  // The picker channel tab doesn't use this: it slices the mixer chat
  // renders from.
  EmoteLookup _channelLookup(String channel) => _internLookup(
    mergeEmoteLookup(
      global: EmoteCatalog(),
      channel: _channelCatalogs[channel],
      disabledProviders: _disabledProviders,
      allowUnlisted7tv: true,
    ),
  );

  // Display order for global grid (differs from dedup priority).
  static const _globalSortPriority = {
    EmoteType.sevenTv: 0,
    EmoteType.twitch: 1,
    EmoteType.bttv: 2,
    EmoteType.ffz: 3,
  };

  static const _globalProviderLabels = {
    EmoteType.sevenTv: 'SevenTV',
    EmoteType.twitch: 'Twitch',
    EmoteType.bttv: 'BetterTTV',
    EmoteType.ffz: 'FrankerFaceZ',
  };

  // ── Commits ─────────────────────────────────────────────────────────
  /// Seeds the resolved global catalog from a disk cache at [epoch]. A stale
  /// epoch is dropped. Emits a global change.
  bool seedGlobalFromCache(int epoch, EmoteCatalog cached) {
    if (epoch != _globalEpoch) return false;
    _globalCatalog = _withoutDead(cached);
    _globalAttempted = true;
    emitChange(channel: null);
    return true;
  }

  /// Fills empty global lists from a disk seed at [epoch]. No emit: the
  /// caller emits once the fetch settles.
  bool fillMissingGlobal(int epoch, EmoteCatalog seed) {
    if (epoch != _globalEpoch) return false;
    _globalCatalog = _globalCatalog.fillMissing(_withoutDead(seed));
    _emoteIndexDirty = true;
    _globalAttempted = true;
    return true;
  }

  /// Applies one global fetch at [epoch]. A stale epoch is dropped so an
  /// in-flight fetch that lands after an evict or forced reload cannot
  /// overwrite newer state.
  bool commitGlobal(int epoch, GlobalEmoteFetch fetch, {bool partial = false}) {
    if (epoch != _globalEpoch) return false;
    // One provider landing early shows its emotes without marking the
    // catalog complete, or rows baked meanwhile would never heal.
    if (!partial) _globalAttempted = true;
    if (fetch.byProvider.isEmpty) {
      // Nothing new: a retained catalog still counts as applied. Report
      // whether data is present so a no-op failure keeps the persisted cache.
      return _globalCatalog.isNotEmpty;
    }
    final before = _globalCatalog.sevenTvGlobal;
    var catalog = _globalCatalog;
    for (final entry in fetch.byProvider.entries) {
      catalog = catalog.withList(EmoteScope.global, entry.key, entry.value);
    }
    _globalCatalog = _withoutDead(catalog);
    emitChange(
      channel: null,
      addedCodes: _addedCodes(before, catalog.sevenTvGlobal),
    );
    _emitFetched(null, fetch.byProvider);
    return true;
  }

  /// Seeds a channel catalog from a disk cache and re-applies live 7TV deltas.
  /// Emits a channel full change.
  void seedChannelFromCache(
    String channel,
    EmoteCatalog cached,
    List<Emote> existingSubs,
  ) {
    _channelCatalogs[channel] = _withoutDead(
      cached,
    ).copyWith(twitchSubs: existingSubs);
    _channelLoaded.add(channel);
    _sevenTvFull.add(channel);
    _reapplyLiveSevenTv(channel);
    emitChange(channel: channel);
  }

  /// Fills empty channel lists from a disk seed. No emit.
  void fillMissingChannel(String channel, EmoteCatalog seed) {
    _channelCatalogs[channel] = (_channelCatalogs[channel] ?? EmoteCatalog())
        .fillMissing(_withoutDead(seed));
    _emoteIndexDirty = true;
  }

  /// Applies one channel fetch at [epoch]. A stale epoch is dropped so an
  /// in-flight fetch that lands after an evict or forced resolve cannot
  /// resurrect the channel. Missing providers keep their retained list; the
  /// stored subs and 7TV identity are preserved.
  bool commitChannel(
    String channel,
    int epoch,
    ChannelEmoteFetch fetch, {
    bool partial = false,
    bool stamp = true,
  }) {
    if (epoch != channelEpoch(channel)) return false;
    // No provider lists and no 7TV identity: keep the retained lists, skip the
    // freshness stamp and emit, and report a retained catalog so the caller
    // can still refresh the persisted tier tag.
    if (fetch.byProvider.isEmpty &&
        fetch.sevenTvSetId == null &&
        fetch.sevenTvUserId == null) {
      return _channelCatalogs.containsKey(channel);
    }

    if (fetch.sevenTvSetId != null) {
      _sevenTvEmoteSetIds[channel] = fetch.sevenTvSetId!;
    }
    if (fetch.sevenTvUserId != null) {
      _sevenTvUserIds[channel] = fetch.sevenTvUserId!;
    }
    final connectionIndex = fetch.sevenTvConnectionIndex;
    if (connectionIndex != null && connectionIndex >= 0) {
      _sevenTvConnectionIndexes[channel] = connectionIndex;
    }
    final before = _channelCatalogs[channel]?.sevenTvChannel;
    var catalog = _channelCatalogs[channel] ?? EmoteCatalog();
    for (final entry in fetch.byProvider.entries) {
      catalog = catalog.withList(EmoteScope.channel, entry.key, entry.value);
    }
    // Subs stay owned by storeUserTwitchEmotes; only non-sub Twitch entries
    // are re-merged here. Followers count as subs (see _buildPerChannelEmotes).
    final twitchNonSub = fetch.byProvider[EmoteType.twitch];
    if (twitchNonSub != null) {
      final subs = catalog.twitchSubs
          .where((e) => isTwitchSub(e) || isTwitchFollower(e))
          .toList();
      catalog = catalog.copyWith(
        twitchSubs: [...subs, ...twitchNonSub.where(isTwitchLocked)],
      );
      _subsByChannelCache = null;
      // Other channels' lookups include this channel's bits and subs.
      _clearMergedCaches();
      _foreignOverlayCache.clear();
    }
    _channelCatalogs[channel] = _withoutDead(catalog);
    // Like commitGlobal: an early provider doesn't make the channel loaded.
    if (fetch.byProvider.isNotEmpty && !partial) _channelLoaded.add(channel);
    // A fetched 7TV list is a full snapshot; deltas can now be stashed and
    // re-applied over later rebuilds.
    if (fetch.byProvider[EmoteType.sevenTv] != null) {
      _sevenTvFull.add(channel);
    }
    _reapplyLiveSevenTv(channel);
    if (stamp) _channelFetchTimes[channel] = DateTime.now();
    emitChange(
      channel: channel,
      addedCodes: _addedCodes(
        before,
        _channelCatalogs[channel]?.sevenTvChannel,
      ),
    );
    _emitFetched(channel, fetch.byProvider);
    return true;
  }

  /// Codes present now that were not there before; null when none.
  static Set<String>? _addedCodes(List<Emote>? before, List<Emote>? after) {
    final old = {for (final e in before ?? const <Emote>[]) e.code};
    final added = {
      for (final e in after ?? const <Emote>[])
        if (!old.contains(e.code)) e.code,
    };
    return added.isEmpty ? null : added;
  }

  void _emitFetched(String? channel, Map<EmoteType, List<Emote>> lists) {
    for (final e in lists.entries) {
      fetched.emit((channel: channel, provider: e.key, emotes: e.value));
    }
  }

  // Re-applies live 7TV delta after fetch rebuild.
  void _reapplyLiveSevenTv(String channel) {
    final live = _sevenTvLive[channel];
    if (live == null) return;
    final catalog = _channelCatalogs[channel];
    if (catalog == null) return;
    _channelCatalogs[channel] = catalog.copyWith(sevenTvChannel: live);
  }

  /// Whether the channel's 7TV list is a full set (fetched or cached), not a
  /// partial view built from deltas.
  bool isSevenTvFull(String channel) => _sevenTvFull.contains(channel);

  /// Drops stale live 7TV deltas when a full fetched set is authoritative.
  void dropLiveSevenTv(String channel) {
    _sevenTvLive.remove(channel);
  }

  /// Sets the live 7TV view after a reconciled snapshot has been committed.
  void setLiveSevenTv(String channel, List<Emote> emotes) {
    if (!_sevenTvFull.contains(channel)) return;
    _sevenTvLive[channel] = [
      for (final emote in emotes)
        if (!_deadIds.contains(emote.id)) emote,
    ];
  }

  /// Stores owner-less emote-set results (per-account channel subs), fanning
  /// each owner list into its channel. Notifies only channels whose stored
  /// subscription list actually changed. An empty list is skipped unless
  /// [authoritative] (a successful full fetch), which clears the channel's
  /// stored subs.
  void storeUserTwitchEmotes(
    Map<String, List<Emote>> perChannel, {
    bool authoritative = false,
  }) {
    // The entitlement fetch replaces the owned set: lapsed grants drop out.
    if (authoritative) _ownedTwitchIds.clear();
    final changedChannels = <String>[];
    for (final entry in perChannel.entries) {
      final channel = entry.key;
      final emotes = entry.value;
      if (emotes.isEmpty && !authoritative) continue;
      final catalog = _channelCatalogs[channel] ?? EmoteCatalog();
      for (final e in emotes) {
        if (isTwitchLocked(e) && e.id.isNotEmpty) {
          _ownedTwitchIds.add(e.id);
        }
      }
      final existing = catalog.twitchSubs;
      // Fresh first, then non-sub existing; dedup by id, by code for
      // empty-id entries (which would otherwise grow on every USERSTATE).
      final merged = <Emote>[];
      final seen = <String>{};
      final seenCodes = <String>{};
      for (final e in emotes) {
        if (e.id.isEmpty) {
          if (seenCodes.add(e.code)) merged.add(e);
        } else if (seen.add(e.id)) {
          merged.add(e);
        }
      }
      for (final e in existing) {
        if (!isTwitchSub(e) && (e.id.isEmpty || seen.add(e.id))) {
          merged.add(e);
        }
      }
      // Reconnect heals can restamp identical subscription data. Skip the
      // write and notification when nothing resolved differently.
      if (_sameSubs(existing, merged)) continue;
      _channelCatalogs[channel] = catalog.copyWith(twitchSubs: merged);
      changedChannels.add(channel);
    }
    if (changedChannels.isEmpty) return;
    _subsByChannelCache = null;
    changedChannels.sort();
    // Every channel's lookup includes the others' subs.
    _clearMergedCaches();
    _foreignOverlayCache.clear();
    for (final channel in changedChannels) {
      emitChange(channel: channel);
    }
  }

  static bool _sameSubs(List<Emote> before, List<Emote> after) {
    if (identical(before, after)) return true;
    if (before.length != after.length) return false;
    for (var i = 0; i < before.length; i++) {
      if (!_sameSub(before[i], after[i])) return false;
    }
    return true;
  }

  static bool _sameSub(Emote before, Emote after) {
    return before.id == after.id &&
        before.code == after.code &&
        before.scope == after.scope &&
        _sameScales(before.scales, after.scales) &&
        before.isAnimated == after.isAnimated &&
        before.isZeroWidth == after.isZeroWidth &&
        _subMetaFingerprint(before.meta) == _subMetaFingerprint(after.meta);
  }

  static bool _sameScales(
    Map<EmoteScale, String> before,
    Map<EmoteScale, String> after,
  ) {
    if (before.length != after.length) return false;
    for (final entry in before.entries) {
      if (after[entry.key] != entry.value) return false;
    }
    return true;
  }

  static String _subMetaFingerprint(EmoteMeta meta) => switch (meta) {
    TwitchMeta(
      :final kind,
      :final subTier,
      :final ownerChannel,
      :final ownerId,
    ) =>
      'twitch:${kind.name}:$subTier:$ownerChannel:$ownerId',
    BttvMeta() => 'bttv',
    FfzMeta(:final ownerChannel) => 'ffz:$ownerChannel',
    SevenTvMeta(
      :final creator,
      :final baseName,
      :final unlisted,
      :final personalUse,
      :final relativeScale,
      :final aspectRatio,
    ) =>
      'sevenTv:$creator:$baseName:$unlisted:$personalUse:'
          '$relativeScale:$aspectRatio',
  };

  /// Applies a 7TV WS delta in place. Returns the image URLs of removed
  /// emotes that are no longer referenced anywhere, for disk eviction by the
  /// caller. Emits a channel delta that does not advance [version].
  List<String> updateSevenTvEmotes(
    String channel, {
    List<Emote> added = const [],
    List<String> removedIds = const [],
    Map<String, ({String newName, String oldName})> renamed = const {},
    Map<String, String?> renamedBaseNames = const {},
  }) {
    added = [
      for (final e in added)
        if (!_deadIds.contains(e.id)) e,
    ];
    final catalog = _channelCatalogs[channel];
    if (catalog == null && added.isEmpty) return const [];
    if (added.isEmpty && removedIds.isEmpty && renamed.isEmpty) {
      return const [];
    }
    sevenTvChanged.emit((
      channel: channel,
      added: added,
      removedIds: removedIds,
      renamed: {for (final e in renamed.entries) e.key: e.value.newName},
    ));

    final changedCodes = <String>{};
    // Codes the delta introduced, so buffered rows can pick up an emote that
    // did not exist when they were sent.
    final addedCodes = <String>{};
    final removedIdsWithUrls = <(String, List<String>)>[];

    if (catalog == null) {
      // No cache to diff against (not yet resolved, or evicted by a nuke).
      // Build a partial view so the delta's emotes render, but do NOT sync
      // it into the live view: one delta isn't the full set, and
      // _reapplyLiveSevenTv would propagate it over the next full fetch.
      _sevenTvFull.remove(channel);
      final sorted = _internAll(List.of(added))
        ..sort((a, b) => a.code.compareTo(b.code));
      _channelCatalogs[channel] = EmoteCatalog(sevenTvChannel: sorted);
      final codes = {for (final e in added) e.code};
      emitChange(
        channel: channel,
        deltaCodes: codes,
        addedCodes: codes,
        bumpVersion: false,
      );
      return const [];
    }

    // Diff against the channel-only merged view, then write the winning 7TV
    // entries back as the live list.
    final byCode = Map<String, Emote>.of(_channelLookup(channel).byCode);
    final codesById = <String, List<String>>{};
    for (final e in byCode.values) {
      if (e.type != EmoteType.sevenTv) continue;
      (codesById[e.id] ??= []).add(e.code);
    }

    for (final id in removedIds) {
      final codes = codesById.remove(id);
      if (codes == null) continue;
      for (final code in codes) {
        final e = byCode.remove(code);
        if (e == null) continue;
        changedCodes.add(code);
        removedIdsWithUrls.add((e.id, e.scales.values.toList()));
      }
    }

    for (final entry in renamed.entries) {
      final codes = codesById[entry.key];
      if (codes == null || codes.isEmpty) continue;
      final e = byCode[codes.first];
      if (e == null) continue;
      byCode.remove(e.code);
      var renamedEmote = e.copyWith(code: entry.value.newName);
      if (renamedBaseNames.containsKey(entry.key)) {
        renamedEmote = renamedEmote.withSevenTvBaseName(
          renamedBaseNames[entry.key],
        );
      }
      renamedEmote = intern(renamedEmote);
      byCode[renamedEmote.code] = renamedEmote;
      changedCodes
        ..add(e.code)
        ..add(renamedEmote.code);
    }

    for (final emote in added) {
      final existing = byCode[emote.code];
      if (existing != null &&
          !(existing.scope.index <= emote.scope.index &&
              (kEmoteProviderPriority[emote.type] ?? 99) <
                  (kEmoteProviderPriority[existing.type] ?? 99))) {
        continue;
      }
      byCode[emote.code] = intern(emote);
      changedCodes.add(emote.code);
      addedCodes.add(emote.code);
    }

    // Unknown removals/renames and duplicate adds can arrive as deltas.
    // Do not invalidate lookups or rebuild the id index for no-op events.
    if (changedCodes.isEmpty && removedIdsWithUrls.isEmpty) return const [];

    final live =
        byCode.values.where((e) => e.type == EmoteType.sevenTv).toList()
          ..sort((a, b) => a.code.compareTo(b.code));
    _channelCatalogs[channel] = catalog.copyWith(sevenTvChannel: live);
    // Only an authoritative (fully fetched) list may be stashed for re-apply;
    // a partial pre-fetch delta must not overwrite a later full fetch.
    if (_sevenTvFull.contains(channel)) {
      _sevenTvLive[channel] = live;
    }

    // Live deltas don't bump the span version; rows stay as baked, while
    // added codes let the buffer adopt an emote that just landed.
    emitChange(
      channel: channel,
      deltaCodes: changedCodes,
      addedCodes: addedCodes.isEmpty ? null : addedCodes,
      bumpVersion: false,
    );

    // Shared 7TV emotes gone from all channels are evicted from disk. Rebuild
    // the id index once so the membership check is O(1) per removed id instead
    // of rescanning every catalog. Otherwise leave the lazy id lookup to the
    // next emoteById call.
    if (removedIdsWithUrls.isEmpty) return const [];
    _rebuildEmoteIndex();
    final unused = removedIdsWithUrls
        .where((entry) => !_emoteIndex.containsKey(entry.$1))
        .toList();
    // Gone everywhere: drop the pooled instance so a later id reuse cannot
    // resurrect the stale object. Baked tokens keep their own reference.
    for (final entry in unused) {
      _pool.remove(entry.$1);
    }
    return [for (final entry in unused) ...entry.$2];
  }

  // ── Eviction + account reset ────────────────────────────────────────
  void evictChannel(String channel) {
    // Keep the epoch entry so an in-flight fetch cannot match after eviction.
    _channelEpoch[channel] = (_channelEpoch[channel] ?? 0) + 1;
    _channelCatalogs.remove(channel);
    _channelLoaded.remove(channel);
    _channelFetchTimes.remove(channel);
    _emotesResolvedChannels.remove(channel);
    _subsByChannelCache = null;
    _sevenTvEmoteSetIds.remove(channel);
    _sevenTvUserIds.remove(channel);
    _sevenTvConnectionIndexes.remove(channel);
    _dropMergedCaches(channel);
    _sevenTvLive.remove(channel);
    _sevenTvFull.remove(channel);
    _emoteIndexDirty = true;
    _prunePool();
  }

  void evictGlobal() {
    _globalEpoch++;
    _globalCatalog = EmoteCatalog();
    _globalAttempted = false;
    _clearMergedCaches();
    _foreignOverlayCache.clear();
    _emoteIndexDirty = true;
    _prunePool();
  }

  /// Drops the global and channel lists of [types] (providers turned off).
  /// The epochs move so an in-flight fetch cannot restore them; turning a
  /// provider back on refetches its empty lists.
  void dropProviders(Set<EmoteType> types) {
    if (types.isEmpty) return;
    _globalEpoch++;
    _channelEpochBase++;
    for (final type in types) {
      _globalCatalog = _globalCatalog.withList(
        EmoteScope.global,
        type,
        const [],
      );
      for (final channel in _channelCatalogs.keys.toList()) {
        _channelCatalogs[channel] = _channelCatalogs[channel]!.withList(
          EmoteScope.channel,
          type,
          const [],
        );
      }
    }
    if (types.contains(EmoteType.sevenTv)) {
      _sevenTvLive.clear();
      _sevenTvFull.clear();
    }
    _subsByChannelCache = null;
    _clearMergedCaches();
    _foreignOverlayCache.clear();
    _emoteIndexDirty = true;
    _prunePool();
    emitChange(channel: null);
  }

  /// Clears the catalog part of an account switch. [removedUnlockIds],
  /// [removedUnlockCodes], and [removedCatalogUnlockIds] describe the
  /// per-account Twitch entries the manager dropped, so they are pruned from
  /// the retained global Twitch list. Emits a global change.
  void clearAccountScopedState({
    Set<String> removedUnlockIds = const {},
    Set<String> removedUnlockCodes = const {},
    Set<String> removedCatalogUnlockIds = const {},
  }) {
    // Drop any in-flight commit from the old account on both scopes.
    _globalEpoch++;
    _channelEpochBase++;
    _emotesResolvedChannels.clear();
    _subsByChannelCache = null;
    bool prunesUnlock(Emote e) => e.id.isNotEmpty
        ? removedUnlockIds.contains(e.id) ||
              removedCatalogUnlockIds.contains(e.id)
        : removedUnlockCodes.contains(e.code);
    if (removedUnlockIds.isNotEmpty ||
        removedUnlockCodes.isNotEmpty ||
        removedCatalogUnlockIds.isNotEmpty) {
      _globalCatalog = _globalCatalog.withList(
        EmoteScope.global,
        EmoteType.twitch,
        _globalCatalog.twitchGlobal.where((e) => !prunesUnlock(e)).toList(),
      );
    }
    _channelCatalogs.clear();
    _channelLoaded.clear();
    _ownedTwitchIds.clear();
    // Channel 7TV set ids are channel identity, not account identity, so they
    // stay for live delta routing; the user id and connection index belong to
    // the old account and are refreshed on re-resolve.
    _sevenTvUserIds.clear();
    _sevenTvConnectionIndexes.clear();
    _channelFetchTimes.clear();
    _sevenTvLive.clear();
    _sevenTvFull.clear();
    _clearMergedCaches();
    _foreignOverlayCache.clear();
    _prunePool();
    emitChange(channel: null);
  }

  // ── 7TV identity + resolved flags ───────────────────────────────────
  void markEmotesResolved(String channel) {
    _emotesResolvedChannels.add(channel);
  }

  bool emotesResolved(String channel) =>
      _emotesResolvedChannels.contains(channel);

  void setSevenTvEmoteSetId(String channel, String emoteSetId) {
    _sevenTvEmoteSetIds[channel] = emoteSetId;
  }

  void setSevenTvUserId(String channel, String userId) {
    _sevenTvUserIds[channel] = userId;
  }

  String? getSevenTvEmoteSetId(String channel) => _sevenTvEmoteSetIds[channel];

  String? getSevenTvUserId(String channel) => _sevenTvUserIds[channel];

  void setSevenTvConnectionIndex(String channel, int index) {
    _sevenTvConnectionIndexes[channel] = index;
  }

  /// The channel's Twitch connection index in the 7TV user payload, -1 or
  /// null when it is not known.
  int? getSevenTvConnectionIndex(String channel) =>
      _sevenTvConnectionIndexes[channel];

  String? getChannelForSevenTvUser(String userId) {
    for (final entry in _sevenTvUserIds.entries) {
      if (entry.value == userId) return entry.key;
    }
    return null;
  }

  String? getChannelForSevenTvEmoteSet(String emoteSetId) {
    for (final entry in _sevenTvEmoteSetIds.entries) {
      if (entry.value == emoteSetId) return entry.key;
    }
    return null;
  }
}

// Read-only code map for one foreign sender. The base wins on a shared code,
// matching the copied merge. Iteration keeps overlay codes first, then the
// base-only ones, so keys and suggestions keep their order.
class _ForeignByCode extends MapBase<String, Emote> {
  _ForeignByCode(this.base, this.overlay);

  final Map<String, Emote> base;
  final Map<String, Emote> overlay;

  @override
  Emote? operator [](Object? key) => base[key] ?? overlay[key];

  @override
  Iterable<String> get keys sync* {
    yield* overlay.keys;
    for (final key in base.keys) {
      if (!overlay.containsKey(key)) yield key;
    }
  }

  @override
  void operator []=(String key, Emote value) =>
      throw UnsupportedError('Foreign emote lookups are read-only');

  @override
  Emote? remove(Object? key) =>
      throw UnsupportedError('Foreign emote lookups are read-only');

  @override
  void clear() => throw UnsupportedError('Foreign emote lookups are read-only');
}
