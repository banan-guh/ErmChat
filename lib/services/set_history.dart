import 'dart:convert';

import '../archive/set_log.dart';
import '../emotes/emote.dart';
import '../emotes/emote_catalog.dart';
import '../models/twitch_badge.dart';
import '../util/log.dart';
import 'archive_store.dart';

/// Which emotes a read hides, like the live lookup: disabled providers and,
/// unless allowed, unlisted 7TV emotes.
typedef EmoteVisibilityRule = ({Set<EmoteType> disabled, bool allowUnlisted});

/// What each emote and badge set held over time, one [SetLog] per set,
/// recorded from fetches and read back so archived chat shows the emotes
/// and badges of its time.
class SetHistory {
  SetHistory(this.store);

  final Future<ArchiveStore?> store;

  static const emoteKind = 'emote';
  static const badgeKind = 'badge';
  static const _badgeSource = 'twitch';
  static const _providers = [EmoteType.bttv, EmoteType.ffz, EmoteType.sevenTv];

  /// Logs, emote definitions, lookups and badge tables kept for reuse; rows
  /// of one stretch of chat share them. The least recently used one drops.
  /// Sized past one channel's eight logs, so two channels' histories stay
  /// cached instead of rebuilding on every flip.
  static const _cacheSize = 32;

  /// The live provider toggles, which reads apply over the history.
  EmoteVisibilityRule Function() visibility = _showAll;

  static EmoteVisibilityRule _showAll() =>
      (disabled: const {}, allowUnlisted: true);

  /// Key of [e]'s definition: provider, id and code, so a renamed alias
  /// stays its own version.
  static String emoteKey(Emote e) => '${e.type.name}:${e.id}:${e.code}';

  final Map<String, Future<SetLog>> _logs = {};

  /// Keys of [_logs] whose load finished; a load in flight is never evicted.
  final Set<String> _logsLoaded = {};

  /// One write chain per set. A read waits only for the sets it draws with,
  /// so a burst of other channels' observations cannot hold its history.
  final Map<String, Future<void>> _observing = {};

  // Decoded definitions by scope, then key, shared by every lookup. The
  // least recently used scope drops out once there are more than _cacheSize.
  final Map<String, Map<String, Emote>> _emotes = {};
  final Map<String, Map<String, Emote>> _lookups = {};
  final Map<String, Map<String, BadgeVersion>> _badges = {};

  /// The log of one set, loaded once and kept for the sets read most
  /// recently.
  Future<SetLog> _log(ArchiveStore s, String kind, String scope, String src) {
    final key = '$kind|$scope|$src';
    final known = _logs.remove(key);
    if (known != null) return _logs[key] = known;
    if (_logs.length >= _cacheSize) _evictLog();
    final log = s.observations(kind, scope, src).then(SetLog.new);
    _logs[key] = log;
    log.then((_) => _logsLoaded.add(key), onError: (_) => _logsLoaded.add(key));
    return log;
  }

  /// Drops the least recently used log whose load finished.
  void _evictLog() {
    final oldest = _logs.keys.where(_logsLoaded.contains).firstOrNull;
    if (oldest == null) return;
    _logs.remove(oldest);
    _logsLoaded.remove(oldest);
  }

  /// Notes that a fetch of one set returned [items], key to definition
  /// JSON, at [at] (now by default). An empty result is skipped: it cannot
  /// be told from a broken fetch, and the next one settles it. Never throws.
  Future<void> observe(
    String kind,
    String scope,
    String source,
    Map<String, String> items, {
    DateTime? at,
  }) => _observeWith(kind, scope, source, (s, log, atMs) async {
    if (items.isEmpty) return;
    await _record(
      s,
      kind,
      scope,
      source,
      atMs,
      log,
      await log.diff(items, atMs),
    );
  }, at);

  Future<void> _observeWith(
    String kind,
    String scope,
    String source,
    Future<void> Function(ArchiveStore s, SetLog log, int atMs) record,
    DateTime? at,
  ) {
    final atMs = (at ?? DateTime.now()).millisecondsSinceEpoch;
    final key = _logKey(kind, scope, source);
    final previous = _observing[key] ?? Future<void>.value();
    late final Future<void> next;
    next = previous
        .then((_) async {
          try {
            final s = await store;
            if (s == null) return;
            final log = await _log(s, kind, scope, source);
            final rows = log.rows;
            if (rows.isNotEmpty && atMs <= rows.last.atMs) return;
            await record(s, log, atMs);
          } catch (e) {
            logDebug('[SetHistory] write failed: $e');
          }
        })
        .whenComplete(() {
          if (identical(_observing[key], next)) _observing.remove(key);
        });
    _observing[key] = next;
    return next;
  }

  static String _logKey(String kind, String scope, String source) =>
      '$kind|$scope|$source';

  /// Waits for the write in flight for one set, so a read sees its newest
  /// observation.
  Future<void> _drain(String kind, String scope, String source) async {
    final pending = _observing[_logKey(kind, scope, source)];
    if (pending != null) await pending;
  }

  Future<void> _drainAll() async {
    while (_observing.isNotEmpty) {
      await Future.wait(_observing.values.toList());
    }
  }

  /// Stores [o] for one set, or when null only moves the last seen time.
  Future<void> _record(
    ArchiveStore s,
    String kind,
    String scope,
    String source,
    int atMs,
    SetLog log,
    SetObservation? o,
  ) async {
    if (o == null) {
      await s.touchObservation(kind, scope, source, log.rows.last.atMs, atMs);
      log.touch(atMs);
      return;
    }
    await s.addObservation(kind, scope, source, o);
    log.add(o);
  }

  /// One set as observed at [at]: key to definition JSON.
  Future<Map<String, String>> observedAt(
    String kind,
    String scope,
    String source,
    DateTime at,
  ) async {
    await _drain(kind, scope, source);
    final s = await store;
    if (s == null) return const {};
    return (await _log(s, kind, scope, source)).at(at.millisecondsSinceEpoch);
  }

  /// A fetch of [provider]'s emotes for [scope] ('' for global). Twitch
  /// emotes are left out: rows keep their positions.
  Future<void> observeEmotes(
    String scope,
    EmoteType provider,
    Iterable<Emote> emotes, {
    DateTime? at,
  }) {
    if (provider == EmoteType.twitch) return Future.value();
    final byKey = {for (final e in emotes) emoteKey(e): e};
    return _observeWith(emoteKind, scope, provider.name, (s, log, atMs) async {
      if (byKey.isEmpty) return;
      await _record(
        s,
        emoteKind,
        scope,
        provider.name,
        atMs,
        log,
        await log.diffKeys(
          byKey.keys,
          (key) => jsonEncode(byKey[key]!.toJson()),
          atMs,
        ),
      );
    }, at);
  }

  /// A 7TV live change to [channel]'s set, applied over the last observed
  /// one. Without one there is nothing to apply it to, so it waits for the
  /// next fetch.
  Future<void> observeSevenTvDelta(
    String channel, {
    List<Emote> added = const [],
    List<String> removedIds = const [],
    Map<String, String> renamed = const {},
    DateTime? at,
  }) => _observeWith(emoteKind, channel, EmoteType.sevenTv.name, (
    s,
    log,
    atMs,
  ) async {
    final latest = log.latest;
    if (latest.isEmpty) return;
    final next = <String, String>{};
    for (final e in latest.entries) {
      final id = e.key.split(':')[1];
      if (removedIds.contains(id)) continue;
      final name = renamed[id];
      if (name == null) {
        next[e.key] = e.value;
        continue;
      }
      final def = jsonDecode(e.value) as Map<String, dynamic>;
      def['code'] = name;
      next['${EmoteType.sevenTv.name}:$id:$name'] = jsonEncode(def);
    }
    for (final e in added) {
      next[emoteKey(e)] = jsonEncode(e.toJson());
    }
    if (next.isEmpty) return;
    await _record(
      s,
      emoteKind,
      channel,
      EmoteType.sevenTv.name,
      atMs,
      log,
      await log.diff(next, atMs),
    );
  }, at);

  /// A fetch of [scope]'s Twitch badges ('' for global). A redrawn badge
  /// keeps its set and version but not its image, so the image is part of
  /// the key.
  Future<void> observeBadges(
    String scope,
    Map<String, BadgeSet> sets, {
    DateTime? at,
  }) => observe(badgeKind, scope, _badgeSource, {
    for (final set in sets.entries)
      for (final v in set.value.versions.entries)
        '${set.key}/${v.key}/${v.value.imageUrl}': jsonEncode({
          'set': set.key,
          'version': v.key,
          'url': v.value.imageUrl,
          'title': ?v.value.title,
        }),
  }, at: at);

  /// [channel]'s emote and badge history, loaded for reads; null when the
  /// store is closed.
  Future<ChannelSets?> load(String channel) async {
    final drains = <Future<void>>[];
    for (final scope in ['', channel]) {
      for (final p in _providers) {
        drains.add(_drain(emoteKind, scope, p.name));
      }
      drains.add(_drain(badgeKind, scope, _badgeSource));
    }
    await Future.wait(drains);
    try {
      final s = await store;
      if (s == null) return null;
      final emoteKeys = <({String kind, String scope, String source})>[
        for (final scope in ['', channel])
          for (final p in _providers)
            (kind: emoteKind, scope: scope, source: p.name),
      ];
      final badgeKeys = <({String kind, String scope, String source})>[
        for (final scope in ['', channel])
          (kind: badgeKind, scope: scope, source: _badgeSource),
      ];
      final keys = [...emoteKeys, ...badgeKeys];
      final logs =
          <({String kind, String scope, String source}), Future<SetLog>>{};
      final missing = <({String kind, String scope, String source})>[];
      for (final key in keys) {
        final cacheKey = _logKey(key.kind, key.scope, key.source);
        final known = _logs.remove(cacheKey);
        if (known != null) {
          _logs[cacheKey] = known;
          logs[key] = known;
        } else {
          missing.add(key);
        }
      }
      if (missing.isNotEmpty) {
        final rows = await s.observationsFor(missing);
        for (final key in missing) {
          if (_logs.length >= _cacheSize) _evictLog();
          final cacheKey = _logKey(key.kind, key.scope, key.source);
          final log = Future.value(SetLog(rows[key]!));
          _logs[cacheKey] = log;
          log.then(
            (_) => _logsLoaded.add(cacheKey),
            onError: (_) => _logsLoaded.add(cacheKey),
          );
          logs[key] = log;
        }
      }
      return ChannelSets._(
        this,
        channel,
        emotes: [
          for (var i = 0; i < emoteKeys.length; i++)
            (
              emoteKeys[i].scope,
              _providers[i % _providers.length],
              await logs[emoteKeys[i]]!,
            ),
        ],
        badges: [for (final key in badgeKeys) await logs[key]!],
        visibility: visibility(),
      );
    } catch (e) {
      logDebug('[SetHistory] load failed: $e');
      return null;
    }
  }

  Emote? _emote(String scope, String key, String json) {
    final known = _cached(_emotes, scope, () => <String, Emote>{});
    final hit = known[key];
    if (hit != null) return hit;
    try {
      return known[key] = Emote.fromJson(
        jsonDecode(json) as Map<String, dynamic>,
      );
    } on Object catch (e) {
      logDebug('[SetHistory] bad emote def $key: $e');
      return null;
    }
  }

  static V _cached<V>(Map<String, V> cache, String key, V Function() build) {
    final hit = cache.remove(key);
    if (hit != null) return cache[key] = hit;
    if (cache.length >= _cacheSize) cache.remove(cache.keys.first);
    return cache[key] = build();
  }

  /// Forgets every log, for a wiped store. Waits for writes in flight.
  Future<void> clear() async {
    await _drainAll();
    _logs.clear();
    _logsLoaded.clear();
    _emotes.clear();
    _lookups.clear();
    _badges.clear();
  }
}

/// One channel's emote and badge history, read synchronously row by row.
/// A row older than the first observation reads the first one, the nearest
/// knowledge. Null answers mean nothing was ever observed: the caller falls
/// back to today's sets.
class ChannelSets {
  ChannelSets._(
    this._history,
    this._channel, {
    required List<(String, EmoteType, SetLog)> emotes,
    required List<SetLog> badges,
    required EmoteVisibilityRule visibility,
  }) : _emoteLogs = emotes,
       _badgeLogs = badges,
       _visibility = visibility,
       _visibilityKey =
           '${[for (final t in visibility.disabled) t.name]..sort()}'
           '${visibility.allowUnlisted}';

  final SetHistory _history;
  final String _channel;
  final List<(String, EmoteType, SetLog)> _emoteLogs;
  final List<SetLog> _badgeLogs;
  final EmoteVisibilityRule _visibility;
  final String _visibilityKey;

  /// Whether Twitch emotes show, so rows keep their positions.
  bool get twitchOn => !_visibility.disabled.contains(EmoteType.twitch);

  /// Third-party emotes by code as the sets stood at [ms], merged like the
  /// live lookup.
  Map<String, Emote>? emotesAt(int ms) {
    final at = [for (final (_, _, log) in _emoteLogs) log.indexAt(ms)];
    if (at.every((i) => i < 0)) return null;
    return SetHistory._cached(
      _history._lookups,
      '$_channel|${at.join(',')}|$_visibilityKey',
      () {
        final lists = {
          for (final scope in [EmoteScope.global, EmoteScope.channel])
            scope: <EmoteType, List<Emote>>{},
        };
        for (var i = 0; i < _emoteLogs.length; i++) {
          if (at[i] < 0) continue;
          final (scope, provider, log) = _emoteLogs[i];
          final kind = scope.isEmpty ? EmoteScope.global : EmoteScope.channel;
          lists[kind]![provider] = [
            for (final e in log.stateAt(at[i]).entries)
              ?_history._emote(scope, e.key, e.value),
          ];
        }
        EmoteCatalog catalog(EmoteScope scope) {
          var c = EmoteCatalog();
          for (final e in lists[scope]!.entries) {
            c = c.withList(scope, e.key, e.value);
          }
          return c;
        }

        return mergeEmoteLookup(
          global: catalog(EmoteScope.global),
          channel: catalog(EmoteScope.channel),
          disabledProviders: _visibility.disabled,
          allowUnlisted7tv: _visibility.allowUnlisted,
        ).byCode;
      },
    );
  }

  /// Badge images by `set/version` as they stood at [ms], the channel's
  /// over the global ones.
  Map<String, BadgeVersion>? badgesAt(int ms) {
    final at = [for (final log in _badgeLogs) log.indexAt(ms)];
    if (at.every((i) => i < 0)) return null;
    return SetHistory._cached(
      _history._badges,
      '$_channel|${at.join(',')}',
      () {
        final out = <String, BadgeVersion>{};
        for (var i = 0; i < _badgeLogs.length; i++) {
          if (at[i] < 0) continue;
          for (final json in _badgeLogs[i].stateAt(at[i]).values) {
            try {
              final m = jsonDecode(json) as Map<String, dynamic>;
              out['${m['set']}/${m['version']}'] = BadgeVersion(
                imageUrl: m['url'] as String,
                title: m['title'] as String?,
              );
            } on Object catch (e) {
              logDebug('[SetHistory] bad badge def: $e');
            }
          }
        }
        return out;
      },
    );
  }
}
