// Group: archive/sqlite. Store, search and thread lookups.
//
// Run: flutter test bench/archive_sqlite_bench.dart
//
// Fills a temp archive with 500 sealed blocks of 256 rows (128000 rows, one
// busy channel, about 14 hours) on sqflite_common_ffi, then times a warm
// reopen, text searches through ArchiveReader, a user lookup and a thread
// lookup. Rows come from bench/corpus.dart.
//
// The harness is flutter test, so this is the desktop JIT VM. Absolute
// milliseconds are not phone milliseconds. The fixture is generated because
// the tree has no captured archive database. Nothing here measures device
// I/O, WAL contention with a live writer, frame time or render cost.
@Timeout(Duration(minutes: 20))
library;

import 'dart:convert';
import 'dart:io';

import 'package:ermchat/archive/archive_block.dart';
import 'package:ermchat/archive/archive_users.dart';
import 'package:ermchat/archive/archive_words.dart';
import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/services/archive_reader.dart';
import 'package:ermchat/services/archive_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'corpus.dart';
import 'stats.dart';

const _channel = 'bench';
const _blocks = 500;
const _rowsPerBlock = 256;
const _reps = 6;

final _t0 = DateTime.utc(2026, 9, 1).millisecondsSinceEpoch;

Future<Map<String, String>> _emoteDefs() async => {
  for (final code in benchEmoteCodes)
    'sevenTv:${benchTokenId(code)}:$code': jsonEncode(
      Emote(
        id: benchTokenId(code),
        code: code,
        meta: const SevenTvMeta(),
        scales: {EmoteScale.medium: 'https://cdn.7tv.app/emote/$code/2x.webp'},
      ).toJson(),
    ),
};

/// Appends one block the way a writer does, with the same index lists.
Future<void> _append(ArchiveStore store, int block) async {
  final rows = benchRowsForBlock(block, rowsPerBlock: _rowsPerBlock);
  var start = rows.first.timestampMs;
  var end = start;
  final minutes = <int, int>{};
  final words = <String>{};
  final states = <int>{};
  for (final row in rows) {
    if (row.timestampMs < start) start = row.timestampMs;
    if (row.timestampMs > end) end = row.timestampMs;
    minutes.update(row.timestampMs ~/ 60000, (c) => c + 1, ifAbsent: () => 1);
    words.addAll(searchWords(row.text));
    states.add(row.user);
  }
  final refs = replyRoots(rows);
  final byMessage = <String, int>{};
  for (var i = 0; i < rows.length; i++) {
    final id = rows[i].messageId;
    if (id != null) byMessage[id] = i;
  }
  final tables = await store.tables(_channel);
  final senders = <int>{
    for (final state in states)
      if (tables.states[state] case final s?) s.who,
  };
  await store.appendBlock(
    channel: _channel,
    startTs: start,
    endTs: end,
    count: rows.length,
    data: ArchiveBlock.encode(rows),
    minutes: minutes,
    emoteDefs: await _emoteDefs(),
    refs: refs,
    refRows: {
      for (final root in refs.keys)
        if (byMessage[root] != null) root: byMessage[root]!,
    },
    words: words,
    senders: senders,
    states: states,
  );
}

Future<int> _dbBytes(Directory dir, String path) async {
  var n = 0;
  await for (final e in dir.list()) {
    if (e is File && e.path.startsWith(path)) n += await e.length();
  }
  return n;
}

Future<void> _repeat(Stats stats, Future<int> Function() body) async {
  await body();
  for (var i = 0; i < _reps; i++) {
    final sw = Stopwatch()..start();
    await body();
    sw.stop();
    stats.addMicros(sw.elapsedMicroseconds);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('archive/sqlite bench', () async {
    sqfliteFfiInit();
    printGroupHeader('archive/sqlite', 'flutter test bench/archive_sqlite_bench.dart');
    final dir = Directory.systemTemp.createTempSync('ermchat_archive_bench_');
    final path = '${dir.path}/archive.db';
    final clock = DateTime.fromMillisecondsSinceEpoch(_t0 + 86400000, isUtc: true);
    var store = await ArchiveStore.open(path, factory: databaseFactoryFfi, now: () => clock);

    // 400 users over the ids the corpus emits, interned before the first seal.
    final tables = await store.tables(_channel);
    for (var u = 0; u < 400; u++) {
      final who = tables.internWho(Who(userId: '${900000 + u}', login: 'chatter$u', displayName: 'Chatter$u'));
      final look = tables.internLook(
        Look(color: benchColors[u % benchColors.length], badges: benchBadges[u % benchBadges.length]),
      );
      tables.internState(who, look);
    }

    final fill = Stopwatch()..start();
    for (var b = 0; b < _blocks; b++) {
      await _append(store, b);
    }
    fill.stop();
    final dbBytes = await _dbBytes(dir, path);
    // ignore: avoid_print
    print(
      'archive/sqlite data rows=${_blocks * _rowsPerBlock} blocks=$_blocks '
      'fillSeconds=${(fill.elapsedMilliseconds / 1000).toStringAsFixed(1)} dbMiB=${(dbBytes / 1048576).toStringAsFixed(1)}',
    );

    final reader = ArchiveReader(Future.value(store));
    int found = 0;
    Future<int> search(String q) async {
      final rows = await reader.search(_channel, q, limit: 100);
      found = rows.length;
      return rows.length;
    }

    for (final q in ['lol', 'quokka', 'zephyr', 'clip catJAM']) {
      final stats = Stats();
      await _repeat(stats, () => search(q));
      stats.printLine('archive/sqlite', 'search.text', extra: 'query="$q" rows=$found');
    }
    final userStats = Stats();
    await _repeat(userStats, () => reader.userRows(_channel, 'chatter42', limit: 50).then((r) => r.length));
    userStats.printLine('archive/sqlite', 'search.user');

    final threadStats = Stats();
    var threadRows = 0;
    await _repeat(threadStats, () async {
      final rows = await reader.threadRows(_channel, benchThreadRootId);
      threadRows = rows.length;
      return rows.length;
    });
    threadStats.printLine('archive/sqlite', 'thread.rows', extra: 'rows=$threadRows');

    // Warm reopen of the populated archive: the startup cost a user pays.
    final openStats = Stats();
    for (var i = 0; i < _reps; i++) {
      await store.close();
      final sw = Stopwatch()..start();
      store = await ArchiveStore.open(path, factory: databaseFactoryFfi, now: () => clock);
      sw.stop();
      openStats.addMicros(sw.elapsedMicroseconds);
    }
    openStats.printLine('archive/sqlite', 'store.open');
    await store.close();
    dir.deleteSync(recursive: true);
  });
}
