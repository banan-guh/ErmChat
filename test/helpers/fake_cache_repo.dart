import 'package:flutter_cache_manager/flutter_cache_manager.dart';

/// In-memory [CacheInfoRepository] for cache tests. Seeded entries are
/// directly observable via [keys]. Inserts assign row ids like sqflite, so
/// package deletes (which key off the id) behave like production.
class FakeCacheRepo implements CacheInfoRepository {
  final Map<String, CacheObject> _byKey = {};
  int _nextId = 1;

  /// Full-table reads, so idle-cleanup tests can prove a scan was skipped.
  int scans = 0;

  void seed(List<CacheObject> objects) {
    for (final o in objects) {
      _byKey[o.key] = o;
      if (o.id != null && o.id! >= _nextId) _nextId = o.id! + 1;
    }
  }

  List<String> get keys => _byKey.keys.toList()..sort();

  @override
  Future<bool> exists() async => _byKey.isNotEmpty;

  @override
  Future<bool> open() async => true;

  @override
  Future<dynamic> updateOrInsert(CacheObject cacheObject) async {
    // Mirrors the package routing: new rows insert, existing rows update.
    if (cacheObject.id == null) {
      return insert(cacheObject);
    }
    return update(cacheObject);
  }

  @override
  Future<CacheObject> insert(CacheObject cacheObject, {bool setTouchedToNow = true}) async {
    // Mirrors sqflite stamping so read-bump tests observe real behavior, and
    // assigns a row id so package deletes work like production.
    final stamped = setTouchedToNow ? _touchedNow(cacheObject) : cacheObject;
    final stored = stamped.id == null
        ? CacheObject(
            stamped.url,
            key: stamped.key,
            id: _nextId++,
            relativePath: stamped.relativePath,
            validTill: stamped.validTill,
            eTag: stamped.eTag,
            length: stamped.length,
            touched: stamped.touched,
          )
        : stamped;
    _byKey[stored.key] = stored;
    return stored;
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
    final idSet = ids.toSet();
    final before = _byKey.length;
    _byKey.removeWhere((_, o) => idSet.contains(o.id));
    return before - _byKey.length;
  }

  @override
  Future<int> update(CacheObject cacheObject, {bool setTouchedToNow = true}) async {
    // Mirrors sqflite stamping so read-bump tests observe real behavior.
    final stored = setTouchedToNow ? _touchedNow(cacheObject) : cacheObject;
    _byKey[stored.key] = stored;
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
  Future<List<CacheObject>> getOldObjects(Duration maxAge) async {
    // Mirrors the package age filter so stale-pass tests observe behavior.
    final cutoff = DateTime.now().subtract(maxAge);
    return [
      for (final o in _byKey.values)
        if (o.touched != null && o.touched!.isBefore(cutoff)) o,
    ];
  }

  @override
  Future<bool> close() async => true;

  @override
  Future<void> deleteDataFile() async {}

  static CacheObject _touchedNow(CacheObject o) => CacheObject(
    o.url,
    key: o.key,
    id: o.id,
    relativePath: o.relativePath,
    validTill: o.validTill,
    eTag: o.eTag,
    length: o.length,
    touched: DateTime.now(),
  );
}
