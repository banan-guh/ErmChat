import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

import '../emotes/emote.dart';
import '../emotes/emote_picker.dart';
import '../models/emote_fetch_tier.dart';
import '../util/data_usage.dart';
import '../util/set_notifier.dart';
import 'emote_cache_manager.dart';
import 'emote_probe_memo.dart';
import 'emote_usage_registry.dart';

/// The image black box: owns every emote image byte on disk and in flight.
///
/// Wraps the capped [EmoteCacheManager] (disk repo and byte-budget trim) and
/// the [EmoteProbeMemo] existence cache. Priority scoring arrives through an
/// [EmoteImagePolicy], so bytes depend on policy and policy depends on
/// nothing here.
class EmoteImages {
  EmoteImages({
    EmoteImagePolicy? policy,
    EmoteCacheManager? cacheManager,
    EmoteProbeMemo? probeMemo,
    Future<void> Function(String url)? removeCachedFile,
    DateTime Function()? now,
  }) : _ownsCache = cacheManager == null,
       _cache = cacheManager ?? EmoteCacheManager(),
       _probe = probeMemo ?? EmoteProbeMemo(now: now) {
    _cache.policy = policy;
    // Trims delete files behind the memo's back; forget those answers.
    _cache.onEvict ??= _probe.forget;
    _removeCachedFile =
        removeCachedFile ?? ((String url) => _cache.removeFile(url));
  }

  final EmoteCacheManager _cache;

  /// Whether this owner created the cache; an injected cache stays the
  /// caller's to close.
  final bool _ownsCache;

  bool _disposed = false;

  /// Whether [startCacheGc] ran, so teardown never closes a cache whose repo
  /// open is still in flight.
  bool _started = false;

  /// Memoized existence probes, shared by every render path.
  final EmoteProbeMemo _probe;

  late final Future<void> Function(String url) _removeCachedFile;

  EmoteProbeMemo get probe => _probe;

  EmoteCacheManager get cache => _cache;

  // ── Render tier + cache availability ────────────────────────────────
  EmoteFetchTier _tier = EmoteFetchTier.high;

  EmoteFetchTier get tier => _tier;

  /// Bumped when the tier or a cached URL changes, so render layers recompute.
  final SetValueNotifier<int> scaleRevision = SetValueNotifier<int>(0);

  void setTier(EmoteFetchTier value) {
    if (value == _tier) return;
    _tier = value;
    scaleRevision.value++;
  }

  /// Whether [url] is currently present in the disk cache. Probe failures are
  /// treated as not cached so a render degrades instead of throwing.
  Future<bool> isCached(String url) async {
    try {
      return await _probe.probe(
        url,
        (u) async => (await _cache.getFileFromCache(u)) != null,
      );
    } catch (_) {
      // A failed lookup reads as not cached.
      return false;
    }
  }

  /// Resolves the URL to render for [surface], probing the most preferred
  /// scale first. A hit there decides the render alone, so a warm emote costs
  /// one disk probe instead of one per scale; only a miss probes the rest,
  /// together.
  Future<({String url, String? placeholder})?> resolve(
    Emote emote,
    EmoteSurface surface,
  ) async {
    final pref = EmotePicker.preferences[surface]!;
    final firstUrl = _scaleUrl(emote, pref.first);
    if (firstUrl != null && await isCached(firstUrl)) {
      return (url: firstUrl, placeholder: null);
    }
    final rest = <String>[
      for (final scale in pref.skip(1)) ?_scaleUrl(emote, scale),
    ];
    final hits = await Future.wait([for (final url in rest) isCached(url)]);
    final available = <String, bool>{
      ?firstUrl: false,
      for (var i = 0; i < rest.length; i++) rest[i]: hits[i],
    };
    return EmotePicker.resolve(
      emote,
      surface,
      _tier,
      (u) => available[u] ?? false,
    );
  }

  static String? _scaleUrl(Emote emote, EmoteScale scale) =>
      emote.urlFor(scale);

  /// Synchronous [resolve] when enough scales are memoized, so a warm emote
  /// paints on the first frame. Null defers to [resolve].
  ({String url, String? placeholder})? resolveSync(
    Emote emote,
    EmoteSurface surface,
  ) {
    final pref = EmotePicker.preferences[surface]!;
    final firstUrl = _scaleUrl(emote, pref.first);
    if (firstUrl != null) {
      final first = _probe.cached(firstUrl);
      if (first == null) return null;
      // [resolve] returns a cached first scale alone, without probing lower
      // ones, so this answer is exact.
      if (first) return (url: firstUrl, placeholder: null);
    }
    // The first scale is absent or uncached. Find the best cached scale in
    // preference order; an unknown higher scale could still win, so defer.
    String? bestCached;
    for (final scale in pref.skip(1)) {
      final url = _scaleUrl(emote, scale);
      if (url == null) continue;
      final cached = _probe.cached(url);
      if (cached == null) return null;
      if (cached) {
        bestCached = url;
        break;
      }
    }
    return EmotePicker.resolve(emote, surface, _tier, (u) => u == bestCached);
  }

  // ── Cap config ──────────────────────────────────────────────────────
  int _cacheCapMb = defaultEmoteCacheMb;

  int get cacheCapMb => _cacheCapMb;

  set cacheCapMb(int value) {
    // The settings edge owns the range; assign raw here.
    _cacheCapMb = value;
    _cache.maxBytes = _cacheCapMb * bytesPerMb;
  }

  /// Last observed disk stats, refreshed on GC runs. Feeds the registry's
  /// entry bound so it tracks the real average emote size instead of a
  /// static guess.
  EmoteCacheStats? _lastStats;

  /// Entry bound for [capBytes] from live stats, falling back to the static
  /// average before the first sample lands.
  int estimatedEntriesForCap(int capBytes) {
    final stats = _lastStats;
    return estimatedEmoteCount(
      capBytes: capBytes,
      fileCount: stats?.fileCount ?? 0,
      totalBytes: stats?.totalBytes ?? 0,
    );
  }

  /// Wires the cap and enforces it once. Usage loading happens in the
  /// coordinator before this.
  Future<void> startCacheGc() async {
    _started = true;
    _cache.maxBytes = _cacheCapMb * bytesPerMb;
    _lastStats = await _cache.stats();
    await enforceCache();
  }

  /// Trims to the byte cap now and drops memoized existence answers, since a
  /// trim deletes files behind them.
  Future<void> enforceCache() async {
    await _cache.enforceNow();
    _lastStats = await _cache.stats();
    _probe.reset();
  }

  /// Re-checks a memoized "present" answer after a failed load, so a file
  /// trimmed behind the cache re-resolves instead of staying broken.
  Future<void> revalidateExistence(String url) async {
    if (_probe.cached(url) != true) return;
    final bool exists;
    try {
      exists = await _cache.getFileFromCache(url) != null;
    } catch (_) {
      return;
    }
    if (exists || _probe.cached(url) != true) return;
    _probe.forget(url);
    scaleRevision.value++;
  }

  // ── Bytes ───────────────────────────────────────────────────────────
  /// Fetches emote bytes through the disk cache, downloading on a miss.
  Future<Uint8List> bytes(String url) async {
    // A background eviction can delete the file between lookup and read, so
    // one failed read retries through a fresh lookup.
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        await for (final response in _cache.getFileStream(url)) {
          if (response is FileInfo) {
            final bytes = await response.file.readAsBytes();
            if (response.source == FileSource.Online) {
              _noteDownload(url);
            } else if (!_downloaded.contains(url)) {
              DataUsageStats.I.recordEmoteImage(
                fromDisk: true,
                bytes: bytes.length,
              );
            }
            return bytes;
          }
        }
      } on FileSystemException {
        if (attempt == 1) rethrow;
      }
    }
    throw StateError('no emote bytes for $url');
  }

  // Urls downloaded this session, so a later disk read of one counts as
  // neither a saving nor a second download.
  final Set<String> _downloaded = {};
  static const _maxDownloaded = 2000;

  void _noteDownload(String url) {
    DataUsageStats.I.recordEmoteImage(fromDisk: false);
    // The file is on disk now; the miss that started the fetch is stale.
    _probe.forget(url);
    _downloaded.add(url);
    if (_downloaded.length > _maxDownloaded) {
      _downloaded.remove(_downloaded.first);
    }
  }

  /// Removes [url] from the disk cache (live 7TV eviction).
  Future<void> removeFile(String url) async {
    await _removeCachedFile(url);
    _probe.forget(url);
  }

  /// Counts cached emote files on disk and their total size.
  Future<EmoteCacheStats> stats() => _cache.stats();

  /// Deletes cached files whose index row is gone.
  Future<int?> sweepOrphans() => _cache.sweepOrphans();

  /// Empties the entire emote image disk cache (nuke).
  Future<void> clear() async {
    await _cache.emptyCache();
    _probe.reset();
  }

  /// Releases the disk cache this owner created.
  /// Safe to call more than once.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    scaleRevision.dispose();
    // An unopened repo can throw on close; the cache is being torn down anyway.
    if (_ownsCache && _started) {
      unawaited(_cache.dispose().catchError((Object _) {}));
    }
  }
}
