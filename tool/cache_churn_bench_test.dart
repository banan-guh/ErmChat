// Emote/badge disk-cache churn bench: how many bytes get (re)downloaded and
// (re)written per synthetic chat session, and where the amplification is.
//
// Run: flutter test tool/cache_churn_bench_test.dart
//
// Method:
// * Fake FileService (no network) serves deterministic synthetic bodies for
//   U distinct emote URLs. Sizes are lognormal around ~32KB, the order of
//   magnitude of real emote GIFs.
// * The REAL EmoteCacheManager (byte budget, usage-priority trim, background
//   repo/file writes) runs on an in-memory file system and a counting repo,
//   so every GET, file write and repo read/write is observed, not modeled.
// * Views follow a Zipf popularity rank over one scrolling session of
//   [sessionMin] simulated minutes. A trim runs every 10 simulated minutes,
//   mirroring the package cleanup cadence (at most one run per 10s while
//   active); the trim itself is the real enforceNow path.
// * Scenario A caps bytes below the working set (churn). Scenario B fits the
//   whole set (control: hits should dominate, thrash should be zero).
// * The usage-registry flush is a MODEL of the debounced batch write
//   (dirty set, one commit per 30 sim-seconds when dirty); everything else is
//   measured. Anything marked MODEL cannot run without CacheDb/sqflite.
// * Filesystem-vs-ledger reconciliation uses 4KB block rounding over the
//   measured size distribution, scaled to the reported 2204-file census.
//
// The bench prints a compact table and asserts structural invariants only,
// never absolute timings.
import 'dart:async';
import 'dart:math' as math;

import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/emotes/emote_picker.dart';
import 'package:ermchat/models/emote_fetch_tier.dart';
import 'package:ermchat/services/emote_cache_manager.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';

// ── Bench parameters ──────────────────────────────────────────────────────
const _uniqueUrls = 1200;
const _views = 24000;
const _sessionMin = 120;
const _zipfS = 1.05;
const _trimEverySimMin = 10;
const _capChurnBytes = 16 * 1024 * 1024;
const _capControlBytes = 128 * 1024 * 1024;
const _fsBlock = 4096;

// ── Fake network ──────────────────────────────────────────────────────────
class _FakeBody {
  _FakeBody(this.sizeBytes, this.bytes);

  final int sizeBytes;
  final List<int> bytes;
}

class _FakeResponse implements FileServiceResponse {
  _FakeResponse(this.body);

  final _FakeBody body;

  @override
  Stream<List<int>> get content => Stream.value(body.bytes);

  @override
  int? get contentLength => body.sizeBytes;

  @override
  int get statusCode => 200;

  @override
  DateTime get validTill => DateTime.now().add(const Duration(days: 30));

  @override
  String? get eTag => null;

  @override
  String get fileExtension => '.webp';
}

class _FakeFileService extends FileService {
  _FakeFileService(this.bodies);

  final Map<String, _FakeBody> bodies;

  int gets = 0;
  int bytesServed = 0;

  @override
  Future<FileServiceResponse> get(String url, {Map<String, String>? headers}) async {
    final body = bodies[url];
    if (body == null) {
      throw HttpExceptionWithStatus(404, 'bench: unknown url $url');
    }
    gets++;
    bytesServed += body.sizeBytes;
    return _FakeResponse(body);
  }
}

// ── Counting repo ─────────────────────────────────────────────────────────
// In-memory CacheInfoRepository that counts every metadata read/write, so
// repo traffic per view is measured on the real manager code path.
class _CountingRepo implements CacheInfoRepository {
  final Map<String, CacheObject> _byKey = {};
  int _nextId = 1;

  int gets = 0;
  int inserts = 0;
  int updates = 0;
  int updateOrInserts = 0;
  int deletes = 0;
  int scans = 0;

  /// Writes that advance the stored timestamp (real disk churn for #2).
  /// Inserts always stamp; updates only when the caller lets them.
  int tsWrites = 0;

  @override
  Future<bool> exists() async => _byKey.isNotEmpty;

  @override
  Future<bool> open() async => true;

  @override
  Future<dynamic> updateOrInsert(CacheObject cacheObject) async {
    updateOrInserts++;
    if (cacheObject.id == null) {
      return insert(cacheObject);
    }
    return update(cacheObject);
  }

  @override
  Future<CacheObject> insert(CacheObject cacheObject, {bool setTouchedToNow = true}) async {
    inserts++;
    tsWrites++;
    final withId = cacheObject.id == null ? cacheObject.copyWith(id: _nextId++) : cacheObject;
    _byKey[withId.key] = withId;
    return withId;
  }

  @override
  Future<CacheObject?> get(String key) async {
    gets++;
    return _byKey[key];
  }

  @override
  Future<int> delete(int id) async {
    deletes++;
    final before = _byKey.length;
    _byKey.removeWhere((_, o) => o.id == id);
    return before - _byKey.length;
  }

  @override
  Future<int> deleteAll(Iterable<int> ids) async {
    deletes++;
    final idSet = ids.toSet();
    final before = _byKey.length;
    _byKey.removeWhere((_, o) => idSet.contains(o.id));
    return before - _byKey.length;
  }

  @override
  Future<int> update(CacheObject cacheObject, {bool setTouchedToNow = true}) async {
    updates++;
    if (setTouchedToNow) tsWrites++;
    _byKey[cacheObject.key] = cacheObject;
    return 1;
  }

  @override
  Future<List<CacheObject>> getAllObjects() async {
    scans++;
    return _byKey.values.toList();
  }

  @override
  Future<List<CacheObject>> getObjectsOverCapacity(int capacity) async => [];

  @override
  Future<List<CacheObject>> getOldObjects(Duration maxAge) async => [];

  @override
  Future<bool> close() async => true;

  @override
  Future<void> deleteDataFile() async {}
}

// ── Session model ─────────────────────────────────────────────────────────
class _ScenarioResult {
  _ScenarioResult({
    required this.name,
    required this.capBytes,
    required this.gets,
    required this.bytesWritten,
    required this.hitReads,
    required this.hitBytes,
    required this.evictions,
    required this.thrashUrls,
    required this.thrashBytes,
    required this.repoGets,
    required this.repoWrites,
    required this.tsWrites,
    required this.flushCommits,
    required this.flushRows,
    required this.orphanFiles,
    required this.orphanBytes,
    required this.trimScans,
    required this.trimMs,
    required this.swept,
    required this.sweepMs,
    required this.ledgerBytes,
    required this.fsModelBytes,
  });

  final String name;
  final int capBytes;
  final int gets;
  final int bytesWritten;
  final int hitReads;
  final int hitBytes;
  final int evictions;
  final int thrashUrls;
  final int thrashBytes;
  final int repoGets;
  final int repoWrites;

  /// Timestamp-advancing inner writes per view (the #2 churn metric).
  final int tsWrites;
  final int flushCommits;
  final int flushRows;
  final int orphanFiles;
  final int orphanBytes;
  final int trimScans;
  final int trimMs;
  final int? swept;
  final int sweepMs;
  final int ledgerBytes;
  final int fsModelBytes;

  double get _min => _sessionMin.toDouble();
  String get getsPerMin => (gets / _min).toStringAsFixed(1);
  String get writtenPerMin => _mb(bytesWritten / _min);
  String get servedPerMin => _mb(hitBytes / _min);
  String get evictPerHour => (evictions / (_min / 60)).toStringAsFixed(1);
  String get metaPerView => ((repoGets + repoWrites + flushRows) / _views).toStringAsFixed(2);
  String get tsPerView => (tsWrites / _views).toStringAsFixed(2);
  String get thrashShare => bytesWritten == 0 ? '0.0' : (100 * thrashBytes / bytesWritten).toStringAsFixed(1);
}

String _mb(double bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(2)}MB';

// Deterministic lognormal sizes: median ~24KB, long tail to ~200KB.
Map<String, _FakeBody> _bodies(math.Random rng) {
  final out = <String, _FakeBody>{};
  for (var i = 0; i < _uniqueUrls; i++) {
    final normal = math.sqrt(-2 * math.log(rng.nextDouble())) * math.cos(2 * math.pi * rng.nextDouble());
    final size = (24576 * math.exp(0.9 * normal)).round().clamp(4096, 220000);
    out['https://cdn.example.com/emote/$i.webp'] = _FakeBody(size, List.filled(size, i & 0xff));
  }
  return out;
}

// Rank weights for Zipf(s) over [n] ranks, cumulative.
List<double> _zipfCdf([int n = _uniqueUrls]) {
  final weights = List.generate(n, (i) => 1 / math.pow(i + 1, _zipfS));
  final total = weights.fold(0.0, (a, b) => a + b);
  var acc = 0.0;
  return [for (final w in weights) acc += w / total];
}

int _pickRank(List<double> cdf, double u) {
  var lo = 0;
  var hi = cdf.length - 1;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (cdf[mid] < u) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

Future<_ScenarioResult> _runScenario(String name, int capBytes, Map<String, _FakeBody> bodies) async {
  final urls = bodies.keys.toList();
  final cdf = _zipfCdf();
  final rng = math.Random(42);
  final service = _FakeFileService(bodies);
  final repo = _CountingRepo();
  // ignore: invalid_use_of_visible_for_testing_member, bench needs the test seam
  final manager = EmoteCacheManager.forTesting(
    Config(name, repo: repo, fileSystem: MemoryCacheSystem(), fileService: service),
  );
  manager.maxBytes = capBytes;
  var evictions = 0;
  manager.onEvict = (_) => evictions++;

  final downloadsPerUrl = <String, int>{};
  var hitReads = 0;
  var hitBytes = 0;
  const viewsPerSimMin = _views / _sessionMin;
  final trimEveryViews = (_trimEverySimMin * viewsPerSimMin).round();

  // MODEL of the registry debounce: one batch commit per 30 sim-seconds while
  // any touch landed in the window; rows count distinct touched URLs.
  var flushCommits = 0;
  var flushRows = 0;
  var dirty = <String>{};
  var lastFlushView = 0;
  final flushEveryViews = (0.5 * viewsPerSimMin).round();

  final trimSw = Stopwatch();
  var trimScans = 0;
  for (var v = 0; v < _views; v++) {
    final url = urls[_pickRank(cdf, rng.nextDouble())];
    final info = await manager.getFileStream(url).firstWhere((r) => r is FileInfo) as FileInfo;
    if (info.source == FileSource.Online) {
      downloadsPerUrl.update(url, (n) => n + 1, ifAbsent: () => 1);
    } else {
      hitReads++;
      hitBytes += await info.file.length();
    }
    dirty.add(url);
    if (v - lastFlushView >= flushEveryViews) {
      flushCommits++;
      flushRows += dirty.length;
      dirty = <String>{};
      lastFlushView = v;
    }
    if ((v + 1) % trimEveryViews == 0) {
      trimSw.start();
      await manager.enforceNow();
      trimSw.stop();
      trimScans++;
    }
  }
  if (dirty.isNotEmpty) {
    flushCommits++;
    flushRows += dirty.length;
  }

  var thrashUrls = 0;
  var thrashBytes = 0;
  for (final entry in downloadsPerUrl.entries) {
    if (entry.value > 1) {
      thrashUrls++;
      thrashBytes += bodies[entry.key]!.sizeBytes * (entry.value - 1);
    }
  }

  // Orphans: files on disk with no repo row. MemoryCacheSystem exposes its
  // backing directory, so the listing is real for this harness.
  final tracked = {for (final o in await repo.getAllObjects()) o.relativePath};
  var orphanFiles = 0;
  var orphanBytes = 0;
  final dir = await (manager.config.fileSystem as MemoryCacheSystem).directory;
  for (final entity in dir.listSync()) {
    final path = entity.path;
    final base = path.split('/').last;
    if (tracked.contains(base)) continue;
    orphanFiles++;
    try {
      orphanBytes += await entity.stat().then((s) => s.size);
    } catch (_) {}
  }

  // Sweep cost on this harness: MemoryCacheSystem has no real directory, so
  // the isolate walk finds nothing; the timing covers open plus enumerate.
  final sweepSw = Stopwatch()..start();
  final swept = await manager.sweepOrphans();
  sweepSw.stop();

  // Ledger (SUM(length), what stats()/settings report) vs block-rounded disk.
  var ledger = 0;
  var fsModel = 0;
  for (final o in await repo.getAllObjects()) {
    final size = o.length ?? bodies[o.key]?.sizeBytes ?? 0;
    ledger += size;
    fsModel += ((size + _fsBlock - 1) ~/ _fsBlock) * _fsBlock;
  }

  return _ScenarioResult(
    name: name,
    capBytes: capBytes,
    gets: service.gets,
    bytesWritten: service.bytesServed,
    hitReads: hitReads,
    hitBytes: hitBytes,
    evictions: evictions,
    thrashUrls: thrashUrls,
    thrashBytes: thrashBytes,
    repoGets: repo.gets,
    repoWrites: repo.inserts + repo.updates + repo.updateOrInserts + repo.deletes,
    tsWrites: repo.tsWrites,
    flushCommits: flushCommits,
    flushRows: flushRows,
    orphanFiles: orphanFiles,
    orphanBytes: orphanBytes,
    trimScans: trimScans,
    trimMs: trimSw.elapsedMilliseconds,
    swept: swept,
    sweepMs: sweepSw.elapsedMilliseconds,
    ledgerBytes: ledger,
    fsModelBytes: fsModel,
  );
}

// * The duplication census (scenario C) tags every fake URL with
//   (emoteId, role) and drives the REAL EmotePicker.resolve per view, so the
//   share of bytes spent on second scales, format variants and identical
//   bytes under distinct URLs is measured, not modeled.
//

// ── Duplication census ────────────────────────────────────────────────────
// How many scales or formats of the same emote end up stored. Every fake URL
// carries (emoteIdx, role): s/m are the provider scales, fmt is another
// provider's bytes for the same scale role, alias is identical bytes under
// a distinct URL. The session flips low tier (mobile) to high tier (wifi)
// halfway: tier upgrades pull a second scale where downgrades render the
// cached better scale for free.
const _dupEmotes = 800;
const _dupViews = 20000;

class _DupUrl {
  _DupUrl(this.url, this.emoteIdx, this.role);

  final String url;
  final int emoteIdx;

  /// s/m: provider scale; fmt: same role, other provider, other bytes;
  /// alias: same role, other provider, identical bytes.
  final String role;
}

double _logNormal(math.Random rng, double median, double sigma) {
  final normal = math.sqrt(-2 * math.log(rng.nextDouble())) * math.cos(2 * math.pi * rng.nextDouble());
  return median * math.exp(sigma * normal);
}

Future<void> _runDuplicationCensus() async {
  final rng = math.Random(11);
  final bodies = <String, _FakeBody>{};
  final tags = <String, _DupUrl>{};
  final variants = <List<Emote>>[];

  void addBody(String url, int size, int fill) {
    bodies[url] = _FakeBody(size, List.filled(size, fill));
  }

  for (var i = 0; i < _dupEmotes; i++) {
    final sUrl = 'https://cdn.example.com/e/$i/s.webp';
    final mUrl = 'https://cdn.example.com/e/$i/m.webp';
    final lUrl = 'https://cdn.example.com/e/$i/l.webp';
    addBody(sUrl, _logNormal(rng, 10240, 0.7).round().clamp(3072, 30720), i & 0xff);
    addBody(mUrl, _logNormal(rng, 35840, 0.8).round().clamp(8192, 153600), (i >> 2) & 0xff);
    tags[sUrl] = _DupUrl(sUrl, i, 's');
    tags[mUrl] = _DupUrl(mUrl, i, 'm');
    // Large exists on the provider and is probe-tried, but chat never
    // downloads it, so it carries no body here.
    tags[lUrl] = _DupUrl(lUrl, i, 'l');
    final list = [
      Emote(
        id: 'dup$i-a',
        code: 'dup$i',
        meta: const SevenTvMeta(),
        scales: {EmoteScale.small: sUrl, EmoteScale.medium: mUrl, EmoteScale.large: lUrl},
      ),
    ];
    if (i % 12 == 0) {
      // Second provider, same roles, re-encoded bytes.
      final sB = 'https://bttv.example.com/e/$i/s.gif';
      final mB = 'https://bttv.example.com/e/$i/m.gif';
      addBody(sB, (bodies[sUrl]!.sizeBytes * 1.3).round(), (i + 7) & 0xff);
      addBody(mB, (bodies[mUrl]!.sizeBytes * 1.3).round(), (i + 13) & 0xff);
      tags[sB] = _DupUrl(sB, i, 'fmt');
      tags[mB] = _DupUrl(mB, i, 'fmt');
      list.add(
        Emote(
          id: 'dup$i-b',
          code: 'dup$i',
          meta: const SevenTvMeta(),
          scales: {EmoteScale.small: sB, EmoteScale.medium: mB},
        ),
      );
    } else if (i % 12 == 6) {
      // Same content, distinct URL: shares the body instance, so identical()
      // proves the bytes match exactly.
      final url = 'https://alias.example.com/e$i/m.webp';
      bodies[url] = bodies[mUrl]!;
      tags[url] = _DupUrl(url, i, 'alias');
      list.add(Emote(id: 'dup$i-c', code: 'dup$i', meta: const SevenTvMeta(), scales: {EmoteScale.medium: url}));
    }
    variants.add(list);
  }

  final service = _FakeFileService(bodies);
  final repo = _CountingRepo();
  // ignore: invalid_use_of_visible_for_testing_member, bench needs the test seam
  final manager = EmoteCacheManager.forTesting(
    Config('dup', repo: repo, fileSystem: MemoryCacheSystem(), fileService: service),
  );
  manager.maxBytes = 256 * 1024 * 1024;
  var evictions = 0;
  manager.onEvict = (_) => evictions++;

  // Sync mirror of disk state feeding the real resolve policy. Exact while
  // nothing is ever evicted (asserted below).
  final cachedSet = <String>{};
  var probes = 0;
  bool syncCached(String url) {
    probes++;
    return cachedSet.contains(url);
  }

  final cdf = _zipfCdf(_dupEmotes);
  final vrng = math.Random(12);
  final downloadOrder = <String>[];
  var hitReads = 0;
  var nullResolves = 0;
  for (var v = 0; v < _dupViews; v++) {
    final idx = _pickRank(cdf, vrng.nextDouble());
    final list = variants[idx];
    final emote = list.length > 1 && vrng.nextDouble() < 0.35 ? list[1] : list[0];
    final tier = v < _dupViews ~/ 2 ? EmoteFetchTier.low : EmoteFetchTier.high;
    final picked = EmotePicker.resolve(emote, EmoteSurface.chat, tier, syncCached);
    if (picked == null) {
      nullResolves++;
      continue;
    }
    final info = await manager.getFileStream(picked.url).firstWhere((r) => r is FileInfo) as FileInfo;
    if (info.source == FileSource.Online) {
      downloadOrder.add(picked.url);
      cachedSet.add(picked.url);
    } else {
      hitReads++;
    }
  }

  // Stored-dup accounting: rows folded onto a shared file carry length 0,
  // so the ledger already counts shared bytes once. Every zero-length row
  // must share its path with a full-length row, and every alias url must
  // still resolve to its full body.
  final rows = await repo.getAllObjects();
  var ledger = 0;
  for (final o in rows) {
    ledger += o.length ?? bodies[o.key]?.sizeBytes ?? 0;
  }
  final byPath = <String, List<CacheObject>>{};
  for (final o in rows) {
    (byPath[o.relativePath] ??= []).add(o);
  }
  final aliasRows = [
    for (final o in rows)
      if ((o.length ?? -1) == 0) o,
  ];
  final sharedGroups = [
    for (final g in byPath.values)
      if (g.length > 1) g,
  ];
  for (final a in aliasRows) {
    final group = byPath[a.relativePath]!;
    expect(group.any((o) => (o.length ?? 0) > 0), isTrue, reason: 'dup: alias ${a.key} shares a full-length row');
    final info = await manager.getFileFromCache(a.key);
    expect(info, isNotNull, reason: 'dup: alias ${a.key} resolves');
    expect(await info!.file.length(), bodies[a.key]!.sizeBytes, reason: 'dup: alias ${a.key} keeps its full body');
    // A hash match never aliases alone: the shared file must hold the exact
    // expected bytes, so a false positive fails loudly here.
    expect(await info.file.readAsBytes(), bodies[a.key]!.bytes, reason: 'dup: alias ${a.key} serves identical bytes');
  }
  // ignore: avoid_print, bench output is the deliverable
  print(
    'dupStore: ledger=${_mb(ledger.toDouble())} aliasRows=${aliasRows.length} '
    'sharedPaths=${sharedGroups.length} saved=${_mb(manager.dedupeSavedBytes.toDouble())} '
    'aliases=${manager.dedupeAliases} verifyReads=${manager.dedupeVerifyReads} '
    '(${(manager.dedupeVerifyReads / manager.dedupeDownloads).toStringAsFixed(2)}/download)',
  );

  // Attribute every stored URL: first per emote is useful, the rest split by
  // mechanism. Identical bytes under a distinct URL are alias waste even
  // when they arrived as the tier target.
  var useful = 0;
  var tierDup = 0;
  var formatDup = 0;
  var aliasDup = 0;
  final seenEmotes = <int>{};
  final urlsPerEmote = <int, int>{};
  for (final url in downloadOrder) {
    final tag = tags[url]!;
    final size = bodies[url]!.sizeBytes;
    urlsPerEmote.update(tag.emoteIdx, (n) => n + 1, ifAbsent: () => 1);
    if (!seenEmotes.add(tag.emoteIdx)) {
      if (tag.role == 'alias') {
        aliasDup += size;
      } else if (tag.role == 'fmt') {
        formatDup += size;
      } else {
        tierDup += size;
      }
    } else {
      useful += size;
    }
  }
  var one = 0;
  var two = 0;
  var threePlus = 0;
  for (final n in urlsPerEmote.values) {
    if (n == 1) {
      one++;
    } else if (n == 2) {
      two++;
    } else {
      threePlus++;
    }
  }
  final total = useful + tierDup + formatDup + aliasDup;

  // Net after the existing dominated-scale cleanup (the app drops the small
  // once a better scale is cached): the small side is transient churn
  // (downloaded, written, deleted), not persistent waste. fmt and alias
  // copies survive that cleanup.
  var droppedSmalls = 0;
  final rolesPerEmote = <int, Set<String>>{};
  for (final url in downloadOrder.toSet()) {
    rolesPerEmote.putIfAbsent(tags[url]!.emoteIdx, () => {}).add(tags[url]!.role);
  }
  for (final url in downloadOrder.toSet()) {
    final tag = tags[url]!;
    if (tag.role == 's' && rolesPerEmote[tag.emoteIdx]!.contains('m')) {
      droppedSmalls += bodies[url]!.sizeBytes;
    }
  }
  final netTotal = total - droppedSmalls;
  final netDup = formatDup + aliasDup;

  expect(downloadOrder.length + hitReads, _dupViews, reason: 'dup: every view serves one file');
  expect(nullResolves, 0, reason: 'dup: chat tiers always resolve');
  expect(evictions, 0, reason: 'dup: cap fits, duplication is demand-side');
  expect(ledger, lessThanOrEqualTo(256 * 1024 * 1024), reason: 'dup: census stays unevicted');

  // ignore: avoid_print, bench output is the deliverable
  print(
    'dup: emotes=$_dupEmotes views=$_dupViews halves=low/high '
    'urlsStored=${downloadOrder.toSet().length} urlsPerEmote={1:$one,2:$two,3+:$threePlus} '
    'probes/view=${(probes / _dupViews).toStringAsFixed(2)}',
  );
  // ignore: avoid_print, bench output is the deliverable
  print(
    'dupBytes: total=${_mb(total.toDouble())} useful=${_mb(useful.toDouble())} '
    'tier=${_mb(tierDup.toDouble())} format=${_mb(formatDup.toDouble())} '
    'alias=${_mb(aliasDup.toDouble())} dupShare=${(100 * (total - useful) / total).toStringAsFixed(1)}%',
  );
  // ignore: avoid_print, bench output is the deliverable
  print(
    'dupNet: stored=${_mb(netTotal.toDouble())} transientSmall=${_mb(droppedSmalls.toDouble())} '
    'persistentDup=${_mb(netDup.toDouble())} '
    '(${(100 * netDup / netTotal).toStringAsFixed(1)}%: format+alias survive scale cleanup)',
  );
}

// Restart probe for #2: seed N URLs, then touch each once through a fresh
// store (cold mem-cache, warm DB). Pre-fix every touch advances `touched`;
// post-fix only content writes stamp.
Future<void> _runRestartProbe() async {
  final bodies = <String, _FakeBody>{};
  for (var i = 0; i < 200; i++) {
    final size = 8192 + ((i * 2654435761) % 24576);
    bodies['https://cdn.example.com/warm/$i.webp'] = _FakeBody(size, List.filled(size, i & 0xff));
  }
  final service = _FakeFileService(bodies);
  final repo = _CountingRepo();
  final fs = MemoryCacheSystem();
  // ignore: invalid_use_of_visible_for_testing_member, bench needs the test seam
  final seeder = EmoteCacheManager.forTesting(Config('warm', repo: repo, fileSystem: fs, fileService: service));
  seeder.maxBytes = 256 * 1024 * 1024;
  for (final url in bodies.keys) {
    await seeder.getFileStream(url).firstWhere((r) => r is FileInfo);
  }
  // ignore: invalid_use_of_visible_for_testing_member, bench needs the test seam
  final cold = EmoteCacheManager.forTesting(Config('cold', repo: repo, fileSystem: fs, fileService: service));
  cold.maxBytes = 256 * 1024 * 1024;
  final getsBefore = repo.gets;
  final tsBefore = repo.tsWrites;
  for (final url in bodies.keys) {
    await cold.getFileFromCache(url);
  }
  // ignore: avoid_print, bench output is the deliverable
  print(
    'restart: ${bodies.length} warm probes -> ${repo.gets - getsBefore} reads, ${repo.tsWrites - tsBefore} ts writes',
  );
}

// Idle-cleanup probe for #4: N consecutive package cleanups with no content
// change in between. Counts inner full-table scans, so a fitting scan that
// is correctly skipped costs nothing.
Future<void> _runIdleCleanupProbe() async {
  final repo = _CountingRepo();
  // ignore: invalid_use_of_visible_for_testing_member, bench needs the test seam
  final manager = EmoteCacheManager.forTesting(
    Config('idle', repo: repo, fileSystem: MemoryCacheSystem(), fileService: _FakeFileService(const {})),
  );
  manager.maxBytes = 64 * 1024 * 1024;
  final wrapper = manager.config.repo as EmoteCacheRepository;
  await wrapper.insert(
    CacheObject(
      'https://example.com/a.png',
      relativePath: 'a.png',
      validTill: DateTime(2030),
      touched: DateTime.now(),
      length: 1000,
    ),
  );
  const calls = 30;
  final before = repo.scans;
  final sw = Stopwatch()..start();
  for (var i = 0; i < calls; i++) {
    await wrapper.getObjectsOverCapacity(20000);
  }
  sw.stop();
  // ignore: avoid_print, bench output is the deliverable
  print(
    'idle: $calls cleanups with no writes -> ${repo.scans - before} inner scans (${sw.elapsedMilliseconds}ms wall, info only)',
  );
}

void main() {
  test('cache churn bench prints compact table, asserts invariants only', () async {
    final bodies = _bodies(math.Random(7));
    final workingSet = bodies.values.fold(0, (a, b) => a + b.sizeBytes);

    final churn = await _runScenario('churn', _capChurnBytes, bodies);
    final control = await _runScenario('control', _capControlBytes, bodies);

    // Structural invariants, not timings: every view resolved, control with
    // room for the whole set never re-downloads, churn trims to the cap.
    for (final r in [churn, control]) {
      expect(r.gets + r.hitReads, _views, reason: '${r.name}: every view serves one file');
    }
    expect(control.thrashUrls, 0, reason: 'control: no eviction, no re-download');
    expect(control.evictions, 0, reason: 'control: cap fits, nothing evicted');
    expect(churn.evictions, greaterThan(0), reason: 'churn: cap below working set evicts');
    expect(churn.ledgerBytes, lessThanOrEqualTo(_capChurnBytes), reason: 'churn: trims hold the cap');

    // ignore: avoid_print, bench output is the deliverable
    print(
      'views=$_views session=${_sessionMin}min urls=$_uniqueUrls zipf=$_zipfS '
      'workingSet=${_mb(workingSet.toDouble())}',
    );
    // ignore: avoid_print, bench output is the deliverable
    print(
      'scenario | cap | GETs/min | written/min | served/min | evict/h | '
      'thrashURLs | thrashShare | metaOps/view | ts/view | flushCommits | orphans | '
      'sweep | trimScans',
    );
    for (final r in [churn, control]) {
      // ignore: avoid_print, bench output is the deliverable
      print(
        '${r.name} | ${_mb(r.capBytes.toDouble())} | ${r.getsPerMin} | ${r.writtenPerMin} | '
        '${r.servedPerMin} | ${r.evictPerHour} | ${r.thrashUrls} | ${r.thrashShare}% | '
        '${r.metaPerView} | ${r.tsPerView} | ${r.flushCommits} (${r.flushRows} rows) | '
        '${r.orphanFiles} (${r.orphanBytes}B) | ${r.swept} (${r.sweepMs}ms, info only) | '
        '${r.trimScans} (${r.trimMs}ms wall, info only)',
      );
    }

    // Ledger vs filesystem reconciliation on the churn run distribution.
    final overhead = churn.fsModelBytes - churn.ledgerBytes;
    // ignore: avoid_print, bench output is the deliverable
    print(
      'ledger=${_mb(churn.ledgerBytes.toDouble())} '
      'fsModel=${_mb(churn.fsModelBytes.toDouble())} '
      'blockOverhead=${_mb(overhead.toDouble())} '
      '(${(100 * overhead / churn.ledgerBytes).toStringAsFixed(1)}%)',
    );
    // Scaled to the reported census: 149.7MB ledger over 2204 files.
    const reportedLedger = 149.7 * 1024 * 1024;
    const reportedFiles = 2204;
    const reportedFs = 158 * 1024 * 1024;
    final avgSize = reportedLedger / reportedFiles;
    final avgWaste = _fsBlock - (avgSize % _fsBlock);
    final predictedFs = reportedLedger + avgWaste * reportedFiles;
    // ignore: avoid_print, bench output is the deliverable
    print(
      'census: avg=${(avgSize / 1024).toStringAsFixed(1)}KB '
      'predictedFs=${(predictedFs / (1024 * 1024)).toStringAsFixed(1)}MB '
      'observedFs=${(reportedFs / (1024 * 1024)).toStringAsFixed(0)}MB '
      'residual=${((reportedFs - predictedFs) / (1024 * 1024)).toStringAsFixed(1)}MB '
      '(db+wal+unknown-length+orphans)',
    );

    await _runDuplicationCensus();

    await _runRestartProbe();

    await _runIdleCleanupProbe();
  });
}
