import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:http/http.dart' as http;

import '../models/emote_fetch_tier.dart';
import '../util/data_usage.dart';
import '../util/log.dart';
import 'emote_usage_registry.dart';

/// Shared HTTP client for every emote image download. Process lifetime by
/// design: one client serves the whole app.
final http.Client emoteFetchClient = http.Client();

/// Snapshot of the emote image disk cache.
class EmoteCacheStats {
  const EmoteCacheStats({required this.fileCount, required this.totalBytes});

  /// Number of cached emote image files currently on disk.
  final int fileCount;

  /// Combined size of those files in bytes.
  final int totalBytes;
}

/// Byte budget and keep-priority for the emote disk cache. [maxBytes] and
/// [policy] are live settings the manager updates in place.
class EmoteCacheBudget {
  EmoteCacheBudget({this.maxBytes = defaultEmoteCacheMb * bytesPerMb});

  int maxBytes;

  /// Keep-priority policy for cached URLs, or null when there is no usage
  /// data (a file then falls back to a recency decay from its touched time).
  EmoteImagePolicy? policy;

  /// Recency half-life for the no-registry fallback score.
  static const _fallbackHalfLife = Duration(days: 3);

  /// Files used within this window are never trimmed, so a render mid-read
  /// cannot lose its file.
  static const readGrace = Duration(minutes: 1);

  /// Whether [totalBytes] fits. A zero budget fits nothing, so it clears
  /// rows with no recorded length too.
  bool fits(int totalBytes) => maxBytes > 0 && totalBytes <= maxBytes;

  /// Rows to delete, lowest priority first, until [objects] fit the budget.
  /// A zero budget clears everything, grace or not. Rows inside [readGrace]
  /// are skipped first, so a render mid-read cannot lose its file; when the
  /// survivors still exceed the budget the grace rows follow, lowest score
  /// first, instead of leaving the cache over budget until they age out.
  List<CacheObject> overBudget(List<CacheObject> objects, DateTime now) {
    // Explicit clear: no budget fits anything, grace included.
    if (maxBytes <= 0) return List.of(objects);
    var total = 0;
    for (final object in objects) {
      total += object.length ?? 0;
    }
    if (fits(total)) return const [];
    // Score once per row; the sorts compare the cached values.
    final scored = [
      for (final object in objects) (object: object, score: score(object, now), grace: _withinGrace(object, now)),
    ]..sort((a, b) => a.score.compareTo(b.score));
    final victims = <CacheObject>[];
    for (final candidate in scored) {
      if (candidate.grace) continue;
      if (fits(total)) break;
      victims.add(candidate.object);
      total -= candidate.object.length ?? 0;
    }
    if (!fits(total)) {
      // Still over: grace rows go too, lowest score first.
      for (final candidate in scored) {
        if (!candidate.grace) continue;
        if (fits(total)) break;
        victims.add(candidate.object);
        total -= candidate.object.length ?? 0;
      }
    }
    return victims;
  }

  /// Keep-priority: the registry score when it has usage data, else a recency
  /// decay from the file's touched time. A clock that moved backwards reads
  /// as just-touched, never as ancient, so skewed rows decay instead of
  /// pinning themselves forever.
  double score(CacheObject object, DateTime now) {
    final scored = policy?.score(object.url);
    if (scored != null) return scored;
    final stored = object.touched ?? DateTime.fromMillisecondsSinceEpoch(object.id ?? 0);
    final hours = math.max(0, now.difference(stored).inHours);
    return math.exp(-hours / _fallbackHalfLife.inHours.toDouble());
  }

  bool _withinGrace(CacheObject object, DateTime now) {
    final used = policy?.lastUsedAt(object.url);
    if (used != null) {
      final age = now.difference(used);
      // A future timestamp is clock skew, not a fresh read: never grace.
      if (age.isNegative) return false;
      if (age < readGrace) return true;
    }
    final touched = object.touched;
    if (touched == null) return false;
    final age = now.difference(touched);
    if (age.isNegative) return false;
    return age < readGrace;
  }
}

/// Repository decorator that makes flutter_cache_manager's own cleanup
/// byte-aware. The store asks [getObjectsOverCapacity] after cache activity
/// (at most every 10s); this answers from [budget] instead of an entry count,
/// so every download lands on disk and the cache trims itself in the
/// background.
class EmoteCacheRepository implements CacheInfoRepository {
  EmoteCacheRepository(this._inner, this.budget, {DateTime Function()? now}) : now = now ?? DateTime.now;

  final CacheInfoRepository _inner;
  final DateTime Function() now;
  final EmoteCacheBudget budget;

  /// Fired with each victim key [getObjectsOverCapacity] returns, so owners
  /// holding memoized existence answers (which a trim invalidates behind
  /// their back) can forget them. The package deletes the rows itself.
  void Function(String key)? onEvict;

  /// Content mutations since the last fitting scan. Deletes flow through
  /// this wrapper, so the counter observes every total change; read bumps
  /// and metadata refreshes do not move it.
  int _contentMutations = 0;

  /// Mutation count and cap of the last scan that fit the budget, or -1.
  int _fitMutations = -1;
  int _fitMaxBytes = -1;

  void _noteContentMutation() => _contentMutations++;

  /// Sum of cached file sizes: one SQL aggregate on the default sqflite
  /// repository, a full row read on any other.
  Future<int> totalBytes() async {
    final inner = _inner;
    final db = inner is CacheObjectProvider ? inner.db : null;
    if (db != null) {
      try {
        // Table name mirrors the package's private constant.
        final rows = await db.rawQuery(
          'SELECT COALESCE(SUM(${CacheObject.columnLength}), 0) AS total '
          'FROM cacheObject',
        );
        return (rows.first['total'] as num).toInt();
      } catch (e) {
        // Schema drift in the package: fall back to summing rows.
        logDebug('[EmoteCacheManager] SUM query failed, summing rows: $e');
      }
    }
    var total = 0;
    for (final object in await _inner.getAllObjects()) {
      total += object.length ?? 0;
    }
    return total;
  }

  /// File count and summed length from one SQL aggregate, plus rows with no
  /// recorded length. Returns null when the inner repository is not SQLite,
  /// so the caller enumerates every row instead.
  Future<({int count, int bytes, List<CacheObject> unknownLength})?> aggregate() async {
    final inner = _inner;
    final db = inner is CacheObjectProvider ? inner.db : null;
    if (db == null) return null;
    try {
      // Table name mirrors the package's private constant.
      final rows = await db.rawQuery(
        'SELECT COUNT(*) AS count, '
        'COALESCE(SUM(${CacheObject.columnLength}), 0) AS bytes '
        'FROM cacheObject WHERE ${CacheObject.columnLength} IS NOT NULL',
      );
      final unknown = await db.query('cacheObject', where: '${CacheObject.columnLength} IS NULL');
      final row = rows.first;
      return (
        count: (row['count'] as num).toInt(),
        bytes: (row['bytes'] as num).toInt(),
        unknownLength: CacheObject.fromMapList(unknown),
      );
    } catch (e) {
      // Schema drift in the package: let the caller enumerate rows.
      logDebug('[EmoteCacheManager] aggregate query failed: $e');
      return null;
    }
  }

  @override
  Future<List<CacheObject>> getObjectsOverCapacity(int capacity) async {
    // Idle cleanup: nothing changed since a fitting scan, so a full row
    // read would answer the same. Skips only the fitting case; an
    // over-budget scan always re-reads.
    if (_fitMutations == _contentMutations && _fitMaxBytes == budget.maxBytes) {
      return const [];
    }
    // One scan: the row set both measures the total and picks the victims,
    // instead of a cheap total query followed by a full row read.
    final objects = await _inner.getAllObjects();
    var total = 0;
    for (final object in objects) {
      total += object.length ?? 0;
    }
    if (budget.fits(total)) {
      _fitMutations = _contentMutations;
      _fitMaxBytes = budget.maxBytes;
      return const [];
    }
    _fitMutations = -1;
    final victims = budget.overBudget(objects, now());
    final evict = onEvict;
    if (evict != null) {
      for (final victim in victims) {
        evict(victim.key);
      }
    }
    return victims;
  }

  @override
  Future<bool> exists() => _inner.exists();

  @override
  Future<bool> open() => _inner.open();

  @override
  Future<dynamic> updateOrInsert(CacheObject cacheObject) {
    // Counts as content: a re-download reuses the row id with new bytes,
    // and a cheap extra scan beats a stale skip. Read bumps also land here
    // but only on cold caches, so the skip still holds in steady state.
    _noteContentMutation();
    if (cacheObject.id == null) {
      return _inner.updateOrInsert(cacheObject);
    }
    // A row write keeps content fields but never advances `touched`:
    // eviction reads the usage registry, not the read time. Downloads stamp
    // through `insert`. A 30d+ file revalidated with new bytes keeps its age
    // and can stale-evict once; the next view re-downloads and re-stamps.
    return _inner.update(cacheObject, setTouchedToNow: false);
  }

  @override
  Future<CacheObject> insert(CacheObject cacheObject, {bool setTouchedToNow = true}) {
    _noteContentMutation();
    return _inner.insert(cacheObject, setTouchedToNow: setTouchedToNow);
  }

  @override
  Future<CacheObject?> get(String key) => _inner.get(key);

  @override
  Future<int> delete(int id) {
    _noteContentMutation();
    return _inner.delete(id);
  }

  @override
  Future<int> deleteAll(Iterable<int> ids) {
    _noteContentMutation();
    return _inner.deleteAll(ids);
  }

  @override
  Future<int> update(CacheObject cacheObject, {bool setTouchedToNow = true}) {
    // The package never calls this directly; keep the pin in one place.
    _noteContentMutation();
    return _inner.update(cacheObject, setTouchedToNow: false);
  }

  @override
  Future<List<CacheObject>> getAllObjects() => _inner.getAllObjects();

  @override
  Future<List<CacheObject>> getOldObjects(Duration maxAge) async {
    final old = await _inner.getOldObjects(maxAge);
    // A scored URL is in active rotation; age alone must not evict it.
    // Unscored URLs keep the old behavior, as does a missing registry.
    final policy = budget.policy;
    if (policy == null || old.isEmpty) return old;
    return [
      for (final o in old)
        if (policy.score(o.key) == null) o,
    ];
  }

  @override
  Future<bool> close() => _inner.close();

  @override
  Future<void> deleteDataFile() => _inner.deleteDataFile();
}

/// Emote downloads: adds the User-Agent some CDNs require and counts the
/// bytes toward data usage.
class _EmoteFileService extends FileService {
  _EmoteFileService(this._inner);

  final FileService _inner;

  @override
  int get concurrentFetches => _inner.concurrentFetches;

  @override
  set concurrentFetches(int value) => _inner.concurrentFetches = value;

  @override
  Future<FileServiceResponse> get(String url, {Map<String, String>? headers}) async {
    final response = await _inner.get(url, headers: {'User-Agent': 'ermchat', ...?headers});
    return _CountedResponse(response);
  }
}

class _CountedResponse implements FileServiceResponse {
  _CountedResponse(this._inner);

  final FileServiceResponse _inner;

  @override
  Stream<List<int>> get content => _inner.content.map((chunk) {
    DataUsageStats.I.recordEmoteDownload(chunk.length);
    return chunk;
  });

  @override
  int? get contentLength => _inner.contentLength;

  @override
  int get statusCode => _inner.statusCode;

  @override
  DateTime get validTill => _inner.validTill;

  @override
  String? get eTag => _inner.eTag;

  @override
  String get fileExtension => _inner.fileExtension;
}

/// Dedicated disk cache for emote images. Every emote render (chat, emote
/// menu, sheet, autocomplete) shares this store: the custom loop
/// through `EmoteImages.bytes`, stock cells via [CachedNetworkImageProvider]
/// with this manager. Chat Giphy GIFs are the exception (memory-only).
///
/// Every download is written to disk. The cap is enforced by the package's
/// own cleanup through [EmoteCacheRepository], which trims to [maxBytes] by
/// usage priority in the background, so the cap is soft for up to one
/// cleanup interval. [enforceNow] (settings Apply / startup) trims at once.
class EmoteCacheManager extends CacheManager {
  factory EmoteCacheManager([Config? config]) => EmoteCacheManager._build(config ?? _defaultConfig());

  @visibleForTesting
  factory EmoteCacheManager.forTesting(Config config, {DateTime Function()? now}) =>
      EmoteCacheManager._build(config, now);

  factory EmoteCacheManager._build(Config config, [DateTime Function()? now]) {
    final repo = EmoteCacheRepository(config.repo, EmoteCacheBudget(), now: now);
    return EmoteCacheManager._(
      repo,
      Config(
        config.cacheKey,
        stalePeriod: config.stalePeriod,
        maxNrOfCacheObjects: config.maxNrOfCacheObjects,
        repo: repo,
        fileSystem: config.fileSystem,
        fileService: _EmoteFileService(config.fileService),
      ),
    );
  }

  EmoteCacheManager._(this._repo, super.config);

  static Config _defaultConfig() => Config(
    'emoteImageCacheV3',
    // The byte budget binds first; this stays non-binding for large libraries.
    maxNrOfCacheObjects: 20000,
    stalePeriod: const Duration(days: 30),
    fileService: HttpFileService(httpClient: emoteFetchClient),
  );

  final EmoteCacheRepository _repo;

  EmoteCacheBudget get _budget => _repo.budget;

  /// Byte budget for cached emote files.
  int get maxBytes => _budget.maxBytes;

  // The settings edge owns the range; assign raw here.
  set maxBytes(int value) {
    _budget.maxBytes = value;
  }

  /// Keep-priority policy for trimming. Set by the image owner from its usage
  /// registry.
  EmoteImagePolicy? get policy => _budget.policy;

  set policy(EmoteImagePolicy? value) => _budget.policy = value;

  /// Forgets memoized existence answers for trimmed keys. Set by the image
  /// owner; the trim paths call it for every victim they return or remove.
  void Function(String key)? get onEvict => _repo.onEvict;

  set onEvict(void Function(String key)? value) => _repo.onEvict = value;

  /// Trims to [maxBytes] now instead of on the next cleanup (settings Apply
  /// and startup, after the cap may have dropped).
  Future<void> enforceNow() async {
    try {
      // The repo opens lazily; enumerating before that throws.
      await _repo.open();
      // One scan: the row set both measures the total and picks the victims.
      final objects = await _repo.getAllObjects();
      var total = 0;
      for (final object in objects) {
        total += object.length ?? 0;
      }
      if (_budget.fits(total)) return;
      final victims = _budget.overBudget(objects, _repo.now());
      final evict = _repo.onEvict;
      for (final object in victims) {
        try {
          await removeFile(object.key);
        } catch (_) {
          // A missing file or a racing removal is fine; it's already gone.
        }
        evict?.call(object.key);
      }
      if (victims.isNotEmpty) {
        logDebug('[EmoteCacheManager] trimmed ${victims.length} files');
      }
    } catch (_) {
      // Enumeration can fail (e.g. db closed); the next cleanup retries.
    }
  }

  /// Deletes cache files that no index row references and returns the count,
  /// or null when the sweep could not run.
  ///
  /// A killed download can leave a file before its row exists, which [stats]
  /// cannot see. Files touched within [minAge] stay for that window.
  Future<int?> sweepOrphans({Duration minAge = const Duration(hours: 1)}) async {
    try {
      await _repo.open();
      final tracked = {for (final object in await _repo.getAllObjects()) object.relativePath};
      final directory = (await config.fileSystem.createFile('sweep')).parent.path;
      final cutoff = _repo.now().subtract(minAge).millisecondsSinceEpoch;
      final dbName = '${config.cacheKey}.db';
      return await Isolate.run(() => _deleteOrphanFiles(directory, tracked, cutoff, dbName));
    } catch (e) {
      logDebug('[EmoteCacheManager] orphan sweep failed: $e');
      return null;
    }
  }

  /// Counts the cached emote files still present on disk and their total size.
  /// Returns an empty snapshot if the cache can't be inspected.
  Future<EmoteCacheStats> stats() async {
    try {
      final aggregate = await _repo.aggregate();
      if (aggregate != null) {
        var count = aggregate.count;
        var bytes = aggregate.bytes;
        // Only rows without a recorded length need a file stat.
        for (final object in aggregate.unknownLength) {
          final file = await config.fileSystem.createFile(object.relativePath);
          if (await file.exists()) {
            count++;
            bytes += await file.length();
          }
        }
        return EmoteCacheStats(fileCount: count, totalBytes: bytes);
      }
      final objects = await _repo.getAllObjects();
      var count = 0;
      var bytes = 0;
      for (final object in objects) {
        final file = await config.fileSystem.createFile(object.relativePath);
        if (await file.exists()) {
          count++;
          bytes += object.length ?? await file.length();
        }
      }
      return EmoteCacheStats(fileCount: count, totalBytes: bytes);
    } catch (_) {
      // Stats are best effort: report an empty cache.
      return const EmoteCacheStats(fileCount: 0, totalBytes: 0);
    }
  }
}

/// Deletes files under [directory] that are neither tracked nor a cache
/// database file, last modified before [cutoffMs]. Runs on its own isolate so
/// the scan does not block the UI.
int _deleteOrphanFiles(String directory, Set<String> tracked, int cutoffMs, String dbName) {
  var deleted = 0;
  for (final entity in Directory(directory).listSync(followLinks: false)) {
    if (entity is! File) continue;
    final name = entity.uri.pathSegments.last;
    if (tracked.contains(name) || name == dbName || name.startsWith('$dbName-')) {
      continue;
    }
    try {
      if (entity.statSync().modified.millisecondsSinceEpoch >= cutoffMs) {
        continue;
      }
      entity.deleteSync();
      deleted++;
    } on FileSystemException {
      // A racing removal or an unreadable file; the next sweep retries.
    }
  }
  return deleted;
}
