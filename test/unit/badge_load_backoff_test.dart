import 'dart:async';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:ermchat/services/badge_disk_cache.dart';
import 'package:ermchat/widgets/badge_image.dart';
import 'package:fake_async/fake_async.dart';
import 'package:file/file.dart' show File;
import 'package:file/memory.dart' show MemoryFileSystem;
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;

void main() {
  late DateTime t;
  late BadgeLoadBackoff backoff;

  setUp(() {
    t = DateTime(2026, 1, 1);
    backoff = BadgeLoadBackoff();
  });

  test('a permanent failure expires after its long delay', () {
    withClock(Clock(() => t), () {
      backoff.record('gone', permanent: true);
      expect(backoff.isBlocked('gone'), isTrue);
      expect(backoff.isBlocked('other'), isFalse);

      t = t.add(BadgeLoadBackoff.permanentDelay - const Duration(seconds: 1));
      expect(backoff.isBlocked('gone'), isTrue);
      t = t.add(const Duration(seconds: 1));
      expect(backoff.isBlocked('gone'), isFalse);
    });
  });

  test('a transient failure doubles up to the cap', () {
    withClock(Clock(() => t), () {
      backoff.record('flaky', permanent: false);
      t = t.add(BadgeLoadBackoff.transientBase);
      expect(backoff.isBlocked('flaky'), isFalse, reason: 'the first transient failure waits only the base delay');

      backoff.record('flaky', permanent: false);
      t = t.add(BadgeLoadBackoff.transientBase);
      expect(backoff.isBlocked('flaky'), isTrue, reason: 'the second consecutive failure doubles the delay');

      for (var i = 0; i < 10; i++) {
        backoff.record('flaky', permanent: false);
      }
      t = t.add(BadgeLoadBackoff.transientCap);
      expect(backoff.isBlocked('flaky'), isFalse, reason: 'the transient delay never exceeds the cap');
    });
  });

  test('a good load forgets the failure and its strikes', () {
    withClock(Clock(() => t), () {
      backoff.record('url', permanent: true);
      backoff.forget('url');
      expect(backoff.isBlocked('url'), isFalse);

      backoff.record('url', permanent: false);
      t = t.add(BadgeLoadBackoff.transientBase);
      expect(backoff.isBlocked('url'), isFalse, reason: 'the strike count starts over after a good load');
    });
  });

  test('the map keeps the newest records', () {
    withClock(Clock(() => t), () {
      for (var i = 0; i < BadgeLoadBackoff.maxEntries + 5; i++) {
        backoff.record('u$i', permanent: true);
      }
      expect(backoff.isBlocked('u0'), isFalse, reason: 'the oldest records drop once the map is full');
      expect(backoff.isBlocked('u${BadgeLoadBackoff.maxEntries + 4}'), isTrue);
    });
  });

  test('gone URLs and undecodable bytes are permanent', () {
    expect(BadgeLoadBackoff.isPermanent(const HttpExceptionWithStatus(404, '')), isTrue);
    expect(BadgeLoadBackoff.isPermanent(const HttpExceptionWithStatus(410, '')), isTrue);
    expect(BadgeLoadBackoff.isPermanent(const HttpExceptionWithStatus(403, '')), isTrue);
    expect(BadgeLoadBackoff.isPermanent(Exception('Invalid image data')), isTrue);
    expect(BadgeLoadBackoff.isPermanent(const HttpExceptionWithStatus(503, '')), isFalse);
    expect(BadgeLoadBackoff.isPermanent(TimeoutException('slow')), isFalse);
    expect(BadgeLoadBackoff.isPermanent(ClientException('offline')), isFalse);
    expect(BadgeLoadBackoff.isPermanent(SocketException('offline')), isFalse);
    expect(BadgeLoadBackoff.isPermanent(const HandshakeException('bad tls')), isFalse);
  });

  test('badge disk cache is stale-only: same key, no object cap', () {
    // Badge URLs are stable, so staleness evicts and hot badges never churn.
    final manager = BadgeDiskCache.instance;
    expect(identical(BadgeDiskCache.instance, manager), isTrue);
    expect(manager.store.storeKey, 'libCachedImageData', reason: 'existing files stay valid');
  });

  test('a stale badge drains on the next cleanup while fresh ones stay', () {
    // The package schedules cleanup at most 10s after a store read; the
    // 30-day staleness must take the dead badge and leave live ones alone.
    fakeAsync((async) {
      final files = MemoryFileSystem();
      final repo = _MemRepo();
      final manager = CacheManager(
        Config(
          'test-badges',
          stalePeriod: BadgeDiskCache.stalePeriod,
          maxNrOfCacheObjects: BadgeDiskCache.maxNrOfCacheObjects,
          repo: repo,
          fileSystem: _MemFs(files),
        ),
      );
      File seed(String name, DateTime touched) {
        final file = files.file('/$name')..createSync(recursive: true);
        file.writeAsBytesSync([1, 2, 3]);
        repo.put(
          CacheObject(
            'https://badges.test/$name',
            key: 'https://badges.test/$name',
            relativePath: name,
            validTill: DateTime.now().add(const Duration(days: 365)),
            touched: touched,
          ),
        );
        return file;
      }

      final now = DateTime.now();
      final staleFile = seed('dead.png', now.subtract(const Duration(days: 31)));
      seed('hot.png', now);
      // A store read schedules the cleanup; elapsing past the interval runs it.
      manager.store.getFile('https://badges.test/hot.png');
      async.elapse(const Duration(seconds: 11));
      async.flushMicrotasks();
      expect(repo.has('https://badges.test/dead.png'), isFalse, reason: '30-day staleness evicts');
      expect(staleFile.existsSync(), isFalse);
      expect(repo.has('https://badges.test/hot.png'), isTrue, reason: 'live badges stay');
    });
  });
}

/// In-memory repo with faithful eviction queries: oldest-touched over
/// capacity, touched-before-maxAge stale.
class _MemRepo implements CacheInfoRepository {
  final Map<String, CacheObject> _byKey = {};
  int _nextId = 1;

  void put(CacheObject o) {
    final withId = o.id == null ? o.copyWith(id: _nextId++) : o;
    _byKey[withId.key] = withId;
  }

  bool has(String key) => _byKey.containsKey(key);

  int get count => _byKey.length;

  @override
  Future<bool> exists() async => true;

  @override
  Future<bool> open() async => true;

  @override
  Future<dynamic> updateOrInsert(CacheObject o) async {
    if (o.id == null) {
      return insert(o);
    }
    return update(o);
  }

  @override
  Future<CacheObject> insert(CacheObject o, {bool setTouchedToNow = true}) async {
    final withId = o.id == null ? o.copyWith(id: _nextId++) : o;
    _byKey[withId.key] = withId;
    return withId;
  }

  @override
  Future<CacheObject?> get(String key) async => _byKey[key];

  @override
  Future<int> delete(int id) async {
    final before = _byKey.length;
    _byKey.removeWhere((_, o) => o.id == id);
    return before - _byKey.length;
  }

  @override
  Future<int> deleteAll(Iterable<int> ids) async {
    final set = ids.toSet();
    final before = _byKey.length;
    _byKey.removeWhere((_, o) => set.contains(o.id));
    return before - _byKey.length;
  }

  @override
  Future<int> update(CacheObject o, {bool setTouchedToNow = true}) async {
    _byKey[o.key] = o;
    return 1;
  }

  @override
  Future<List<CacheObject>> getAllObjects() async => _byKey.values.toList();

  @override
  Future<List<CacheObject>> getObjectsOverCapacity(int capacity) async {
    final sorted = _byKey.values.toList()..sort((a, b) => a.touched!.compareTo(b.touched!));
    return sorted.length <= capacity ? [] : sorted.sublist(0, sorted.length - capacity);
  }

  @override
  Future<List<CacheObject>> getOldObjects(Duration maxAge) async {
    final oldest = DateTime.now().subtract(maxAge);
    return _byKey.values.where((o) => o.touched!.isBefore(oldest)).toList();
  }

  @override
  Future<bool> close() async => true;

  @override
  Future<void> deleteDataFile() async {}
}

class _MemFs implements FileSystem {
  _MemFs(this.files);

  final MemoryFileSystem files;

  @override
  Future<File> createFile(String name) async => files.file('/$name');
}
