import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import '../emotes/emote.dart';
import '../emotes/emote_catalog.dart';
import '../models/emote_fetch_tier.dart';
import '../util/log.dart';
import '../util/prefs.dart';
import '../util/semaphore.dart';
import 'emote_meta_store.dart';
import 'seven_tv_personal_sets.dart';

/// File-backed persistence for the emote catalog: global and per-channel
/// provider lists, decoded off the main isolate on load.
///
/// Subscriber and follower lists never persist (they are per-account), and
/// low/nothing-tier caches persist Twitch lists too since those tiers do zero
/// network. Per-account unlocks are stripped before writing.
class EmotePersistence {
  EmotePersistence({
    required this._tier,
    required this._isAccountUnlock,
    EmoteMetaStore? metaStore,
    DateTime Function()? now,
  }) : _metaStore = metaStore ?? EmoteMetaStore.I,
       _now = now ?? DateTime.now;

  final EmoteFetchTier Function() _tier;
  final bool Function(String id) _isAccountUnlock;
  final EmoteMetaStore _metaStore;
  final DateTime Function() _now;

  Prefs? _prefs;
  // Serializes writes per key so concurrent saves land in call order, last
  // one wins per key, while different keys proceed independently.
  final Map<String, Future<void>> _writes = {};
  final _loadGate = Semaphore(2);

  /// Completes once the queued writes have landed; tests read the store back.
  @visibleForTesting
  Future<void> get flushed async {
    await Future.wait(_writes.values.toList());
  }

  /// Bumped when the fetch rules change what the global catalog holds (2: FFZ
  /// supporter sets load for everyone), so an older global cache refetches
  /// once. Channel caches carry no version.
  static const _globalVersion = 2;
  static const _globalKey = 'emotes5_global';

  Future<Prefs> _getPrefs() async {
    _prefs ??= await Prefs.load();
    return _prefs!;
  }

  /// Loads a persisted catalog for [key], dropping subs and flagging whether
  /// the tier and TTL still match. [savedAt] is the stored fetch time.
  Future<({EmoteCatalog? catalog, bool fresh, DateTime? savedAt})> load(
    String key,
    Duration ttl, {
    DateTime? fetchTime,
  }) => _loadGate.withPermit(() => _load(key, ttl, fetchTime: fetchTime));

  Future<({EmoteCatalog? catalog, bool fresh, DateTime? savedAt})> _load(
    String key,
    Duration ttl, {
    DateTime? fetchTime,
  }) async {
    final prefs = await _getPrefs();
    await _metaStore.migrateFromPrefs(prefs.raw);
    final raw = await _metaStore.read(key);
    if (raw == null) {
      return (catalog: null, fresh: false, savedAt: null);
    }
    try {
      // Decode off main isolate for smooth startup.
      final tierIndex = _tier().index;
      final versioned = key == _globalKey;
      final parsed = await Isolate.run(() {
        final data = jsonDecode(raw) as Map<String, dynamic>;
        final catalog = EmoteCatalog.fromJsonMap(data['emotes']);
        final tierMatches =
            (data['tier'] is! int || data['tier'] == tierIndex) &&
            (!versioned || data['v'] == _globalVersion);
        return (
          catalog: catalog,
          tierMatches:
              tierMatches &&
              !_hasFlaglessModifier(catalog) &&
              !_hasUnknownThirdPartySize(catalog),
          ts: data['ts'] as String,
        );
      });
      final ts = DateTime.parse(parsed.ts);
      final cachedTime = fetchTime ?? ts;
      final withinTtl = _now().difference(cachedTime) <= ttl;
      final fresh = withinTtl && parsed.tierMatches;
      return (
        catalog: _dropAccountGrants(parsed.catalog),
        fresh: fresh,
        savedAt: ts,
      );
    } catch (_) {
      logDebug('[EmotePersistence] failed to parse cached emotes');
      return (catalog: null, fresh: false, savedAt: null);
    }
  }

  // FFZ modifiers saved before their effect flags were stored would render
  // as plain overlays, so such a cache refetches once.
  static bool _hasFlaglessModifier(EmoteCatalog catalog) =>
      [...catalog.ffzGlobal, ...catalog.ffzChannel].any(
        (e) =>
            e.isZeroWidth &&
            switch (e.meta) {
              FfzMeta(effects: null) => true,
              _ => false,
            },
      );

  // BTTV and FFZ emotes cached before dimensions were stored render square, so
  // such a cache refetches once.
  static bool _hasUnknownThirdPartySize(EmoteCatalog catalog) {
    for (final e in [
      ...catalog.bttvGlobal,
      ...catalog.bttvChannel,
      ...catalog.ffzGlobal,
      ...catalog.ffzChannel,
    ]) {
      if (e.meta case BttvMeta(sizeKnown: false)) return true;
      if (e.meta case FfzMeta(sizeKnown: false)) return true;
    }
    return false;
  }

  // Persisted Twitch lists must never rehydrate another account's grants.
  // Older builds wrote followers globally, where they leak into every channel.
  EmoteCatalog _dropAccountGrants(EmoteCatalog catalog) => catalog.copyWith(
    twitchGlobal: catalog.twitchGlobal
        .where((e) => !isTwitchSub(e) && !isTwitchFollower(e))
        .toList(),
    twitchChannel: catalog.twitchChannel
        .where((e) => !isTwitchSub(e) && !isTwitchFollower(e))
        .toList(),
    twitchSubs: const [],
  );

  /// Persists [catalog] stamped with [savedAt] (default now).
  /// Live edits pass the original fetch time so they never extend the TTL.
  Future<void> save(
    String key,
    EmoteCatalog catalog,
    Duration ttl, {
    DateTime? savedAt,
  }) async {
    // Low/nothing: persist Twitch too (zero network). Medium/high: non-Twitch
    // only. Per-account unlocks never persist.
    final persistTwitch =
        _tier() == EmoteFetchTier.low || _tier() == EmoteFetchTier.nothing;
    List<Emote> keepTwitch(List<Emote> emotes) {
      if (!persistTwitch) return const [];
      return emotes.where((e) {
        if (isTwitchSub(e) || isTwitchFollower(e)) return false;
        if (e.id.isNotEmpty && _isAccountUnlock(e.id)) return false;
        return true;
      }).toList();
    }

    final saved = EmoteCatalog(
      twitchGlobal: keepTwitch(catalog.twitchGlobal),
      bttvGlobal: catalog.bttvGlobal,
      ffzGlobal: catalog.ffzGlobal,
      sevenTvGlobal: catalog.sevenTvGlobal,
      twitchChannel: keepTwitch(catalog.twitchChannel),
      bttvChannel: catalog.bttvChannel,
      ffzChannel: catalog.ffzChannel,
      sevenTvChannel: catalog.sevenTvChannel,
      twitchSubs: const [],
      sevenTvPersonal: const [],
    );
    if (saved.isEmpty) return;
    final ts = (savedAt ?? _now()).toIso8601String();
    final tier = _tier().index;
    final versioned = key == _globalKey;
    // Encoding a multi-MB catalog would block the caller (launch commits
    // included), so the isolate builds and encodes it. Writes chain per key
    // so the last save wins even when calls overlap.
    final encoded = _encode(saved, ts: ts, tier: tier, versioned: versioned);
    final pending = (_writes[key] ?? Future.value()).then((_) async {
      try {
        await _metaStore.write(key, await encoded);
      } catch (_) {
        logDebug('[EmotePersistence] failed to save emotes to disk');
      }
    });
    _writes[key] = pending;
    unawaited(
      pending.then((_) {
        // Drop the finished chain so the map does not grow; a newer save
        // chained above stays.
        if (identical(_writes[key], pending)) _writes.remove(key);
      }),
    );
    await pending;
  }

  // Static so the isolate closure captures only plain values: a closure over
  // `this` would put the store's prefs in the message and fail to send.
  static Future<String> _encode(
    EmoteCatalog catalog, {
    required String ts,
    required int tier,
    required bool versioned,
  }) => Isolate.run(
    () => jsonEncode({
      'ts': ts,
      'tier': tier,
      if (versioned) 'v': _globalVersion,
      'emotes': catalog.toJsonMap(),
    }),
  );

  /// Prunes persisted registries for left channels.
  Future<void> pruneStaleChannels(Set<String> activeChannels) async {
    try {
      for (final key in await _metaStore.keys()) {
        if (key.startsWith('emotes3_') || key.startsWith('emotes4_')) {
          await _metaStore.delete(key);
          continue;
        }
        if (!key.startsWith('emotes5_')) continue;
        // Personal seeds are account-scoped, not channel-scoped.
        if (key == SevenTvPersonalSets.personalSetsKey) continue;
        final channel = key.substring('emotes5_'.length);
        if (channel.isEmpty || channel == 'global') continue;
        if (!activeChannels.contains(channel)) {
          await _metaStore.delete(key);
        }
      }
    } catch (e) {
      logDebug('[EmotePersistence] failed to prune stale channels: $e');
    }
  }

  /// Deletes all persisted emote metadata (global + per channel), including
  /// left channels. Used by the nuke action so the refetch rebuilds from the
  /// network instead of reseeding from disk. The personal-set seed is not
  /// catalog metadata and is left alone.
  Future<void> wipePersisted() async {
    try {
      for (final key in await _metaStore.keys()) {
        if (key == SevenTvPersonalSets.personalSetsKey) continue;
        if (key.startsWith('emotes5_') ||
            key.startsWith('emotes4_') ||
            key.startsWith('emotes3_')) {
          await _metaStore.delete(key);
        }
      }
    } catch (e) {
      logDebug('[EmotePersistence] failed to wipe persisted emotes: $e');
    }
  }
}
