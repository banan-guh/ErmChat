// SQLite cost benchmark for the history archive.
//
// Run: flutter test -r expanded tool/archive_sqlite_bench.dart
//
// Seeded synthetic chat (no network, no fixtures) through the real
// ArchiveStore on sqflite_common_ffi. A fake clock stands in for wall time,
// so nothing waits and every run replays the same data. Prints ms per
// operation and total DB bytes: per-message cost (encode, seal/append),
// user-visible read cost (newest/near/around/search/threads/minutes) and
// one-off cost (open, backfill, upkeep steps).
//
// Method: one busy channel of 1000 full blocks (256 rows each, ~14 days),
// one old channel past retention (for prune), one quiet channel of small
// blocks (for compact). Reads run warmed up, 5 reps, mean reported.
// Query plans come from EXPLAIN QUERY PLAN for the hot SELECTs.
@Timeout(Duration(minutes: 15))
library;

import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:math';

import 'package:ermchat/archive/archive_block.dart';
import 'package:ermchat/archive/archive_row.dart';
import 'package:ermchat/archive/archive_users.dart';
import 'package:ermchat/archive/archive_words.dart';
import 'package:ermchat/archive/set_log.dart';
import 'package:ermchat/services/archive_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _busy = 'busy';
const _old = 'oldchan';
const _quiet = 'quiet';
const _blocks = 1000;
const _perBlock = 256;

final _t0 = DateTime.utc(2026, 9, 1).millisecondsSinceEpoch;

const _words = [
  'lol',
  'true',
  'KEKW',
  'that',
  'was',
  'insane',
  'no',
  'way',
  'chat',
  'gg',
  'the',
  'play',
  'W',
  'L',
  'omg',
  'bro',
  'what',
  'is',
  'this',
  'actually',
  'clip',
  'it',
  'nice',
  'LETSGO',
  'hello',
  'from',
  'again',
  'so',
  'good',
  'wait',
  'really',
  'monkaS',
  'pog',
  'sadge',
  'copium',
  'yes',
  'zebra',
];

String _text(Random r) {
  final n = 1 + r.nextInt(r.nextInt(10) == 0 ? 25 : 8);
  return List.generate(n, (_) => _words[r.nextInt(_words.length - 1)]).join(' ');
}

class _Bench {
  _Bench(this.dir, this.clock);

  final Directory dir;
  DateTime clock;
  late ArchiveStore store;
  late String path;
  int rows = 0;

  /// Mean ms of [reps] runs of [body] after one warmup.
  static Future<double> mean(Future<void> Function() body, [int reps = 5]) async {
    await body();
    final sw = Stopwatch()..start();
    for (var i = 0; i < reps; i++) {
      await body();
    }
    sw.stop();
    return sw.elapsedMicroseconds / reps / 1000;
  }

  Future<int> dbBytes() async {
    var n = 0;
    await for (final e in dir.list()) {
      if (e is File && e.path.startsWith(path)) n += await e.length();
    }
    return n;
  }

  void report(String op, double ms, [String extra = '']) {
    // ignore: avoid_print
    print('bench $op ${ms.toStringAsFixed(ms < 10 ? 2 : 1)}ms $extra'.trimRight());
  }

  Future<void> plans() async {
    final raw = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      Future<void> one(String name, String sql, List<Object?> args) async {
        final r = await raw.rawQuery('EXPLAIN QUERY PLAN $sql', args);
        // ignore: avoid_print
        print('bench plan $name: ${[for (final row in r) row.values.join(' | ')].join(' ; ')}');
      }

      const cols = 'id, start_ts, end_ts, count, data';
      await one(
        'newestBlocks',
        'SELECT id, count FROM blocks WHERE channel = ? ORDER BY start_ts DESC, id DESC LIMIT 200',
        [_busy],
      );
      await one(
        'blocksAround.anchor',
        'SELECT $cols FROM blocks WHERE channel = ? AND start_ts <= ? ORDER BY start_ts DESC, id DESC LIMIT 1',
        [_busy, _t0],
      );
      await one(
        'blocksNear.span',
        'SELECT $cols FROM blocks WHERE channel = ? AND start_ts >= ? AND start_ts <= ? AND end_ts >= ?',
        [_busy, 0, 1, 1],
      );
      await one(
        'blocksNear.side',
        'SELECT id, start_ts, end_ts FROM blocks WHERE channel = ? AND end_ts < ? ORDER BY end_ts DESC, id DESC LIMIT 9',
        [_busy, _t0],
      );
      await one(
        'moderation',
        'SELECT login, from_ts, to_ts, at_ts FROM moderation WHERE channel = ? AND to_ts >= ? AND from_ts <= ?',
        [_busy, 0, 1],
      );
      await one(
        'minuteCounts',
        'SELECT minute / 60 * 60 AS minute, SUM(count) AS count FROM minute_counts WHERE channel = ? AND minute >= ? AND minute <= ? GROUP BY minute / 60 ORDER BY minute',
        [_busy, 0, 1],
      );
      await one(
        'recentThreads',
        'SELECT g.root AS root, g.last AS last, g.replies AS replies, r.root_uuid AS uuid, r.author AS author, r.preview AS preview FROM (SELECT t.thread_root AS root, MAX(t.ts) AS last, SUM(t.count) AS replies FROM thread_refs t WHERE t.channel = ? AND t.ts >= ? GROUP BY t.thread_root HAVING SUM(t.count) > 2 ORDER BY replies DESC, last DESC LIMIT 50) g LEFT JOIN thread_roots r ON r.id = g.root AND r.channel = ?',
        [_busy, 0, _busy],
      );
      await one(
        'searchCandidates',
        'SELECT channel, id, start_ts, end_ts, words, senders FROM blocks WHERE channel IN (?)',
        [_busy],
      );
      await one('spanMax', 'SELECT MAX(end_ts - start_ts) AS span FROM blocks WHERE channel = ?', [_busy]);
    } finally {
      await raw.close();
    }
  }
}

List<ArchiveRow> _makeRows(Random r, List<int> states, List<String> ids, int t, int n, int Function() clock) {
  final rows = <ArchiveRow>[];
  for (var i = 0; i < n; i++) {
    t += 3000 + r.nextInt(6000);
    final id = 'm-${clock()}-${rows.length}-$i-${r.nextInt(1 << 30)}';
    final reply = ids.isNotEmpty && r.nextInt(12) == 0;
    final parent = reply ? ids[r.nextInt(ids.length)] : null;
    ids.add(id);
    rows.add(
      ArchiveRow(
        timestampMs: t,
        text: _text(r),
        user: states[(pow(r.nextDouble(), 3) * states.length).floor()],
        messageId: id,
        replyParentId: parent,
        threadRootId: parent,
        replyToUser: reply ? 'user${r.nextInt(30)}' : null,
      ),
    );
  }
  return rows;
}

Future<void> _sealBlock(_Bench b, Random r, String channel, List<int> states, List<String> ids, int t, int n) async {
  final rows = _makeRows(r, states, ids, t, n, () => ids.length);
  final tables = await b.store.tables(channel);
  var start = rows.first.timestampMs;
  var end = start;
  final minutes = <int, int>{};
  final words = <String>{};
  final senders = <int>{};
  final blockStates = <int>{};
  for (final row in rows) {
    if (row.timestampMs < start) start = row.timestampMs;
    if (row.timestampMs > end) end = row.timestampMs;
    minutes.update(row.timestampMs ~/ 60000, (c) => c + 1, ifAbsent: () => 1);
    words.addAll(searchWords(row.text));
    blockStates.add(row.user);
    final s = tables.states[row.user];
    if (s != null) senders.add(s.who);
  }
  final refsByRoot = replyRoots(rows);
  final byMessage = <String, int>{};
  for (var i = 0; i < rows.length; i++) {
    final id = rows[i].messageId;
    if (id != null) byMessage[id] = i;
  }
  final sw = Stopwatch()..start();
  final data = ArchiveBlock.encode(rows);
  final encUs = sw.elapsedMicroseconds;
  sw
    ..reset()
    ..start();
  await b.store.appendBlock(
    channel: channel,
    startTs: start,
    endTs: end,
    count: rows.length,
    data: data,
    minutes: minutes,
    refs: refsByRoot,
    refRows: {
      for (final root in refsByRoot.keys)
        if (byMessage[root] != null) root: byMessage[root]!,
    },
    words: words,
    senders: senders,
    states: blockStates,
  );
  final appUs = sw.elapsedMicroseconds;
  b.rows += rows.length;
  _encUs += encUs;
  _appUs += appUs;
}

int _encUs = 0;
int _appUs = 0;
int _seals = 0;

void main() {
  sqfliteFfiInit();
  final r = Random(7);
  final dir = Directory.systemTemp.createTempSync('archive_sqlite_bench_');
  final clock = DateTime.fromMillisecondsSinceEpoch(_t0, isUtc: true);
  final b = _Bench(dir, clock);
  b.path = '${dir.path}/bench.db';
  var now = clock;
  final states = <int>[];
  final ids = <String>[];
  var t = _t0;

  test('bench fill: open + seal weeks of a busy channel', () async {
    final sw = Stopwatch()..start();
    b.store = await ArchiveStore.open(b.path, factory: databaseFactoryFfi, now: () => now);
    b.report('open.empty', sw.elapsedMicroseconds / 1000);
    sw
      ..reset()
      ..start();
    final tables = await b.store.tables(_busy);
    for (var i = 0; i < 2000; i++) {
      final who = tables.internWho(
        Who(userId: '${10000000 + i}', login: 'user$i', displayName: i % 3 == 0 ? 'User$i' : null),
      );
      final look = tables.internLook(
        Look(color: const ['#FF0000', '#00FF7F', '#1E90FF'][i % 3], badges: i % 5 == 0 ? 'subscriber/12' : ''),
      );
      states.add(tables.internState(who, look));
    }
    b.report('intern.2000users', sw.elapsedMicroseconds / 1000);

    sw
      ..reset()
      ..start();
    for (var blk = 0; blk < _blocks; blk++) {
      await _sealBlock(b, r, _busy, states, ids, t, _perBlock);
      t += _perBlock * 4500 + r.nextInt(60000);
      _seals++;
    }
    final fillMs = sw.elapsedMicroseconds / 1000;
    b.report('fill.1000blocks.256krows.total', fillMs, 'rows=${b.rows}');
    b.report('encode.perBlock', _encUs / _seals / 1000);
    b.report('append.perBlock', _appUs / _seals / 1000);
    b.report('seal.perRow.us', fillMs * 1000 / b.rows);

    // Quiet channel of small blocks for compact; old channel past retention for prune.
    final q = await b.store.tables(_quiet);
    final qs = [q.internState(q.internWho(Who(userId: '1', login: 'q')), q.internLook(const Look()))];
    final qids = <String>[];
    for (var blk = 0; blk < 60; blk++) {
      await _sealBlock(b, r, _quiet, qs, qids, _t0 + blk * 60000, 20);
    }
    final o = await b.store.tables(_old);
    final os = [o.internState(o.internWho(Who(userId: '2', login: 'o')), o.internLook(const Look()))];
    final oids = <String>[];
    for (var blk = 0; blk < 100; blk++) {
      await _sealBlock(b, r, _old, os, oids, _t0 - 45 * 86400000 + blk * 3600000, 256);
    }
    // Moderation, streams, observations, edits fixtures on the busy channel.
    for (var i = 0; i < 200; i++) {
      final at = _t0 + i * 3600000;
      await b.store.addModeration(_busy, i % 2 == 0 ? 'user${i % 30}' : null, at, at + 600000, atTs: at + 1000);
    }
    for (var i = 0; i < 20; i++) {
      final s = _t0 + i * 86400000 ~/ 2;
      await b.store.putStream(channel: _busy, id: 's$i', startedTs: s);
      await b.store.endStream('s$i', s + 3600000);
    }
    for (var i = 0; i < 50; i++) {
      await b.store.addObservation(
        'emote',
        '',
        '7tv',
        SetObservation(
          atMs: _t0 + i * 3600000,
          seenMs: _t0 + i * 3600000,
          full: i == 0,
          added: {'e$i': '{"code":"e$i"}'},
          removed: const [],
          hash: 'h$i',
        ),
      );
    }
    b.report('db.bytes.afterFill', 0, '${await b.dbBytes()}');
    await b.plans();
  });

  test('bench reads', () async {
    final mid = _t0 + 7 * 86400000;
    final heads = await b.store.newestBlocks(_busy, 200);
    final someKey = heads.first.key;
    b.report('newestBlocks.200rows', await _Bench.mean(() => b.store.newestBlocks(_busy, 200).then((_) {})));
    b.report('blockAt', await _Bench.mean(() => b.store.blockAt(_busy, someKey).then((_) {})));
    b.report(
      'blocksByKey.8',
      await _Bench.mean(
        () => b.store.blocksByKey([for (var i = 0; i < 8; i++) heads[i % heads.length].key]).then((_) {}),
      ),
    );
    b.report('blocksAround.1+1', await _Bench.mean(() => b.store.blocksAround(_busy, mid, 1, 1).then((_) {})));
    var first = true;
    b.report(
      'blocksNear.coldSpan',
      await _Bench.mean(() async {
        if (!first) {
          // Evict the cached span by reopening? Span caches per store; the
          // first rep carries the MAX(end-start) scan, the rest are warm.
        }
        await b.store.blocksNear(_busy, mid, 1, 1);
        first = false;
      }, 1),
    );
    b.report('blocksNear.warm', await _Bench.mean(() => b.store.blocksNear(_busy, mid, 1, 1).then((_) {})));
    final common = await b.store.wordIds(['lol']);
    final rare = await b.store.wordIds(['zebra']);
    b.report('wordIds.common', await _Bench.mean(() => b.store.wordIds(['lol']).then((_) {})));
    b.report(
      'searchBlocks.common',
      await _Bench.mean(() => b.store.searchBlocks([_busy], words: [common]).then((_) {})),
    );
    b.report('searchBlocks.rare', await _Bench.mean(() => b.store.searchBlocks([_busy], words: [rare]).then((_) {})));
    b.report(
      'minuteCounts.14d.perHour',
      await _Bench.mean(
        () => b.store.minuteCounts(_busy, _t0 ~/ 60000, (_t0 + 14 * 86400000) ~/ 60000, per: 60).then((_) {}),
      ),
    );
    b.report(
      'recentThreads',
      await _Bench.mean(
        () => b.store.recentThreads(_busy, DateTime.fromMillisecondsSinceEpoch(_t0, isUtc: true)).then((_) {}),
      ),
    );
    final recent = await b.store.recentThreads(_busy, DateTime.fromMillisecondsSinceEpoch(_t0, isUtc: true));
    if (recent.isNotEmpty) {
      final root = recent.first.rootId;
      b.report('threadBlocks', await _Bench.mean(() => b.store.threadBlocks(_busy, root).then((_) {})));
    }
    b.report(
      'moderation.dirty',
      await _Bench.mean(() => b.store.moderation(_busy, mid - 3600000, mid + 3600000).then((_) {})),
    );
    b.report(
      'moderation.clean',
      await _Bench.mean(() => b.store.moderation(_quiet, mid - 3600000, mid + 3600000).then((_) {})),
    );
    b.report('edits.empty', await _Bench.mean(() => b.store.edits(_busy).then((_) {})));
    b.report('observations.read', await _Bench.mean(() => b.store.observations('emote', '', '7tv').then((_) {})));
    b.report(
      'observationsFor.8sets',
      await _Bench.mean(
        () => b.store
            .observationsFor([for (var i = 0; i < 8; i++) (kind: 'emote', scope: '', source: 's$i')])
            .then((_) {}),
      ),
    );
    b.report('streams', await _Bench.mean(() => b.store.streams(_busy, _t0).then((_) {})));
    b.report('channels', await _Bench.mean(() => b.store.channels().then((_) {})));
    final sampleStates = [for (var i = 0; i < 256; i++) states[i * 7 % states.length]];
    b.report('tablesFor.256states', await _Bench.mean(() => b.store.tablesFor(_busy, sampleStates).then((_) {}), 3));
  });

  Future<void> threadBytes(String tag, String path) async {
    final raw = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      Future<(int, int)> stat(String sql) async {
        final r = await raw.rawQuery(sql);
        return (r.first['n'] as int, (r.first['payload'] as num).toInt());
      }

      final refs = await stat('SELECT COUNT(*) AS n, 0 AS payload FROM thread_refs');
      final roots = await stat(
        'SELECT COUNT(*) AS n, COALESCE(SUM(LENGTH(root_uuid) + LENGTH(author) + LENGTH(preview)), 0) AS payload '
        'FROM thread_roots',
      );
      final rids = await stat('SELECT COUNT(*) AS n, 0 AS payload FROM ref_ids');
      final blocks = await stat('SELECT COUNT(*) AS n, 0 AS payload FROM blocks');
      // ignore: avoid_print
      print(
        'bench threadTables.$tag refs=${refs.$1}/${refs.$2}B roots=${roots.$1}/${roots.$2}B '
        'refids=${rids.$1}/${rids.$2}B blocks=${blocks.$1}',
      );
    } finally {
      await raw.close();
    }
  }

  test('bench thread window: 24h vs 30d thread retention', () async {
    await threadBytes('full', b.path);
    b.report(
      'recentThreads.full',
      await _Bench.mean(
        () => b.store.recentThreads(_busy, DateTime.fromMillisecondsSinceEpoch(_t0, isUtc: true)).then((_) {}),
      ),
    );
    // Snapshot the fixture: the prune below is destructive, and maintenance
    // must see the same fixture as a run without this test.
    await b.store.close();
    final copy = '${dir.path}/window.db';
    for (final suffix in ['', '-wal', '-shm']) {
      final f = File('${b.path}$suffix');
      if (await f.exists()) await f.copy('$copy$suffix');
    }
    b.store = await ArchiveStore.open(b.path, factory: databaseFactoryFfi, now: () => now);
    final ws = await ArchiveStore.open(copy, factory: databaseFactoryFfi, now: () => now);
    final at35 = DateTime.fromMillisecondsSinceEpoch(_t0 + 35 * 86400000, isUtc: true);
    var sw = Stopwatch()..start();
    final deleted = await ws.prune(at35);
    b.report('prune.35dWindow', sw.elapsedMicroseconds / 1000, 'deleted=$deleted');
    await threadBytes('pruned', copy);
    b.report(
      'recentThreads.pruned',
      await _Bench.mean(
        () => ws.recentThreads(_busy, DateTime.fromMillisecondsSinceEpoch(_t0, isUtc: true)).then((_) {}),
      ),
    );
    // Fresh threads at prune time list and open identically under either rule.
    final w = _Bench(dir, clock);
    w.path = copy;
    w.store = ws;
    final wtables = await ws.tables('freshchan');
    final wst = <int>[];
    for (var i = 0; i < 20; i++) {
      wst.add(
        wtables.internState(wtables.internWho(Who(userId: '9$i', login: 'fresh$i')), wtables.internLook(const Look())),
      );
    }
    final wids = <String>[];
    final wr = Random(99);
    var wt = _t0 + 35 * 86400000;
    for (var blk = 0; blk < 2; blk++) {
      await _sealBlock(w, wr, 'freshchan', wst, wids, wt, _perBlock);
      wt += _perBlock * 4500 + wr.nextInt(60000);
    }
    final fresh = await ws.recentThreads('freshchan', DateTime.fromMillisecondsSinceEpoch(_t0, isUtc: true));
    b.report(
      'recentThreads.fresh',
      0,
      'threads=${fresh.length} replies=${fresh.fold<int>(0, (n, r) => n + r.replies)}',
    );
    if (fresh.isNotEmpty) {
      b.report(
        'threadBlocks.fresh',
        await _Bench.mean(() => ws.threadBlocks('freshchan', fresh.first.rootId).then((_) {})),
      );
    }
    await ws.close();
  });

  test('bench migrate v16: integer rekey cost', () async {
    // A mixed-age archive: old blocks the migration skips plus recent ones
    // it reindexes. Sealed on v17, then rolled back to v16 shapes the way an
    // older build left them.
    final mb = _Bench(dir, clock);
    mb.path = '${dir.path}/migrate.db';
    mb.store = await ArchiveStore.open(mb.path, factory: databaseFactoryFfi, now: () => now);
    final mr = Random(1234);
    final mtables = await mb.store.tables(_busy);
    final mst = <int>[];
    for (var i = 0; i < 200; i++) {
      mst.add(
        mtables.internState(mtables.internWho(Who(userId: 'm$i', login: 'm$i')), mtables.internLook(const Look())),
      );
    }
    final mids = <String>[];
    var mt = _t0 - 45 * 86400000;
    for (var blk = 0; blk < 150; blk++) {
      await _sealBlock(mb, mr, _busy, mst, mids, mt, 64);
      mt += 64 * 4500 + mr.nextInt(60000);
    }
    final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    mt = nowMs - 2 * 3600000;
    for (var blk = 0; blk < 70; blk++) {
      await _sealBlock(mb, mr, _busy, mst, mids, mt, _perBlock);
      mt += _perBlock * 4500 + mr.nextInt(60000);
    }
    await mb.store.close();
    // Roll the thread tables back to v16 shapes with v16 content.
    final raw = await databaseFactoryFfi.openDatabase(mb.path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      final blocks = await raw.rawQuery('SELECT id, channel, data FROM blocks ORDER BY id');
      await raw.execute('DROP TABLE thread_refs');
      await raw.execute('DROP TABLE thread_roots');
      await raw.execute('DROP TABLE ref_ids');
      await raw.execute(
        'CREATE TABLE thread_refs(channel TEXT NOT NULL, root_id TEXT NOT NULL, block_id INTEGER NOT NULL, '
        'ts INTEGER NOT NULL, count INTEGER NOT NULL, PRIMARY KEY(channel, root_id, block_id)) WITHOUT ROWID',
      );
      await raw.execute(
        'CREATE TABLE thread_roots(channel TEXT NOT NULL, root_id TEXT NOT NULL, author TEXT NOT NULL, '
        'preview TEXT NOT NULL, PRIMARY KEY(channel, root_id)) WITHOUT ROWID',
      );
      await raw.execute(
        'CREATE TABLE ref_ids(channel TEXT NOT NULL, message_id TEXT NOT NULL, ts INTEGER NOT NULL DEFAULT 0, '
        'PRIMARY KEY(channel, message_id)) WITHOUT ROWID',
      );
      final seen = <String>{};
      final maxTs = <String, int>{};
      for (final b in blocks) {
        for (final MapEntry(key: uuid, value: r) in replyRoots(ArchiveBlock.decode(b['data']! as Uint8List)).entries) {
          if ((r.author.isNotEmpty || r.preview.isNotEmpty) && seen.add('${b['channel']}$uuid')) {
            await raw.rawInsert('INSERT INTO thread_roots(channel, root_id, author, preview) VALUES(?, ?, ?, ?)', [
              b['channel'],
              uuid,
              r.author,
              r.preview,
            ]);
          }
          await raw.rawInsert('INSERT INTO thread_refs(channel, root_id, block_id, ts, count) VALUES(?, ?, ?, ?, ?)', [
            b['channel'],
            uuid,
            b['id'],
            r.ts,
            r.count,
          ]);
          final held = maxTs[uuid];
          if (held == null || r.ts > held) maxTs[uuid] = r.ts;
        }
      }
      for (final MapEntry(key: uuid, value: ts) in maxTs.entries) {
        await raw.rawInsert('INSERT INTO ref_ids(channel, message_id, ts) VALUES(?, ?, ?)', [_busy, uuid, ts]);
      }
      await raw.execute("DELETE FROM meta WHERE key = 'indexed_version'");
      await raw.rawInsert("INSERT OR REPLACE INTO meta(key, value) VALUES('last_prune', ?)", [
        '${DateTime.now().toUtc().millisecondsSinceEpoch}',
      ]);
      await raw.execute('PRAGMA user_version = 16');
    } finally {
      await raw.close();
    }
    final sw = Stopwatch()..start();
    mb.store = await ArchiveStore.open(mb.path, factory: databaseFactoryFfi, now: DateTime.now);
    final openMs = sw.elapsedMicroseconds / 1000;
    final check = await databaseFactoryFfi.openDatabase(mb.path, options: OpenDatabaseOptions(singleInstance: false));
    final version = (await check.rawQuery('PRAGMA user_version')).first.values.first;
    final migrated = await check.rawQuery(
      "SELECT COUNT(*) AS n FROM thread_refs UNION ALL SELECT COUNT(*) FROM ref_ids",
    );
    await check.close();
    b.report('sizes.migrationUpgrade.220', openMs, '.refs=${migrated.map((r) => r['n']).join('+')} version=$version');
    // A recent thread resolves identically after the rekey.
    final roots = await mb.store.recentThreads(_busy, DateTime.now().toUtc().subtract(const Duration(hours: 12)));
    b.report('migrate.recentThreads', 0, 'threads=${roots.length}');
    await mb.store.close();
  });

  test('bench diagnose: component splits, no store changes', () async {
    final raw = await databaseFactoryFfi.openDatabase(b.path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      // A. thread_refs lookup by block_id: 50 single probes vs one IN list.
      // Same search a DELETE would do, without deleting.
      final refIds = [
        for (final r in await raw.rawQuery('SELECT id FROM blocks WHERE channel = ? LIMIT 50', [_busy]))
          r['id']! as int,
      ];
      b.report(
        'diag.refByBlock.50x1',
        await _Bench.mean(() async {
          for (final id in refIds) {
            await raw.rawQuery('SELECT COUNT(*) AS n FROM thread_refs WHERE block_id = ?', [id]);
          }
        }, 3),
      );
      b.report(
        'diag.refByBlock.1x50',
        await _Bench.mean(
          () => raw
              .rawQuery('SELECT COUNT(*) AS n FROM thread_refs WHERE block_id IN (${refIds.join(',')})')
              .then((_) {}),
          3,
        ),
      );
      final qp = await raw.rawQuery('EXPLAIN QUERY PLAN SELECT COUNT(*) FROM thread_refs WHERE block_id = ?', [
        refIds.first,
      ]);
      // ignore: avoid_print
      print('bench plan refByBlock: ${[for (final row in qp) row.values.join(' | ')].join(' ; ')}');

      // B. recentThreads shape: the aggregate alone vs with previews.
      final since = _t0;
      b.report(
        'diag.recentThreads.agg',
        await _Bench.mean(
          () => raw
              .rawQuery(
                'SELECT t.thread_root AS root, MAX(t.ts) AS last, SUM(t.count) AS replies FROM thread_refs t WHERE t.channel = ? AND t.ts >= ? GROUP BY t.thread_root HAVING SUM(t.count) > 2 ORDER BY replies DESC, last DESC LIMIT 50',
                [_busy, since],
              )
              .then((_) {}),
          3,
        ),
      );
      b.report(
        'diag.recentThreads.split',
        await _Bench.mean(
          () => raw
              .rawQuery(
                'SELECT g.root AS root, g.last AS last, g.replies AS replies, r.root_uuid AS uuid, r.author AS author, r.preview AS preview FROM (SELECT t.thread_root AS root, MAX(t.ts) AS last, SUM(t.count) AS replies FROM thread_refs t WHERE t.channel = ? AND t.ts >= ? GROUP BY t.thread_root HAVING SUM(t.count) > 2 ORDER BY replies DESC, last DESC LIMIT 50) g LEFT JOIN thread_roots r ON r.id = g.root AND r.channel = ?',
                [_busy, since, _busy],
              )
              .then((_) {}),
          3,
        ),
      );

      // C. searchBlocks fetch: full lists vs words-only vs no lists.
      b.report(
        'diag.searchFetch.full',
        await _Bench.mean(
          () => raw
              .rawQuery('SELECT channel, id, start_ts, end_ts, words, senders FROM blocks WHERE channel IN (?)', [
                _busy,
              ])
              .then((_) {}),
          3,
        ),
      );
      b.report(
        'diag.searchFetch.wordsOnly',
        await _Bench.mean(
          () => raw
              .rawQuery('SELECT channel, id, start_ts, end_ts, words FROM blocks WHERE channel IN (?)', [_busy])
              .then((_) {}),
          3,
        ),
      );
      b.report(
        'diag.searchFetch.noLists',
        await _Bench.mean(
          () => raw
              .rawQuery('SELECT channel, id, start_ts, end_ts FROM blocks WHERE channel IN (?)', [_busy])
              .then((_) {}),
          3,
        ),
      );
    } finally {
      await raw.close();
    }

    // D. append statement matrix on scratch channels: what minutes and refs cost.
    Future<double> sealVaries(String channel, bool minutes, bool refs) async {
      final t = await b.store.tables(channel);
      final st = t.internState(t.internWho(Who(userId: '9', login: 'w')), t.internLook(const Look()));
      final rows = _makeRows(Random(11), [st], [], _t0, _perBlock, () => 0);
      final mm = <int, int>{};
      for (final row in rows) {
        mm.update(row.timestampMs ~/ 60000, (c) => c + 1, ifAbsent: () => 1);
      }
      final data = ArchiveBlock.encode(rows);
      var n = 0;
      await _Bench.mean(() async {
        n++;
        await b.store.appendBlock(
          channel: channel,
          startTs: rows.first.timestampMs + n * 600000,
          endTs: rows.last.timestampMs + n * 600000,
          count: rows.length,
          data: data,
          minutes: minutes ? mm : const {},
          refs: refs ? replyRoots(rows) : const {},
          words: {for (final row in rows) ...searchWords(row.text)},
          senders: const {},
          states: {st},
        );
      }, 5);
      return 0;
    }

    for (final c in ['w0', 'w1', 'w2', 'w3']) {
      await b.store.tables(c);
    }
    var sw = Stopwatch()..start();
    await sealVaries('w0', true, true);
    b.report('diag.append.minutes+refs', sw.elapsedMicroseconds / 1000 / 5);
    sw
      ..reset()
      ..start();
    await sealVaries('w1', false, true);
    b.report('diag.append.refsOnly', sw.elapsedMicroseconds / 1000 / 5);
    sw
      ..reset()
      ..start();
    await sealVaries('w2', true, false);
    b.report('diag.append.minutesOnly', sw.elapsedMicroseconds / 1000 / 5);
    sw
      ..reset()
      ..start();
    await sealVaries('w3', false, false);
    b.report('diag.append.neither', sw.elapsedMicroseconds / 1000 / 5);

    // E. index tradeoff, measured on the bench DB: seal cost with and without
    // a thread_refs(block_id) index, and the single-block DELETE it speeds.
    final side = await databaseFactoryFfi.openDatabase(b.path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      sw
        ..reset()
        ..start();
      await sealVaries('w0', true, true);
      b.report('diag.append.noIndex', sw.elapsedMicroseconds / 1000 / 5);
      await side.execute('CREATE INDEX bench_ref_by_block ON thread_refs(block_id)');
      sw
        ..reset()
        ..start();
      await sealVaries('w0', true, true);
      b.report('diag.append.withBlockIndex', sw.elapsedMicroseconds / 1000 / 5);
      final someId = (await side.rawQuery('SELECT id FROM blocks WHERE channel = ? LIMIT 1', [_busy])).first['id'];
      b.report(
        'diag.deleteRefs.withIndex',
        await _Bench.mean(
          () => side.rawDelete('DELETE FROM thread_refs WHERE block_id = ? AND 1 = 0', [someId]).then((_) {}),
          3,
        ),
      );
      await side.execute('DROP INDEX bench_ref_by_block');
      b.report(
        'diag.deleteRefs.noIndex',
        await _Bench.mean(
          () => side.rawDelete('DELETE FROM thread_refs WHERE block_id = ? AND 1 = 0', [someId]).then((_) {}),
          3,
        ),
      );
    } finally {
      await side.close();
    }
  });

  Future<List<({Set<String> words, Set<int> states, Set<int> all})>> runBlockWords(List<Uint8List> d) =>
      Isolate.run(() => blockWords(d));

  Future<List<Map<String, ThreadRootRef>>> runBlockThreadRefs(List<Uint8List> d) =>
      Isolate.run(() => [for (final b in d) blockThreadRefs(b)]);

  Future<List<Uint8List?>> runStripBlocks(List<Uint8List> d) =>
      Isolate.run(() => stripBlocks(d, [for (var i = 0; i < d.length; i++) const <int>{}], const {}));

  Future<
    List<
      ({
        Uint8List? data,
        Set<String> applied,
        Map<int, int> removedMinutes,
        List<int> removedIdx,
        Map<String, ThreadRootRef> refs,
      })
    >
  >
  runBakeBlocks(List<Uint8List> d) =>
      Isolate.run(() => bakeBlocks(d, {for (var i = 0; i < 10; i++) 'nope-$i': ArchiveEdit.remove}));

  Future<Map<String, int>> ensureRoots(dynamic db, String channel, Iterable<String> uuids) async {
    final distinct = uuids.toSet().toList();
    for (final uuid in distinct) {
      await db.rawInsert('INSERT OR IGNORE INTO thread_roots(channel, root_uuid, author, preview) VALUES(?, ?, ?, ?)', [
        channel,
        uuid,
        '',
        '',
      ]);
    }
    final out = <String, int>{};
    for (var i = 0; i < distinct.length; i += 500) {
      final part = distinct.sublist(i, i + 500 > distinct.length ? distinct.length : i + 500);
      for (final r in await db.rawQuery(
        'SELECT id, root_uuid FROM thread_roots WHERE channel = ? AND root_uuid IN (${List.filled(part.length, '?').join(', ')})',
        [channel, ...part],
      )) {
        out[r['root_uuid']! as String] = r['id']! as int;
      }
    }
    return out;
  }

  test('bench diagnose2: isolate compute vs SQL share', () async {
    final raw = await databaseFactoryFfi.openDatabase(b.path, options: OpenDatabaseOptions(singleInstance: false));
    late List<Uint8List> datas50;
    late List<Uint8List> datas64;
    try {
      datas50 = [
        for (final r in await raw.rawQuery('SELECT data FROM blocks WHERE channel = ? LIMIT 50', [_busy]))
          r['data']! as Uint8List,
      ];
      datas64 = [
        for (final r in await raw.rawQuery('SELECT data FROM blocks WHERE channel = ? LIMIT 64', [_busy]))
          r['data']! as Uint8List,
      ];
    } finally {
      await raw.close();
    }
    var sw = Stopwatch()..start();
    await runBlockWords(datas50);
    b.report('diag.blockWords.isolate.50', sw.elapsedMicroseconds / 1000);
    sw
      ..reset()
      ..start();
    await runBlockThreadRefs(datas50);
    b.report('diag.blockThreadRefs.isolate.50', sw.elapsedMicroseconds / 1000);
    sw
      ..reset()
      ..start();
    await runStripBlocks(datas64);
    b.report('diag.stripBlocks.isolate.64', sw.elapsedMicroseconds / 1000);
    sw
      ..reset()
      ..start();
    final baked = await runBakeBlocks(datas64);
    b.report(
      'diag.bakeBlocks.isolate.64.nomatch',
      sw.elapsedMicroseconds / 1000,
      'applied=${baked.fold<int>(0, (n, e) => n + e.applied.length)}',
    );

    // Replicates backfillThreadsChunk's transaction body statement-for-statement
    // on 50 blocks via a side connection, to split it from the store path.
    final side2 = await databaseFactoryFfi.openDatabase(b.path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      final b50 = await side2.rawQuery('SELECT id, channel, data FROM blocks WHERE channel = ? LIMIT 50', [_busy]);
      final found = await runBlockThreadRefs([for (final x in b50) x['data']! as Uint8List]);
      sw
        ..reset()
        ..start();
      await side2.transaction((txn) async {
        final batch = txn.batch();
        batch.rawDelete('DELETE FROM thread_refs WHERE block_id IN (${[for (final x in b50) x['id']].join(',')})');
        final byChannel = <String, Set<String>>{};
        for (var i = 0; i < b50.length; i++) {
          (byChannel[b50[i]['channel']! as String] ??= {}).addAll(found[i].keys);
        }
        final rootIds = <String, Map<String, int>>{};
        for (final entry in byChannel.entries) {
          rootIds[entry.key] = await ensureRoots(txn, entry.key, entry.value);
        }
        for (var i = 0; i < b50.length; i++) {
          final id = b50[i]['id']! as int;
          final channel = b50[i]['channel']! as String;
          for (final e in found[i].entries) {
            batch.rawInsert(
              'INSERT OR IGNORE INTO thread_refs(channel, thread_root, block_id, ts, count) VALUES(?, ?, ?, ?, ?)',
              [channel, rootIds[channel]![e.key], id, e.value.ts, e.value.count],
            );
          }
          batch.rawUpdate('UPDATE blocks SET threads = 1 WHERE id = ?', [id]);
        }
        await batch.commit(noResult: true);
      });
      b.report('diag.backfillThreads.replicaTxn.50', sw.elapsedMicroseconds / 1000);
      // Bisect the replica: DELETEs alone, re-PUTs alone (roots ensured first).
      sw
        ..reset()
        ..start();
      await side2.transaction((txn) async {
        final batch = txn.batch();
        for (var i = 0; i < b50.length; i++) {
          batch.rawDelete('DELETE FROM thread_refs WHERE block_id = ?', [b50[i]['id']]);
        }
        await batch.commit(noResult: true);
      });
      b.report('diag.replica.deletesOnly.50', sw.elapsedMicroseconds / 1000);
      sw
        ..reset()
        ..start();
      await side2.transaction((txn) async {
        final rootIds = await ensureRoots(txn, _busy, [for (final f in found) ...f.keys]);
        final batch = txn.batch();
        for (var i = 0; i < b50.length; i++) {
          final id = b50[i]['id']! as int;
          final channel = b50[i]['channel']! as String;
          for (final e in found[i].entries) {
            batch.rawInsert(
              'INSERT OR IGNORE INTO thread_refs(channel, thread_root, block_id, ts, count) VALUES(?, ?, ?, ?, ?)',
              [channel, rootIds[e.key], id, e.value.ts, e.value.count],
            );
          }
        }
        await batch.commit(noResult: true);
      });
      b.report('diag.replica.reputsOnly.50', sw.elapsedMicroseconds / 1000);
      final allIds = [for (final x in b50) x['id']! as int];
      sw
        ..reset()
        ..start();
      await side2.transaction((txn) async {
        final batch = txn.batch();
        batch.rawDelete('DELETE FROM thread_refs WHERE block_id IN (${allIds.join(',')})');
        await batch.commit(noResult: true);
      });
      b.report('diag.replica.deleteIn50.50', sw.elapsedMicroseconds / 1000);
      sw
        ..reset()
        ..start();
      await side2.transaction((txn) async {
        final rootIds = await ensureRoots(txn, _busy, [for (final f in found) ...f.keys]);
        final batch = txn.batch();
        for (var i = 0; i < b50.length; i++) {
          final id = b50[i]['id']! as int;
          final channel = b50[i]['channel']! as String;
          for (final e in found[i].entries) {
            batch.rawInsert(
              'INSERT OR IGNORE INTO thread_refs(channel, thread_root, block_id, ts, count) VALUES(?, ?, ?, ?, ?)',
              [channel, rootIds[e.key], id, e.value.ts, e.value.count],
            );
          }
        }
        await batch.commit(noResult: true);
      });
      b.report('diag.replica.restore.50', sw.elapsedMicroseconds / 1000);
      final delPlan = await side2.rawQuery('EXPLAIN QUERY PLAN DELETE FROM thread_refs WHERE block_id = ?', [
        allIds.first,
      ]);
      // ignore: avoid_print
      print('bench plan deleteRefByBlock: ${[for (final row in delPlan) row.values.join(' | ')].join(' ; ')}');
    } finally {
      await side2.close();
    }
    // Batch statement throughput on a junk channel: 4000 ref inserts in one txn.
    // Roots are ensured once up front, as the seal path does.
    final side = await databaseFactoryFfi.openDatabase(b.path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      final junkIds = await ensureRoots(side, 'junk', [for (var i = 0; i < 4000; i++) 'root$i']);
      sw
        ..reset()
        ..start();
      await side.transaction((txn) async {
        final batch = txn.batch();
        for (var i = 0; i < 4000; i++) {
          batch.rawInsert(
            'INSERT OR IGNORE INTO thread_refs(channel, thread_root, block_id, ts, count) VALUES(?, ?, ?, ?, ?)',
            ['junk', junkIds['root$i'], -i, _t0 + i, 3],
          );
        }
        await batch.commit(noResult: true);
      });
      b.report('diag.batch.4000refInserts', sw.elapsedMicroseconds / 1000);
      sw
        ..reset()
        ..start();
      await side.transaction((txn) async {
        final batch = txn.batch();
        for (var i = 0; i < 4000; i++) {
          batch.rawInsert(
            'INSERT OR IGNORE INTO thread_refs(channel, thread_root, block_id, ts, count) VALUES(?, ?, ?, ?, ?)',
            ['junk', junkIds['root$i'], -i, _t0 + i, 3],
          );
        }
        await batch.commit(noResult: true);
      });
      b.report('diag.batch.4000refIgnores', sw.elapsedMicroseconds / 1000);
      sw
        ..reset()
        ..start();
      await side.rawDelete("DELETE FROM thread_refs WHERE channel = 'junk'");
      await side.rawDelete("DELETE FROM thread_roots WHERE channel = 'junk'");
      b.report('diag.deleteChannel.junk4000', sw.elapsedMicroseconds / 1000);
    } finally {
      await side.close();
    }
  });

  Future<({List<Int32List?> words, List<Int32List?> senders})> runMatchDecode(List<Uint8List?> w, List<Uint8List?> s) =>
      Isolate.run(
        () => (words: [for (final x in w) decodeIndexList(x)], senders: [for (final x in s) decodeIndexList(x)]),
      );

  List<bool> runMatchDirect(List<Int32List?> words, List<Int32List?> senders, List<Set<int>> want) =>
      matchBlocks(words, senders, [want], List.filled(words.length, null));

  Future<List<bool>> runMatchIsolate(List<Int32List?> words, List<Int32List?> senders, List<Set<int>> want) =>
      Isolate.run(() => matchBlocks(words, senders, [want], List.filled(words.length, null)));

  test('bench diagnose3: search match isolate vs direct', () async {
    final side = await databaseFactoryFfi.openDatabase(b.path, options: OpenDatabaseOptions(singleInstance: false));
    late List<Uint8List?> w;
    late List<Uint8List?> s;
    try {
      final rows = await side.rawQuery('SELECT words, senders FROM blocks WHERE channel = ?', [_busy]);
      w = [for (final r in rows) r['words'] as Uint8List?];
      s = [for (final r in rows) r['senders'] as Uint8List?];
    } finally {
      await side.close();
    }
    final decoded = await runMatchDecode(w, s);
    final want = await b.store.wordIds(['lol']);
    b.report(
      'diag.match.direct',
      await _Bench.mean(() async {
        runMatchDirect(decoded.words, decoded.senders, want);
      }, 5),
    );
    b.report(
      'diag.match.isolate',
      await _Bench.mean(() async {
        await runMatchIsolate(decoded.words, decoded.senders, want);
      }, 5),
    );
    b.report(
      'diag.matchDecode.isolate.1000',
      await _Bench.mean(() async {
        await runMatchDecode(w, s);
      }, 3),
    );
  });

  // Size-parameterized fixtures for the open-path threads. Separate DBs so
  // the main fixture stays intact; each size seals its own busy channel.
  Future<_Bench> buildSized(int blocks) async {
    final sb = _Bench(dir, clock);
    sb.path = '${dir.path}/size_$blocks.db';
    sb.store = await ArchiveStore.open(sb.path, factory: databaseFactoryFfi, now: () => now);
    final sr = Random(5000 + blocks);
    final tables = await sb.store.tables(_busy);
    final st = <int>[];
    for (var i = 0; i < 500; i++) {
      st.add(tables.internState(tables.internWho(Who(userId: '$i', login: 'u$i')), tables.internLook(const Look())));
    }
    final sids = <String>[];
    var t = _t0;
    final sw = Stopwatch()..start();
    for (var blk = 0; blk < blocks; blk++) {
      await _sealBlock(sb, sr, _busy, st, sids, t, _perBlock);
      t += _perBlock * 4500 + sr.nextInt(60000);
    }
    sb.report('sizes.fill.$blocks', sw.elapsedMicroseconds / 1000, 'rows=${sb.rows} bytes=${await sb.dbBytes()}');
    return sb;
  }

  /// Clears both block indexes and the indexed-version marker, so the next
  /// open replays a real upgrade backfill over [n] blocks.
  Future<void> markUnindexed(String path, int n) async {
    final raw = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      await raw.rawUpdate(
        'UPDATE blocks SET words = NULL, senders = NULL, states = NULL WHERE id IN (SELECT id FROM blocks LIMIT $n)',
      );
      await raw.rawUpdate('UPDATE blocks SET threads = 0 WHERE id IN (SELECT id FROM blocks LIMIT $n)');
      await raw.execute("DELETE FROM meta WHERE key = 'indexed_version'");
    } finally {
      await raw.close();
    }
  }

  Future<double> timeOpen(String path, DateTime Function() clockFn) async {
    var s = await ArchiveStore.open(path, factory: databaseFactoryFfi, now: clockFn);
    await s.close();
    final sw = Stopwatch()..start();
    s = await ArchiveStore.open(path, factory: databaseFactoryFfi, now: clockFn);
    await s.close();
    return sw.elapsedMicroseconds / 1000;
  }

  test('bench sizes: backfill cost vs block count', () async {
    for (final n in [200, 500, 1000]) {
      var sb = await buildSized(n);
      await sb.store.close();
      // Upgrade open: both backfills plus the rest of the stack.
      await markUnindexed(sb.path, n);
      var sw = Stopwatch()..start();
      sb.store = await ArchiveStore.open(sb.path, factory: databaseFactoryFfi, now: () => now);
      sb.report('sizes.upgradeOpen.$n', sw.elapsedMicroseconds / 1000);
      await sb.store.close();
      // Words backfill alone, timed directly on a healthy open.
      sb.store = await ArchiveStore.open(sb.path, factory: databaseFactoryFfi, now: () => now);
      await sb.store.close();
      await markUnindexed(sb.path, n);
      sb.store = await ArchiveStore.open(sb.path, factory: databaseFactoryFfi, now: () => now);
      await sb.store.close();
      final raw = await databaseFactoryFfi.openDatabase(sb.path, options: OpenDatabaseOptions(singleInstance: false));
      try {
        await raw.rawUpdate(
          'UPDATE blocks SET words = NULL, senders = NULL, states = NULL WHERE id IN (SELECT id FROM blocks LIMIT $n)',
        );
      } finally {
        await raw.close();
      }
      sb.store = await ArchiveStore.open(sb.path, factory: databaseFactoryFfi, now: () => now);
      sw = Stopwatch()..start();
      final done = await sb.store.backfillWords();
      sb.report('sizes.backfillWords.$n', sw.elapsedMicroseconds / 1000, 'blocks=$done');
      // Isolate share of the same 64 blocks, for the per-block split.
      final side = await databaseFactoryFfi.openDatabase(sb.path, options: OpenDatabaseOptions(singleInstance: false));
      late List<Uint8List> sample;
      try {
        sample = [for (final r in await side.rawQuery('SELECT data FROM blocks LIMIT 64')) r['data']! as Uint8List];
      } finally {
        await side.close();
      }
      sw = Stopwatch()..start();
      await runBlockWords(sample);
      sb.report('sizes.isolateWords.64', sw.elapsedMicroseconds / 1000);
      await sb.store.close();
      // Fresh-upgrade threads rate: no stale refs, as a real upgrade has.
      sb.store = await ArchiveStore.open(sb.path, factory: databaseFactoryFfi, now: () => now);
      final side2 = await databaseFactoryFfi.openDatabase(sb.path, options: OpenDatabaseOptions(singleInstance: false));
      try {
        await side2.rawDelete('DELETE FROM thread_refs');
        await side2.rawDelete('DELETE FROM thread_roots');
        await side2.rawUpdate('UPDATE blocks SET threads = 0');
      } finally {
        await side2.close();
      }
      sw = Stopwatch()..start();
      final fresh = await sb.store.backfillThreads();
      sb.report('sizes.backfillThreadsFresh.$n', sw.elapsedMicroseconds / 1000, 'blocks=$fresh');
      await sb.store.close();
    }
  });

  Future<double> timeFreshOpen(String path, DateTime Function() clockFn, Future<void> Function(int rep) setup) async {
    var best = double.infinity;
    for (var rep = 0; rep < 3; rep++) {
      await setup(rep);
      final sw = Stopwatch()..start();
      final s = await ArchiveStore.open(path, factory: databaseFactoryFfi, now: clockFn);
      await s.close();
      final ms = sw.elapsedMicroseconds / 1000;
      if (ms < best) best = ms;
    }
    return best;
  }

  test('bench background open: fast return, indexed later', () async {
    final full = '${dir.path}/size_1000.db';
    await markUnindexed(full, 1000);
    final oldLimit = ArchiveStore.backfillSyncLimit;
    ArchiveStore.backfillSyncLimit = 50;
    try {
      final sb = _Bench(dir, clock);
      sb.path = full;
      var sw = Stopwatch()..start();
      sb.store = await ArchiveStore.open(full, factory: databaseFactoryFfi, now: () => now);
      final openMs = sw.elapsedMicroseconds / 1000;
      sw = Stopwatch()..start();
      await sb.store.backfillDone;
      final bgMs = sw.elapsedMicroseconds / 1000;
      final recent = await sb.store.recentThreads(_busy, DateTime.fromMillisecondsSinceEpoch(_t0, isUtc: true));
      sb.report(
        'sizes.backgroundOpen.1000',
        openMs,
        'background=${bgMs.toStringAsFixed(1)}ms threads=${recent.length}',
      );
      await sb.store.close();
    } finally {
      ArchiveStore.backfillSyncLimit = oldLimit;
    }
  });

  test('bench open audit: which step costs what', () async {
    const path = 'size_1000.db';
    final full = '${dir.path}/$path';
    // Healthy baseline: nothing for any step to do.
    b.report('audit.open.healthy', await _Bench.mean(() => timeOpen(full, () => now).then((_) {}), 3));
    // Observations pack: 200 text rows plus a cleared flag, reseeded per rep
    // since the first open packs them.
    b.report(
      'audit.open.pack200',
      await timeFreshOpen(full, () => now, (rep) async {
        final raw = await databaseFactoryFfi.openDatabase(full, options: OpenDatabaseOptions(singleInstance: false));
        try {
          for (var i = 0; i < 200; i++) {
            await raw.insert('observations', {
              'kind': 'emote',
              'scope': 'audit$rep:$i',
              'source': 's',
              'at_ms': _t0 + i,
              'seen_ms': _t0 + i,
              'full': 1,
              'added': '{"a":"b"}',
              'removed': '[]',
              'hash': 'h$i',
            });
          }
          await raw.execute("DELETE FROM meta WHERE key = 'observations_packed'");
        } finally {
          await raw.close();
        }
      }),
    );
    // Thread-ref sweep: 2000 orphan refs plus a cleared flag.
    b.report(
      'audit.open.sweep2000',
      await timeFreshOpen(full, () => now, (rep) async {
        final raw = await databaseFactoryFfi.openDatabase(full, options: OpenDatabaseOptions(singleInstance: false));
        try {
          await raw.transaction((txn) async {
            final batch = txn.batch();
            for (var i = 0; i < 2000; i++) {
              batch.rawInsert(
                'INSERT OR IGNORE INTO thread_roots(channel, root_uuid, author, preview) VALUES(?, ?, ?, ?)',
                [_busy, 'orphan$rep:$i', '', ''],
              );
            }
            await batch.commit(noResult: true);
          });
          final ids = await raw.rawQuery(
            "SELECT id FROM thread_roots WHERE channel = ? AND root_uuid LIKE 'orphan$rep:%'",
            [_busy],
          );
          await raw.transaction((txn) async {
            final batch = txn.batch();
            var i = 0;
            for (final r in ids) {
              batch.rawInsert(
                'INSERT OR IGNORE INTO thread_refs(channel, thread_root, block_id, ts, count) VALUES(?, ?, ?, ?, ?)',
                [_busy, r['id'], -1000000 - rep * 2000 - i, _t0 + i, 3],
              );
              i++;
            }
            await batch.commit(noResult: true);
          });
          await raw.execute("DELETE FROM meta WHERE key = 'thread_refs_swept'");
        } finally {
          await raw.close();
        }
      }),
    );
    // Stream heal: 30 open broadcasts over archived chat.
    b.report(
      'audit.open.heal30',
      await timeFreshOpen(full, () => now, (rep) async {
        final raw = await databaseFactoryFfi.openDatabase(full, options: OpenDatabaseOptions(singleInstance: false));
        try {
          for (var i = 0; i < 30; i++) {
            await raw.insert('streams', {
              'stream_id': 'audit$rep:$i',
              'channel': _busy,
              'started_at': _t0 + i * 3600000,
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
          }
        } finally {
          await raw.close();
        }
      }),
    );
    // Retention prune inside open: single timed open with a late clock, on
    // the 500-block DB (the 1000-block DB was already pruned above... no:
    // measure it here without a warmup open, which would do the work).
    final late = DateTime.fromMillisecondsSinceEpoch(_t0 + 60 * 86400000, isUtc: true);
    {
      final latePath = '${dir.path}/size_500.db';
      final sw = Stopwatch()..start();
      final s = await ArchiveStore.open(latePath, factory: databaseFactoryFfi, now: () => late);
      await s.close();
      b.report('audit.open.pruneStale500', sw.elapsedMicroseconds / 1000);
    }
    var bytes = 0;
    await for (final e in dir.list()) {
      if (e is File && e.path.startsWith(full)) bytes += await e.length();
    }
    b.report('audit.bytes.afterPrune', 0, '$bytes');
  });

  test('bench diagnose4: prototype predictions', () async {
    final raw = await databaseFactoryFfi.openDatabase(b.path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      final since = _t0;
      var sw = Stopwatch()..start();
      final agg = await raw.rawQuery(
        'SELECT t.thread_root AS root, MAX(t.ts) AS last, SUM(t.count) AS replies FROM thread_refs t JOIN blocks b ON b.id = t.block_id '
        'WHERE t.channel = ? AND t.ts >= ? GROUP BY t.thread_root HAVING SUM(t.count) > 2 ORDER BY replies DESC, last DESC LIMIT 50',
        [_busy, since],
      );
      b.report('diag.recentAgg.noRoots', sw.elapsedMicroseconds / 1000, 'rows=${agg.length}');
      sw = Stopwatch()..start();
      final bare = await raw.rawQuery(
        'SELECT t.thread_root AS root, MAX(t.ts) AS last, SUM(t.count) AS replies FROM thread_refs t '
        'WHERE t.channel = ? AND t.ts >= ? GROUP BY t.thread_root HAVING SUM(t.count) > 2 ORDER BY replies DESC, last DESC LIMIT 50',
        [_busy, since],
      );
      b.report('diag.recentAgg.bare', sw.elapsedMicroseconds / 1000, 'rows=${bare.length}');
      sw = Stopwatch()..start();
      final orphans = await raw.rawDelete(
        'DELETE FROM thread_refs WHERE channel = ? AND NOT EXISTS (SELECT 1 FROM blocks b WHERE b.id = thread_refs.block_id)',
        [_busy],
      );
      b.report('diag.orphanDelete.busy', sw.elapsedMicroseconds / 1000, 'deleted=$orphans');
      final roots = [for (final r in agg) r['root']! as int];
      sw = Stopwatch()..start();
      final defs = roots.isEmpty
          ? const []
          : await raw.rawQuery(
              'SELECT id, root_uuid, author, preview FROM thread_roots WHERE channel = ? AND id IN (${List.filled(roots.length, '?').join(', ')})',
              [_busy, ...roots],
            );
      b.report('diag.rootsFor50', sw.elapsedMicroseconds / 1000, 'rows=${defs.length}');
    } finally {
      await raw.close();
    }
    final verSide = await databaseFactoryFfi.openDatabase(b.path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      b.report('diag.dataVersion', await _Bench.mean(() => verSide.rawQuery('PRAGMA data_version').then((_) {}), 50));
    } finally {
      await verSide.close();
    }
  });

  test('bench maintenance', () async {
    // Backfill cost: mark 50 blocks unindexed through a side connection.
    final raw = await databaseFactoryFfi.openDatabase(b.path, options: OpenDatabaseOptions(singleInstance: false));
    await raw.rawUpdate(
      'UPDATE blocks SET words = NULL, senders = NULL, states = NULL WHERE id IN (SELECT id FROM blocks WHERE channel = ? LIMIT 50)',
      [_busy],
    );
    await raw.rawUpdate(
      'UPDATE blocks SET threads = 0 WHERE id IN (SELECT id FROM blocks WHERE channel = ? LIMIT 50)',
      [_busy],
    );
    await raw.close();
    final sw = Stopwatch()..start();
    final w = await b.store.backfillWords();
    b.report('backfillWords.50blocks', sw.elapsedMicroseconds / 1000, 'blocks=$w');
    sw
      ..reset()
      ..start();
    final th = await b.store.backfillThreads();
    b.report('backfillThreads.50blocks', sw.elapsedMicroseconds / 1000, 'blocks=$th');

    sw
      ..reset()
      ..start();
    final c = await b.store.compact(DateTime.fromMillisecondsSinceEpoch(_t0 + 14 * 86400000, isUtc: true));
    b.report('compact', sw.elapsedMicroseconds / 1000, 'merged=$c');

    // Bake: edits against recent rows, then strip old ids, then prune users/vocab.
    final recentIds = ids.sublist(ids.length - 300, ids.length - 200);
    await b.store.addEdits(_busy, recentIds, ArchiveEdit.remove);
    sw
      ..reset()
      ..start();
    final baked = await b.store.bakeEdits();
    b.report('bakeEdits.100removes', sw.elapsedMicroseconds / 1000, 'baked=$baked');
    sw
      ..reset()
      ..start();
    final stripped = await b.store.strip(DateTime.fromMillisecondsSinceEpoch(_t0 + 14 * 86400000, isUtc: true));
    b.report('strip', sw.elapsedMicroseconds / 1000, 'stripped=$stripped');
    sw
      ..reset()
      ..start();
    final dropped = await b.store.pruneUsers();
    b.report('pruneUsers', sw.elapsedMicroseconds / 1000, 'dropped=$dropped');
    sw
      ..reset()
      ..start();
    final vocabDropped = await b.store.pruneVocab();
    b.report('pruneVocab', sw.elapsedMicroseconds / 1000, 'dropped=$vocabDropped');

    now = DateTime.fromMillisecondsSinceEpoch(_t0 + 60 * 86400000, isUtc: true);
    sw
      ..reset()
      ..start();
    final pruned = await b.store.prune(now);
    b.report('prune.30dRetention', sw.elapsedMicroseconds / 1000, 'deleted=$pruned');
    sw
      ..reset()
      ..start();
    final freed = await b.store.reclaimSpace();
    b.report('reclaimSpace', sw.elapsedMicroseconds / 1000, 'freed=$freed');
    b.report('db.bytes.afterMaintenance', 0, '${await b.dbBytes()}');
  });

  test('bench cold reopen', () async {
    await b.store.close();
    now = DateTime.fromMillisecondsSinceEpoch(_t0 + 14 * 86400000, isUtc: true);
    final sw = Stopwatch()..start();
    b.store = await ArchiveStore.open(b.path, factory: databaseFactoryFfi, now: () => now);
    b.report('open.cold', sw.elapsedMicroseconds / 1000);
    sw
      ..reset()
      ..start();
    await b.store.newestBlocks(_busy, 200);
    b.report('newestBlocks.afterReopen.first', sw.elapsedMicroseconds / 1000);
    sw
      ..reset()
      ..start();
    await b.store.tablesFor(_busy, [for (var i = 0; i < 256; i++) states[i * 7 % states.length]]);
    b.report('tablesFor.afterReopen.first', sw.elapsedMicroseconds / 1000);
    b.report('db.bytes.final', 0, '${await b.dbBytes()}');
    await b.store.close();
    dir.deleteSync(recursive: true);
  });
}
