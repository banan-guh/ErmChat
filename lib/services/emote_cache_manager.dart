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
import '../util/semaphore.dart';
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

/// One dedupe-index entry: where [key]'s bytes live, how many there are,
/// and their hash once a download has observed it.
class _IndexedFile {
  const _IndexedFile(this.key, this.path, this.length, this.hash);

  final String key;
  final String path;
  final int length;
  final int? hash;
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

  /// Content-hash dedupe index: every row write records length and path, and
  /// a fresh download adds its hash. A new body then only reads the files
  /// whose recorded length matches, instead of every cached file.
  final Map<String, _IndexedFile> _dedupeIndex = {};
  bool _dedupeIndexed = false;

  Future<void> _ensureDedupeIndexed() async {
    if (_dedupeIndexed) return;
    final seen = <String, _IndexedFile>{};
    for (final o in await _inner.getAllObjects()) {
      seen[o.key] = _IndexedFile(o.key, o.relativePath, o.length ?? -1, null);
    }
    _dedupeIndex
      ..clear()
      ..addAll(seen);
    _dedupeIndexed = true;
  }

  void _noteRow(CacheObject o) {
    final prev = _dedupeIndex[o.key];
    final length = o.length ?? -1;
    _dedupeIndex[o.key] = (prev != null && prev.hash != null && prev.path == o.relativePath && prev.length == length)
        ? prev
        : _IndexedFile(o.key, o.relativePath, length, null);
  }

  /// Records a freshly hashed download, so later bodies compare against it
  /// without rereading its file.
  Future<void> _dedupeNoteStored(String key, String relativePath, int length, int hash) async {
    await _ensureDedupeIndexed();
    _dedupeIndex[key] = _IndexedFile(key, relativePath, length, hash);
  }

  /// Rows whose file could hold [length] bytes: exact matches plus rows with
  /// no recorded length. The caller byte-compares before trusting a match.
  Future<List<_IndexedFile>> _dedupeSiblingsOf(String key, int length) async {
    await _ensureDedupeIndexed();
    return [
      for (final e in _dedupeIndex.entries)
        if (e.key != key && (e.value.length == length || e.value.length < 0)) e.value,
    ];
  }

  /// Whether another row points at [key]'s file. A lone row owns its file.
  Future<bool> _dedupeSharesPath(String key) async {
    await _ensureDedupeIndexed();
    var own = _dedupeIndex[key];
    if (own == null) {
      final row = await _inner.get(key);
      if (row == null) return false;
      own = _IndexedFile(key, row.relativePath, row.length ?? -1, null);
      _dedupeIndex[key] = own;
    }
    return _dedupeIndex.values.any((o) => o.key != key && o.path == own!.path);
  }

  /// Points [key]'s row at [canonicalPath] with no recorded length, so the
  /// shared file is budgeted once. Returns false when the row is gone.
  Future<bool> _dedupeAliasRow(String key, String canonicalPath) async {
    final current = await _inner.get(key);
    if (current == null) return false;
    _noteContentMutation();
    await _inner.update(current.copyWith(relativePath: canonicalPath, length: 0), setTouchedToNow: true);
    final prev = _dedupeIndex[key];
    _dedupeIndex[key] = _IndexedFile(key, canonicalPath, 0, prev?.hash);
    return true;
  }

  /// Moves [key]'s row to [relativePath], keeping its length. A trim-time
  /// repoint pins touched like the other trim writes.
  Future<bool> _dedupeRepoint(String key, String relativePath) async {
    final current = await _inner.get(key);
    if (current == null) return false;
    _noteContentMutation();
    await _inner.update(current.copyWith(relativePath: relativePath), setTouchedToNow: false);
    final prev = _dedupeIndex[key];
    final length = current.length ?? -1;
    _dedupeIndex[key] = _IndexedFile(key, relativePath, length, prev?.hash);
    return true;
  }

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
    if (victims.isNotEmpty && victims.length < objects.length) {
      // Rows sharing a victim's file go together: the package deletes the
      // file with the first victim row, so a left-behind row would point at
      // a missing file. Scoring is untouched; this only keeps shared rows
      // coherent. No-op when nothing is shared.
      final victimPaths = {for (final v in victims) v.relativePath};
      final victimKeys = {for (final v in victims) v.key};
      for (final o in objects) {
        if (!victimKeys.contains(o.key) && victimPaths.contains(o.relativePath)) {
          victims.add(o);
          evict?.call(o.key);
        }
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
    _noteRow(cacheObject);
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
    _noteRow(cacheObject);
    return _inner.insert(cacheObject, setTouchedToNow: setTouchedToNow);
  }

  @override
  Future<CacheObject?> get(String key) => _inner.get(key);

  @override
  Future<int> delete(int id) {
    _noteContentMutation();
    // The repo deletes by id while the index keys by url; resync on the
    // next lookup instead of guessing the mapping. A stale entry only
    // costs an existence check, never a wrong alias.
    _dedupeIndexed = false;
    _dedupeIndex.clear();
    return _inner.delete(id);
  }

  @override
  Future<int> deleteAll(Iterable<int> ids) {
    _noteContentMutation();
    _dedupeIndexed = false;
    _dedupeIndex.clear();
    return _inner.deleteAll(ids);
  }

  @override
  Future<int> update(CacheObject cacheObject, {bool setTouchedToNow = true}) {
    // The package never calls this directly; keep the pin in one place.
    _noteContentMutation();
    _noteRow(cacheObject);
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

  /// Content-hash dedupe gauges (bench/tests). [dedupeDownloads] counts fresh
  /// downloads passing the post-hoc check, [dedupeVerifyReads] the file reads
  /// that check performs, [dedupeAliases] the rows folded onto a shared file,
  /// and [dedupeSavedBytes] the bytes those rows would have stored twice.
  int dedupeDownloads = 0;
  int dedupeVerifyReads = 0;
  int dedupeAliases = 0;
  int dedupeSavedBytes = 0;

  final Semaphore _dedupeGate = Semaphore(1);
  int _privCounter = 0;

  /// Streams a cached file, downloading on a miss like the package. A fresh
  /// download whose bytes already sit under another url aliases that file
  /// instead of storing twice; distinct bodies flow through untouched.
  @override
  Stream<FileResponse> getFileStream(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
  }) {
    final effectiveKey = key ?? url;
    final controller = StreamController<FileResponse>();
    unawaited(_pushDeduped(controller, url, effectiveKey, headers, withProgress));
    return controller.stream;
  }

  Future<void> _pushDeduped(
    StreamController<FileResponse> controller,
    String url,
    String key,
    Map<String, String>? headers,
    bool withProgress,
  ) async {
    try {
      await for (final response in super.getFileStream(url, key: key, headers: headers, withProgress: withProgress)) {
        if (response is FileInfo && response.source == FileSource.Online) {
          controller.add(await _dedupeGate.withPermit(() => _aliasIfDuplicate(key, response)));
        } else {
          controller.add(response);
        }
      }
      await controller.close();
    } catch (e, s) {
      if (!controller.isClosed) {
        controller.addError(e, s);
        await controller.close();
      }
    }
  }

  /// Folds [key]'s fresh download onto a byte-identical cached file, or keeps
  /// it when nothing matches. Hash equality alone never aliases: candidates
  /// with the same length hash-match first, then byte-compare.
  Future<FileInfo> _aliasIfDuplicate(String key, FileInfo info) async {
    List<int> bytes;
    try {
      bytes = await info.file.readAsBytes();
    } catch (_) {
      return info;
    }
    if (bytes.isEmpty) return info;
    dedupeDownloads++;
    dedupeVerifyReads++;
    final hash = _contentHash(bytes);
    final fresh = await _repo.get(key);
    if (fresh == null) return info;
    await _repo._dedupeNoteStored(key, fresh.relativePath, bytes.length, hash);
    for (final candidate in await _repo._dedupeSiblingsOf(key, bytes.length)) {
      if (candidate.hash != null && candidate.hash != hash) continue;
      final file = await config.fileSystem.createFile(candidate.path);
      bool exists;
      try {
        exists = await file.exists();
      } catch (_) {
        continue;
      }
      if (!exists) continue;
      List<int> other;
      try {
        other = await file.readAsBytes();
      } catch (_) {
        continue;
      }
      dedupeVerifyReads++;
      final otherHash = candidate.hash ?? _contentHash(other);
      if (candidate.hash == null) {
        await _repo._dedupeNoteStored(candidate.key, candidate.path, other.length, otherHash);
      }
      if (otherHash != hash || other.length != bytes.length || !_bytesEqual(other, bytes)) continue;
      if (candidate.path == fresh.relativePath) return info;
      // The target can vanish under a racing trim; recheck before committing.
      try {
        if (!await (await config.fileSystem.createFile(candidate.path)).exists()) continue;
      } catch (_) {
        continue;
      }
      if (!await _repo._dedupeAliasRow(key, candidate.path)) return info;
      dedupeAliases++;
      dedupeSavedBytes += bytes.length;
      try {
        await info.file.delete();
      } catch (_) {
        // An orphan sweep reclaims a file whose row is already gone.
      }
      final canonical = await config.fileSystem.createFile(candidate.path);
      return FileInfo(canonical, FileSource.Online, info.validTill, info.originalUrl, statusCode: info.statusCode);
    }
    return info;
  }

  /// Removes [key]. A row sharing its file with survivors first moves to a
  /// private copy, so the package delete behind this call cannot strand them.
  @override
  Future<void> removeFile(String key) async {
    if (await _repo._dedupeSharesPath(key)) {
      await _privatize(key);
    }
    await super.removeFile(key);
  }

  /// Copies [key]'s shared file to a private path and repoints its row, then
  /// refreshes the package mem-cache past the stale entry. The following
  /// package delete then removes only the copy and the row.
  Future<void> _privatize(String key) async {
    final current = await _repo.get(key);
    if (current == null) return;
    if (!await _repo._dedupeSharesPath(key)) return;
    final file = await config.fileSystem.createFile(current.relativePath);
    bool exists;
    try {
      exists = await file.exists();
    } catch (_) {
      return;
    }
    if (!exists) return;
    List<int> bytes;
    try {
      bytes = await file.readAsBytes();
    } catch (_) {
      return;
    }
    final path = current.relativePath;
    final dot = path.lastIndexOf('.');
    final fresh = dot < 0
        ? '$path-priv${_privCounter++}'
        : '${path.substring(0, dot)}-priv${_privCounter++}${path.substring(dot)}';
    try {
      await (await config.fileSystem.createFile(fresh)).writeAsBytes(bytes);
    } catch (_) {
      return;
    }
    if (!await _repo._dedupeRepoint(key, fresh)) {
      try {
        await (await config.fileSystem.createFile(fresh)).delete();
      } catch (_) {}
      return;
    }
    // The mem-cache still maps the key to the shared file; reread the row
    // past it so the delete below targets the copy.
    try {
      await super.getFileFromCache(key, ignoreMemCache: true);
    } catch (_) {}
  }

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

/// FNV-1a 64-bit hash of [bytes]. Buckets same-length candidates; a match
/// still byte-compares before aliasing, so collisions only cost a read.
int _contentHash(List<int> bytes) {
  var hash = 0xcbf29ce484222325;
  for (final b in bytes) {
    hash ^= b;
    hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
  }
  return hash;
}

/// Byte equality without allocating. Lengths are checked by the caller.
bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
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
