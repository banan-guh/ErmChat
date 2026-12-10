import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:sqflite/sqflite.dart';

import '../archive/archive_block.dart';
import '../archive/archive_io.dart';
import '../archive/archive_row.dart';
import '../archive/archive_users.dart';
import '../archive/archive_words.dart';
import '../archive/intern_table.dart';
import '../archive/set_log.dart';
import '../util/log.dart';
import '../util/slow_trace.dart';
import '../util/thread_utils.dart';

/// A reply root as the thread index keeps it: the time of the newest reply to
/// it (`ts`), its reply count, and the root row's own author and preview,
/// which its first direct reply carries.
typedef ThreadRootRef = ({int ts, int count, String author, String preview});

/// One sealed block as stored: metadata plus the packed `ArchiveBlock` bytes.
class StoredBlock {
  const StoredBlock({
    required this.key,
    required this.startTs,
    required this.endTs,
    required this.count,
    required this.data,
  });

  /// Stable row id; the handle for `blockAt`.
  final int key;
  final int startTs;
  final int endTs;
  final int count;
  final Uint8List data;
}

/// A saved thread's bookmark row.
class StoredThread {
  const StoredThread({
    required this.channel,
    required this.rootId,
    required this.login,
    required this.author,
    required this.preview,
    required this.savedAtMs,
  });

  final String channel;
  final String rootId;
  final String login;
  final String author;
  final String preview;
  final int savedAtMs;
}

/// One encoded message of a saved thread.
class StoredThreadMessage {
  const StoredThreadMessage({
    required this.channel,
    required this.rootId,
    required this.messageId,
    required this.ts,
    required this.data,
  });

  final String channel;
  final String rootId;
  final String messageId;
  final int ts;
  final Uint8List data;
}

class _ChannelTables {
  _ChannelTables(this.tables) : whoSaved = tables.nextWho, lookSaved = tables.nextLook, stateSaved = tables.nextState;

  final UserTables tables;
  int whoSaved;
  int lookSaved;
  int stateSaved;
}

/// SQLite persistence for the history archive: sealed blocks, per-channel
/// user tables, minute counts, pins, and retention. Pure storage; encoding
/// and decoding happen in the writer and reader.
///
/// User tables are rows keyed by (channel, id) and only appended, in the same
/// transaction as the block that first references them, so a crash never
/// leaves a block pointing at an unsaved user. Statements avoid UPSERT and
/// row values so old platform SQLite builds work.
class ArchiveStore {
  ArchiveStore._(this._db, this._now);

  static const int schemaVersion = 17;
  static const Duration defaultRetention = Duration(days: 30);

  /// How long chat stays before pruning. The History settings set it, and
  /// the history views read it for the range they offer.
  static Duration retention = defaultRetention;

  /// Block bytes one channel may keep, or null for no cap. Pruning deletes
  /// a channel's oldest blocks past it. The History settings set it.
  static int? channelCapBytes;
  static const Duration pruneEvery = Duration(hours: 1);

  /// How long a finished upkeep waits before the next one may start.
  static const Duration upkeepEvery = Duration(hours: 24);

  /// A chat gap this long before the next stream means the older one ended;
  /// its last archived minute bounds the end.
  static const Duration _streamGap = Duration(hours: 6);

  /// Twitch ends a broadcast at 48 hours, so no stream runs longer.
  static const Duration maxStream = Duration(hours: 48);

  final Database _db;
  final DateTime Function() _now;
  final Map<String, Future<_ChannelTables>> _tables = {};

  /// Resolved [tables] entries, so a read can use the cached object without
  /// awaiting the future or reloading a partial table.
  final Map<String, UserTables> _tablesNow = {};

  /// Partial user tables built by [tablesFor], by channel. A channel flip
  /// reuses the states an earlier read loaded instead of querying them again.
  final Map<String, UserTables> _partialTables = {};

  /// Channels read recently, oldest first, with the time of the read, so a
  /// prune does not drop the tables a read just loaded.
  final Map<String, DateTime> _reads = {};

  /// Channels [_reads] remembers; a session reads a handful at most.
  static const int _readsKept = 16;

  /// How long a read keeps its channel's tables cached.
  static const Duration keepTablesAfterRead = Duration(minutes: 10);

  DateTime? _lastPrune;
  DateTime? _lastUpkeep;

  /// The upkeep step the next idle pass runs.
  int _upkeepStep = 0;
  bool _upkeepRunning = false;
  int? _indexedVersion;
  bool _observationsPacked = false;
  bool _threadRefsSwept = false;

  /// Opens (creating if needed) the archive at [path] and prunes once.
  static Future<ArchiveStore> open(String path, {DatabaseFactory? factory, DateTime Function()? now}) async {
    final sw = Stopwatch()..start();
    final db = await (factory ?? databaseFactory).openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: schemaVersion,
        // Not the plugin's shared instance: after an activity recreates the
        // Flutter engine in the same process, the old engine's connection is
        // still in sqflite's static map. Reusing it can wait forever on a
        // transaction whose isolate is gone. A fresh connection opens.
        singleInstance: false,
        onConfigure: (db) async {
          await db.execute('PRAGMA auto_vacuum=INCREMENTAL');
          await db.rawQuery('PRAGMA journal_mode=WAL');
          await db.execute('PRAGMA synchronous=NORMAL');
          await db.rawQuery('PRAGMA journal_size_limit=$_walLimit');
          // A seal or a checkpoint holds the write lock for a moment; wait
          // it out here instead of failing the statement as busy.
          await db.rawQuery('PRAGMA busy_timeout=$_busyTimeout');
        },
        onCreate: (db, version) => _create(db),
        // Version 9 records when moderation happened, for VOD replay.
        // Version 10 indexes system rows' words, so blocks reindex. Version
        // 11 records set history (emotes, badges). Version 12 indexes reply
        // roots per block, with each root's reply count. Version 13 stores
        // each thread's first direct reply, for the list preview. Version 14
        // indexes end times across channels, so the retention delete never
        // reads block data. Version 15 marks blocks whose reply roots are in
        // the thread index, so blocks sealed before it can be indexed. Version
        // 16 covers moderation reads by channel and overlapping time range.
        // Version 17 rekeys the thread index from UUID text to integers:
        // roots gain stable ids, refs and reply parents point at them and
        // at message locations. Only the reply window is reindexed; older
        // threads prune away.
        onUpgrade: (db, from, to) async {
          if (from < 9) {
            await db.execute('ALTER TABLE moderation ADD COLUMN at_ts INTEGER');
          }
          if (from < 10) await db.execute('UPDATE blocks SET words = NULL');
          if (from < 11) await _createObservations(db);
          if (from < 12) await _createThreadIndex(db);
          if (from < 13) await _createThreadRoots(db);
          if (from < 14) await _createBlockTimeIndex(db);
          if (from < 15) await _addThreadFlag(db);
          if (from < 16) await _createModerationIndex(db);
          if (from < 17) await _migrateThreadIndex(db);
        },
      ),
    );
    final openMs = sw.elapsedMilliseconds;
    final store = ArchiveStore._(db, now ?? DateTime.now);
    try {
      // Covers the widest-block query a read runs first; without it SQLite
      // reads every block row and holds the connection for over a second.
      await _createSpanIndex(db);
      // A thread root known only from its replies looks its color up by
      // login, so the users table gets a login index too.
      await _createLoginIndex(db);
      await store._ensureMeta();
      if (!store._observationsPacked) {
        final packed = await store._packObservations();
        await store._saveMeta('observations_packed', '1');
        store._observationsPacked = true;
        // Give the file the pages the compression freed. This runs once, and
        // the open is lazy, so the cost is paid off the first frame.
        if (packed > 0) await store.reclaimSpace();
      }
      if (!store._threadRefsSwept) {
        await store._sweepThreadRefs();
        await store._saveMeta('thread_refs_swept', '1');
        store._threadRefsSwept = true;
      }
      final healedStreams = await store._healStreams();
      if (healedStreams > 0) {
        logDebug('[Archive] repaired $healedStreams streams');
      }
      if (store._indexedVersion != schemaVersion) {
        if (await store._backfillOverLimit()) {
          // A big archive indexes in the background, so the open returns
          // for the first frame. Thread reads wait for the thread phase;
          // search stays correct throughout.
          unawaited(
            store._runBackfill().then<void>(
              (_) {},
              onError: (Object e) {
                logDebug('[Archive] background backfill failed: $e');
              },
            ),
          );
        } else {
          await store._runBackfill();
        }
      }
      logDebug('[Archive] database $openMs, indexes ${sw.elapsedMilliseconds - openMs}ms', persist: false);
      await store.pruneIfDue();
      return store;
    } catch (e, stack) {
      try {
        await db.close();
      } catch (_) {
        // Preserve the setup failure if closing also fails.
      }
      Error.throwWithStackTrace(e, stack);
    }
  }

  /// Unindexed blocks up to which an open backfills synchronously. Past it
  /// the open returns and the backfill finishes in the background, so an
  /// upgrade never holds the first frame on a big archive. Tests lower it
  /// to force the background path.
  static int backfillSyncLimit = 256;

  /// The backfill now running, if any, so an open and upkeep never index
  /// the same blocks twice.
  Future<void>? _backfillRunning;

  /// Released when the thread index is complete. Thread reads wait on it,
  /// so they never mistake a half-indexed archive for a complete one. The
  /// search index needs no wait: unindexed blocks match every search until
  /// their lists land.
  Completer<void>? _threadsGate;

  /// Completes when no index backfill is running.
  Future<void> get backfillDone => _backfillRunning ?? Future<void>.value();

  /// Indexes every unindexed block, 64 at a time, then records the indexed
  /// version. Callers share one run: a second caller joins the first one.
  Future<void> _runBackfill() async {
    final running = _backfillRunning;
    if (running != null) return running;
    final loop = _backfillLoop();
    _backfillRunning = loop;
    try {
      await loop;
    } finally {
      _backfillRunning = null;
    }
  }

  /// One backfill pass: the thread index first, releasing thread reads when
  /// it lands, then the word index, then the version. A crash leaves flags
  /// behind, so the next open resumes where this one stopped. A failed run
  /// releases the gate too and logs, and the next open or upkeep retries;
  /// reads between the failure and the retry may see a partial index.
  Future<void> _backfillLoop() async {
    _threadsGate ??= Completer<void>();
    try {
      while (await backfillThreadsChunk() > 0) {}
    } finally {
      _threadsGate?.complete();
      _threadsGate = null;
    }
    var did = _indexedVersion != schemaVersion;
    while (await backfillWordsChunk() > 0) {
      did = true;
    }
    if (did) {
      await _saveIndexedVersion();
      _indexedVersion = schemaVersion;
    }
  }

  /// Whether more blocks wait for an index than [backfillSyncLimit] covers.
  Future<bool> _backfillOverLimit() async {
    // Old unindexed blocks need no thread index (see backfillThreadsChunk),
    // so only recent ones count toward the background threshold.
    final cutoff = _now().subtract(threadReplyWindow).millisecondsSinceEpoch;
    final r = await _db.rawQuery(
      'SELECT (SELECT COUNT(*) FROM blocks WHERE words IS NULL OR senders IS NULL OR states IS NULL) AS w, '
      '(SELECT COUNT(*) FROM blocks WHERE threads = 0 AND end_ts >= ?) AS t',
      [cutoff],
    );
    return (r.first['w']! as int) + (r.first['t']! as int) > backfillSyncLimit;
  }

  /// Carries the prune clock and the indexed schema version across launches.
  /// Kept in `meta`, which older databases still have from the dropped
  /// saved-thread migration.
  Future<void> _ensureMeta() async {
    await _db.execute(
      'CREATE TABLE IF NOT EXISTS meta('
      'key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID',
    );
    try {
      final r = await _db.rawQuery(
        "SELECT key, value FROM meta WHERE key IN ('last_prune', 'last_upkeep', "
        "'upkeep_step', 'indexed_version', 'observations_packed', "
        "'thread_refs_swept')",
      );
      for (final row in r) {
        final key = row['key'] as String;
        final value = row['value'] as String;
        if (key == 'last_prune') {
          final ms = int.tryParse(value);
          _lastPrune = ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
        } else if (key == 'last_upkeep') {
          final ms = int.tryParse(value);
          _lastUpkeep = ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
        } else if (key == 'upkeep_step') {
          _upkeepStep = int.tryParse(value) ?? 0;
        } else if (key == 'indexed_version') {
          _indexedVersion = int.tryParse(value);
        } else if (key == 'observations_packed') {
          _observationsPacked = value == '1';
        } else if (key == 'thread_refs_swept') {
          _threadRefsSwept = value == '1';
        }
      }
    } catch (e) {
      logDebug('[Archive] meta read failed: $e');
    }
  }

  Future<void> _saveMeta(String key, String value) async {
    try {
      await _db.rawInsert('INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)', [key, value]);
    } catch (e) {
      logDebug('[Archive] meta write failed: $e');
    }
  }

  /// Compresses the added definitions of observations stored before this
  /// build. Old rows stay readable as text, so a partial run is safe.
  Future<int> _packObservations() async {
    final rows = await _db.rawQuery(
      "SELECT kind, scope, source, at_ms, added FROM observations "
      "WHERE typeof(added) = 'text'",
    );
    if (rows.isEmpty) return 0;
    await _db.transaction((txn) async {
      for (final r in rows) {
        await txn.rawUpdate(
          'UPDATE observations SET added = ? '
          'WHERE kind = ? AND scope = ? AND source = ? AND at_ms = ?',
          [packSetJson(r['added']! as String), r['kind'], r['scope'], r['source'], r['at_ms']],
        );
      }
    });
    return rows.length;
  }

  /// Drops index rows whose block no longer exists, left by builds that
  /// deleted a merged or emptied block without its refs. Runs once, before
  /// the first read, so no lookup meets a dead id again. A ref whose block
  /// still exists, kept days included, stays.
  Future<void> _sweepThreadRefs() async {
    await _db.rawDelete(
      'DELETE FROM thread_refs WHERE NOT EXISTS ('
      'SELECT 1 FROM blocks b WHERE b.id = thread_refs.block_id)',
    );
    await _db.rawDelete(
      'DELETE FROM ref_ids WHERE NOT EXISTS ('
      'SELECT 1 FROM blocks b WHERE b.id = ref_ids.block_id)',
    );
  }

  Future<void> _saveIndexedVersion() => _saveMeta('indexed_version', '$schemaVersion');

  Future<void> _savePruneClock(DateTime now) => _saveMeta('last_prune', '${now.millisecondsSinceEpoch}');

  Future<void> _saveUpkeepClock(DateTime now) => _saveMeta('last_upkeep', '${now.millisecondsSinceEpoch}');

  static Future<void> _create(Database db) async {
    const statements = [
      '''CREATE TABLE blocks(
           id INTEGER PRIMARY KEY AUTOINCREMENT,
           channel TEXT NOT NULL,
           start_ts INTEGER NOT NULL,
           end_ts INTEGER NOT NULL,
           count INTEGER NOT NULL,
           data BLOB NOT NULL)''',
      'CREATE INDEX blocks_by_start ON blocks(channel, start_ts, id)',
      'CREATE INDEX blocks_by_end ON blocks(channel, end_ts)',
      '''CREATE TABLE users(
           channel TEXT NOT NULL, id INTEGER NOT NULL,
           user_id TEXT NOT NULL, login TEXT NOT NULL, display_name TEXT,
           PRIMARY KEY(channel, id)) WITHOUT ROWID''',
      '''CREATE TABLE looks(
           channel TEXT NOT NULL, id INTEGER NOT NULL,
           color TEXT, badges TEXT NOT NULL, extra TEXT,
           PRIMARY KEY(channel, id)) WITHOUT ROWID''',
      '''CREATE TABLE user_states(
           channel TEXT NOT NULL, id INTEGER NOT NULL,
           who INTEGER NOT NULL, look INTEGER NOT NULL,
           PRIMARY KEY(channel, id)) WITHOUT ROWID''',
      '''CREATE TABLE ref_ids(
           channel TEXT NOT NULL, block_id INTEGER NOT NULL,
           row_idx INTEGER NOT NULL, ts INTEGER NOT NULL,
           PRIMARY KEY(channel, block_id, row_idx)) WITHOUT ROWID''',
      '''CREATE TABLE streams(
           stream_id TEXT PRIMARY KEY,
           channel TEXT NOT NULL,
           started_at INTEGER NOT NULL,
           ended_at INTEGER,
           title TEXT, game TEXT, vod_id TEXT)''',
      'CREATE INDEX streams_by_channel ON streams(channel, started_at)',
      '''CREATE TABLE minute_counts(
           channel TEXT NOT NULL, minute INTEGER NOT NULL,
           count INTEGER NOT NULL,
           PRIMARY KEY(channel, minute)) WITHOUT ROWID''',
      '''CREATE TABLE pins(
           channel TEXT NOT NULL,
           start_ts INTEGER NOT NULL, end_ts INTEGER NOT NULL,
           kind TEXT NOT NULL,
           PRIMARY KEY(channel, start_ts, end_ts, kind))''',
    ];
    for (final sql in statements) {
      await db.execute(sql);
    }
    await _createThreads(db);
    await _createModeration(db);
    await _createEmoteDefs(db);
    await _addBlockFlags(db);
    await _addThreadFlag(db);
    await _createSearchIndex(db);
    await _createThreadIndexV17(db);
    await _createThreadRootsV17(db);
    await _createEdits(db);
    await _addUpkeepColumns(db);
    await _createObservations(db);
    await _createBlockTimeIndex(db);
  }

  /// Blocks by end time across channels, so retention finds the old ones
  /// without reading every block's data. One entry per block keeps the write
  /// cost of a seal flat. Already there after an upgrade that stopped short.
  static Future<void> _createBlockTimeIndex(Database db) =>
      db.execute('CREATE INDEX IF NOT EXISTS blocks_by_time ON blocks(end_ts)');

  /// Per channel, both block bounds, so the widest-block query (`MAX(end_ts -
  /// start_ts)`, the span a read searches) stays on the index instead of
  /// reading every block row.
  static Future<void> _createSpanIndex(Database db) => db.execute(
    'CREATE INDEX IF NOT EXISTS blocks_by_span ON blocks(channel, start_ts, '
    'end_ts)',
  );

  /// Per channel, the login a thread root color lookup seeks. The collation
  /// matches the query's comparison, so SQLite can seek the login instead of
  /// scanning users. Created on every open, so an older database gains it
  /// without a schema-version bump.
  static Future<void> _createLoginIndex(Database db) =>
      db.execute('CREATE INDEX IF NOT EXISTS users_by_login ON users(channel, login COLLATE NOCASE)');

  /// Set history (see [SetLog]): what each fetch of a set returned, by
  /// kind (`emote`, `badge`), scope (a channel, or '' for global sets) and
  /// source (the provider).
  static Future<void> _createObservations(Database db) => db.execute('''CREATE TABLE IF NOT EXISTS observations(
         kind TEXT NOT NULL, scope TEXT NOT NULL, source TEXT NOT NULL,
         at_ms INTEGER NOT NULL, seen_ms INTEGER NOT NULL,
         full INTEGER NOT NULL, added TEXT NOT NULL, removed TEXT NOT NULL,
         hash TEXT NOT NULL,
         PRIMARY KEY(kind, scope, source, at_ms)) WITHOUT ROWID''');

  /// Every observation of one set, oldest first.
  Future<List<SetObservation>> observations(String kind, String scope, String source) async => [
    for (final r in await _db.rawQuery(
      'SELECT at_ms, seen_ms, full, added, removed, hash FROM observations '
      'WHERE kind = ? AND scope = ? AND source = ? ORDER BY at_ms',
      [kind, scope, source],
    ))
      _observation(r),
  ];

  /// Observations of every requested set, oldest first within each set.
  /// Missing sets get an empty list. Requests chunk below SQLite's bound
  /// parameter limit, so the eight logs of one channel use one query.
  Future<Map<({String kind, String scope, String source}), List<SetObservation>>> observationsFor(
    Iterable<({String kind, String scope, String source})> sets,
  ) async {
    final keys = sets.toSet().toList();
    final out = <({String kind, String scope, String source}), List<SetObservation>>{for (final key in keys) key: []};
    for (var i = 0; i < keys.length; i += 300) {
      final part = keys.skip(i).take(300);
      final matches = <String>[];
      final args = <Object?>[];
      for (final key in part) {
        matches.add('(kind = ? AND scope = ? AND source = ?)');
        args.addAll([key.kind, key.scope, key.source]);
      }
      final rows = await _db.rawQuery(
        'SELECT kind, scope, source, at_ms, seen_ms, full, added, removed, hash '
        'FROM observations WHERE ${matches.join(' OR ')} '
        'ORDER BY kind, scope, source, at_ms',
        args,
      );
      for (final row in rows) {
        final key = (kind: row['kind']! as String, scope: row['scope']! as String, source: row['source']! as String);
        out[key]!.add(_observation(row));
      }
    }
    return out;
  }

  static SetObservation _observation(Map<String, Object?> r) => SetObservation.fromStored(
    atMs: r['at_ms']! as int,
    seenMs: r['seen_ms']! as int,
    full: r['full'] == 1,
    added: r['added']!,
    removed: r['removed']! as String,
    hash: r['hash']! as String,
  );

  /// Stores [o] for one set; an observation already at its time is kept.
  Future<void> addObservation(String kind, String scope, String source, SetObservation o) =>
      _db.insert('observations', {
        'kind': kind,
        'scope': scope,
        'source': source,
        'at_ms': o.atMs,
        'seen_ms': o.seenMs,
        'full': o.full ? 1 : 0,
        'added': packSetJson(o.addedJson),
        'removed': o.removedJson,
        'hash': o.hash,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);

  /// Moves the `seen_ms` of the observation at [atMs] to [seenMs].
  Future<void> touchObservation(String kind, String scope, String source, int atMs, int seenMs) => _db.rawUpdate(
    'UPDATE observations SET seen_ms = ? '
    'WHERE kind = ? AND scope = ? AND source = ? AND at_ms = ?',
    [seenMs, kind, scope, source, atMs],
  );

  /// Per block: the user states its rows name (`states`), so pruning the user
  /// tables reads small lists.
  static Future<void> _addUpkeepColumns(Database db) async {
    await db.execute('ALTER TABLE blocks ADD COLUMN states BLOB');
  }

  /// Saved threads live in their own tables, so block retention never
  /// touches them. One row per message keeps an append a small insert.
  static Future<void> _createThreads(Database db) async {
    const statements = [
      '''CREATE TABLE saved_threads(
           channel TEXT NOT NULL, root_id TEXT NOT NULL,
           login TEXT NOT NULL, author TEXT NOT NULL, preview TEXT NOT NULL,
           saved_at INTEGER NOT NULL,
           PRIMARY KEY(channel, root_id)) WITHOUT ROWID''',
      '''CREATE TABLE thread_messages(
           channel TEXT NOT NULL, root_id TEXT NOT NULL,
           message_id TEXT NOT NULL, ts INTEGER NOT NULL, data BLOB NOT NULL,
           PRIMARY KEY(channel, root_id, message_id)) WITHOUT ROWID''',
    ];
    for (final sql in statements) {
      await db.execute(sql);
    }
  }

  /// Deletes that land after their rows sealed. Blocks never change, so a
  /// read applies these on decode; the table stays empty for channels
  /// without late moderation. A null login clears every chatter.
  /// Reply roots by block, for thread lookups: each root's newest reply time
  /// (`ts`) and how many times the block replies to it (`count`). Blocks
  /// sealed before this table existed have no rows and are not scanned.
  static Future<void> _createThreadIndex(Database db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS thread_refs(
         channel TEXT NOT NULL, root_id TEXT NOT NULL, block_id INTEGER NOT NULL,
         ts INTEGER NOT NULL, count INTEGER NOT NULL,
         PRIMARY KEY(channel, root_id, block_id)) WITHOUT ROWID''');
    await db.execute('CREATE INDEX IF NOT EXISTS thread_refs_by_ts ON thread_refs(channel, ts)');
  }

  /// The root's own author and text, carried by its first direct reply. One
  /// row per thread, so the Active list shows a preview without decoding a
  /// block.
  static Future<void> _createThreadRoots(Database db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS thread_roots(
         channel TEXT NOT NULL, root_id TEXT NOT NULL,
         author TEXT NOT NULL, preview TEXT NOT NULL,
         PRIMARY KEY(channel, root_id)) WITHOUT ROWID''');
  }

  /// Thread roots keyed by stable integer ids (AUTOINCREMENT, so a deleted
  /// id is never reused by a later thread). The UUID stays as a plain
  /// column: the UI, panels and decoded rows keep using it.
  static Future<void> _createThreadRootsV17(Database db) => db.execute('''CREATE TABLE IF NOT EXISTS thread_roots(
         id INTEGER PRIMARY KEY AUTOINCREMENT,
         channel TEXT NOT NULL, root_uuid TEXT NOT NULL,
         author TEXT NOT NULL, preview TEXT NOT NULL,
         UNIQUE(channel, root_uuid))''');

  /// Reply roots by block, pointing at the roots table instead of naming
  /// UUID text: each root's newest reply time (`ts`) and how many times the
  /// block replies to it (`count`).
  static Future<void> _createThreadIndexV17(Database db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS thread_refs(
         channel TEXT NOT NULL, thread_root INTEGER NOT NULL,
         block_id INTEGER NOT NULL, ts INTEGER NOT NULL, count INTEGER NOT NULL,
         PRIMARY KEY(channel, thread_root, block_id)) WITHOUT ROWID''');
    await db.execute('CREATE INDEX IF NOT EXISTS thread_refs_by_ts ON thread_refs(channel, ts)');
  }

  /// Rebuilds the thread index with integer keys: roots gain stable ids,
  /// refs point at them, and reply parents are located by block and row
  /// instead of UUID text. Only blocks within the reply window are decoded;
  /// older threads prune away anyway. Old tables missing (a build that never
  /// sealed threads, or a rolled-back schema) leave empty new tables behind.
  static Future<void> _migrateThreadIndex(Database db) async {
    // Already migrated (e.g. an upgrade that wrote its tables but not its
    // version): the new shapes are in place.
    final migrated = await db.rawQuery("SELECT name FROM pragma_table_info('thread_roots') WHERE name = 'root_uuid'");
    if (migrated.isNotEmpty) return;
    // Transient tables from a run that never finished swap cleanly away.
    await db.execute('DROP TABLE IF EXISTS thread_refs_new');
    await db.execute('DROP TABLE IF EXISTS thread_roots_new');
    await db.execute('DROP TABLE IF EXISTS ref_ids_new');
    await db.execute('''CREATE TABLE thread_roots_new(
         id INTEGER PRIMARY KEY AUTOINCREMENT,
         channel TEXT NOT NULL, root_uuid TEXT NOT NULL,
         author TEXT NOT NULL, preview TEXT NOT NULL,
         UNIQUE(channel, root_uuid))''');
    await db.execute('''CREATE TABLE thread_refs_new(
         channel TEXT NOT NULL, thread_root INTEGER NOT NULL,
         block_id INTEGER NOT NULL, ts INTEGER NOT NULL, count INTEGER NOT NULL,
         PRIMARY KEY(channel, thread_root, block_id)) WITHOUT ROWID''');
    await db.execute('''CREATE TABLE ref_ids_new(
         channel TEXT NOT NULL, block_id INTEGER NOT NULL,
         row_idx INTEGER NOT NULL, ts INTEGER NOT NULL,
         PRIMARY KEY(channel, block_id, row_idx)) WITHOUT ROWID''');
    final old = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('thread_refs', 'thread_roots', 'ref_ids')",
    );
    final have = {for (final r in old) r['name']! as String};
    if (have.contains('thread_roots') && await _hasColumn(db, 'thread_roots', 'root_id')) {
      // Previews first so the first direct reply keeps them, then every
      // other referenced id with an empty preview.
      await db.execute(
        'INSERT OR IGNORE INTO thread_roots_new(channel, root_uuid, author, preview) '
        'SELECT channel, root_id, author, preview FROM thread_roots',
      );
    }
    if (have.contains('thread_refs') && await _hasColumn(db, 'thread_refs', 'root_id')) {
      await db.execute(
        'INSERT OR IGNORE INTO thread_roots_new(channel, root_uuid, author, preview) '
        "SELECT DISTINCT channel, root_id, '', '' FROM thread_refs",
      );
    }
    if (have.contains('ref_ids') && await _hasColumn(db, 'ref_ids', 'message_id')) {
      await db.execute(
        'INSERT OR IGNORE INTO thread_roots_new(channel, root_uuid, author, preview) '
        "SELECT DISTINCT channel, message_id, '', '' FROM ref_ids",
      );
    }
    if (have.contains('thread_refs') && await _hasColumn(db, 'thread_refs', 'root_id')) {
      await db.execute(
        'INSERT OR IGNORE INTO thread_refs_new(channel, thread_root, block_id, ts, count) '
        'SELECT t.channel, r.id, t.block_id, t.ts, t.count FROM thread_refs t '
        'JOIN thread_roots_new r ON r.channel = t.channel AND r.root_uuid = t.root_id',
      );
    }
    // Locations of referenced messages: decode blocks within the reply
    // window and record where each referenced id lives. Older threads are
    // pruned next run, so decoding them only remakes what prune deletes.
    final keyTs = <(String, String), int>{};
    if (have.contains('thread_refs') && await _hasColumn(db, 'thread_refs', 'root_id')) {
      for (final r in await db.rawQuery(
        'SELECT channel, root_id, MAX(ts) AS ts FROM thread_refs GROUP BY channel, root_id',
      )) {
        keyTs[(r['channel']! as String, r['root_id']! as String)] = r['ts']! as int;
      }
    }
    if (have.contains('ref_ids') && await _hasColumn(db, 'ref_ids', 'message_id')) {
      for (final r in await db.rawQuery('SELECT channel, message_id, ts FROM ref_ids')) {
        final key = (r['channel']! as String, r['message_id']! as String);
        final ts = r['ts']! as int;
        final held = keyTs[key];
        if (held == null || ts > held) keyTs[key] = ts;
      }
    }
    if (keyTs.isNotEmpty) {
      final cutoff = DateTime.now().toUtc().subtract(threadReplyWindow).millisecondsSinceEpoch;
      final uuids = {for (final k in keyTs.keys) k.$2};
      var after = 0;
      while (true) {
        final blocks = await db.rawQuery(
          'SELECT id, channel, data FROM blocks WHERE id > ? AND end_ts >= ? ORDER BY id LIMIT 64',
          [after, cutoff],
        );
        if (blocks.isEmpty) break;
        final datas = [for (final b in blocks) b['data']! as Uint8List];
        final found = await Isolate.run(() => blockRefRows(datas, uuids));
        final batch = db.batch();
        for (var i = 0; i < blocks.length; i++) {
          final channel = blocks[i]['channel']! as String;
          final blockId = blocks[i]['id']! as int;
          for (final (uuid, rowIdx) in found[i]) {
            batch.rawInsert('INSERT OR IGNORE INTO ref_ids_new(channel, block_id, row_idx, ts) VALUES(?, ?, ?, ?)', [
              channel,
              blockId,
              rowIdx,
              keyTs[(channel, uuid)],
            ]);
          }
        }
        await batch.commit(noResult: true);
        after = blocks.last['id']! as int;
      }
    }
    await db.execute('DROP TABLE IF EXISTS thread_refs');
    await db.execute('DROP TABLE IF EXISTS thread_roots');
    await db.execute('DROP TABLE IF EXISTS ref_ids');
    await db.execute('ALTER TABLE thread_refs_new RENAME TO thread_refs');
    await db.execute('ALTER TABLE thread_roots_new RENAME TO thread_roots');
    await db.execute('ALTER TABLE ref_ids_new RENAME TO ref_ids');
    await db.execute('CREATE INDEX thread_refs_by_ts ON thread_refs(channel, ts)');
  }

  /// Whether [table] carries [column], so a migration touching an older or
  /// rolled-back schema skips the tables it cannot read.
  static Future<bool> _hasColumn(Database db, String table, String column) async {
    final info = await db.rawQuery('PRAGMA table_info($table)');
    return info.any((c) => c['name'] == column);
  }

  static Future<void> _createModeration(Database db) async {
    await db.execute('''CREATE TABLE moderation(
           channel TEXT NOT NULL, login TEXT,
           from_ts INTEGER NOT NULL, to_ts INTEGER NOT NULL, at_ts INTEGER)''');
    await db.execute('CREATE INDEX moderation_by_end ON moderation(channel, to_ts)');
    await _createModerationIndex(db);
  }

  /// Channel and both range bounds, plus the fields a read returns. `to_ts`
  /// leads the range so a history window seeks past older moderation instead
  /// of scanning it, and the remaining columns keep the read covering.
  static Future<void> _createModerationIndex(Database db) => db.execute(
    'CREATE INDEX IF NOT EXISTS moderation_by_range ON moderation('
    'channel, to_ts, from_ts, login, at_ts)',
  );

  /// Third-party emotes as they were when first archived, so history shows
  /// an emote after its set drops or renames it. Written once per key
  /// ([ArchiveToken.key]) and never pruned: a channel uses thousands at most.
  static Future<void> _createEmoteDefs(Database db) => db.execute('''CREATE TABLE emote_defs(
         channel TEXT NOT NULL, key TEXT NOT NULL, json TEXT NOT NULL,
         PRIMARY KEY(channel, key)) WITHOUT ROWID''');

  /// Per block: `refs` once its reply parent and root ids are in `ref_ids`
  /// (at seal), and `stripped` once its message ids are gone ([strip]).
  static Future<void> _addBlockFlags(Database db) async {
    await db.execute('ALTER TABLE blocks ADD COLUMN refs INTEGER NOT NULL DEFAULT 0');
    await db.execute('ALTER TABLE blocks ADD COLUMN stripped INTEGER NOT NULL DEFAULT 0');
  }

  /// Per block: `threads` once its reply roots are in `thread_refs`, so
  /// [backfillThreads] can index blocks sealed before the index existed.
  /// Skips a database that already carries the column.
  static Future<void> _addThreadFlag(Database db) async {
    final columns = await db.rawQuery('PRAGMA table_info(blocks)');
    if (columns.any((c) => c['name'] == 'threads')) return;
    await db.execute('ALTER TABLE blocks ADD COLUMN threads INTEGER NOT NULL DEFAULT 0');
  }

  /// The search index: a vocabulary shared by every channel, stored as
  /// deflated runs of new words (`first` is the id of a run's first word),
  /// and per block the ids of the words it holds (`blocks.words`) and of the
  /// users who wrote in it (`blocks.senders`, `users` ids), both null until
  /// indexed.
  static Future<void> _createSearchIndex(Database db) async {
    await db.execute('CREATE TABLE vocab(first INTEGER PRIMARY KEY, words BLOB NOT NULL)');
    await db.execute('ALTER TABLE blocks ADD COLUMN words BLOB');
    await db.execute('ALTER TABLE blocks ADD COLUMN senders BLOB');
  }

  /// Edits for rows already sealed, keyed by channel and message id: `remove`
  /// drops the row, `deleted` sets its deleted flag. A read applies them on
  /// decode; upkeep bakes them into the blocks and clears them.
  static Future<void> _createEdits(Database db) => db.execute('''CREATE TABLE edits(
         channel TEXT NOT NULL, message_id TEXT NOT NULL, kind TEXT NOT NULL,
         PRIMARY KEY(channel, message_id)) WITHOUT ROWID''');

  /// Stored definitions of [keys] in [channel], as JSON by key. Missing keys
  /// are left out.
  Future<Map<String, String>> emoteDefs(String channel, Iterable<String> keys) async {
    final all = keys.toList();
    final out = <String, String>{};
    // SQLite caps bound parameters; stay well under it.
    for (var i = 0; i < all.length; i += 500) {
      final part = all.sublist(i, i + 500 > all.length ? all.length : i + 500);
      final r = await _db.rawQuery(
        'SELECT key, json FROM emote_defs WHERE channel = ? AND key IN '
        '(${List.filled(part.length, '?').join(', ')})',
        [channel, ...part],
      );
      for (final row in r) {
        out[row['key']! as String] = row['json']! as String;
      }
    }
    return out;
  }

  Future<void> close() async {
    await _compacting;
    await _db.close();
  }

  /// Owners of rows in this store, cleared before a wipe so a queued write
  /// cannot land in the emptied tables.
  final List<Future<void> Function()> _wipeHooks = [];

  /// Registers [hook] to run before [wipe]. Returns an unsubscribe callback.
  void Function() addWipeHook(Future<void> Function() hook) {
    _wipeHooks.add(hook);
    return () => _wipeHooks.remove(hook);
  }

  /// Deletes everything archived and hands the pages back.
  Future<void> wipe() async {
    await _compacting;
    for (final hook in List.of(_wipeHooks)) {
      try {
        await hook();
      } catch (e) {
        logDebug('[ArchiveStore] wipe hook failed: $e');
      }
    }
    final tables = await _db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%'",
    );
    final secureDelete = (await _db.rawQuery('PRAGMA secure_delete')).first.values.first;
    await _db.execute('PRAGMA secure_delete=ON');
    try {
      await _db.transaction((txn) async {
        for (final t in tables) {
          await txn.delete(t['name']! as String);
        }
      });
      _tables.clear();
      _tablesNow.clear();
      _partialTables.clear();
      _vocab = null;
      _vocabChecked = null;
      _searchIndex.clear();
      _searchCache = null;
      _reads.clear();
      _maxSpan.clear();
      _lastUpkeep = null;
      _upkeepStep = 0;
      await reclaimSpace(all: true);
      // reclaimSpace checkpoints, but a wipe must leave no WAL frame behind.
      await _db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    } finally {
      await _db.execute('PRAGMA secure_delete=$secureDelete');
    }
  }

  /// Journal mode, exposed so tests can assert WAL.
  Future<String> journalMode() async {
    final rows = await _db.rawQuery('PRAGMA journal_mode');
    return '${rows.first.values.first}'.toLowerCase();
  }

  /// Lock wait in ms, exposed so tests can assert it is set.
  Future<int> busyTimeout() async => (await _db.rawQuery('PRAGMA busy_timeout')).first.values.first as int;

  // ---- User tables ---------------------------------------------------------

  /// The channel's interned user tables, loaded once. The writer interns into
  /// the returned object and the reader resolves row user ids against it.
  Future<UserTables> tables(String channel) async {
    final future = _tables.putIfAbsent(channel, () => _loadTables(channel));
    try {
      final loaded = await future;
      // The full table is complete and mutable, so a partial one is stale.
      _partialTables.remove(channel);
      return _tablesNow[channel] = loaded.tables;
    } catch (_) {
      _tables.remove(channel);
      _tablesNow.remove(channel);
      rethrow;
    }
  }

  /// The channel's tables when already loaded, without starting a load.
  UserTables? cachedTables(String channel) => _tablesNow[channel];

  /// Only the user tables the [stateIds] of one read name. A first read of a
  /// busy channel parses its whole user table otherwise, seconds before the
  /// first rows show. States already loaded by an earlier read of [channel]
  /// are skipped; later reads add only what they need.
  Future<UserTables> tablesFor(String channel, Iterable<int> stateIds) async {
    final t = SlowTrace('tablesFor $channel', limitMs: 200);
    final Set<int> wanted = stateIds is Set<int> ? stateIds : stateIds.toSet();
    if (wanted.isEmpty) return UserTables();
    final out = _partialTables.putIfAbsent(channel, UserTables.new);
    final missing = <int>[
      for (final id in wanted)
        if (out.states[id] == null) id,
    ];
    if (missing.isEmpty) return out;
    for (final part in _idChunks(missing)) {
      final rows = await _db.rawQuery(
        'SELECT id, who, look FROM user_states WHERE channel = ? AND id IN '
        '(${part.join(', ')})',
        [channel],
      );
      for (final r in rows) {
        final who = r['who']! as int;
        final look = r['look']! as int;
        out.putState(r['id']! as int, who, look);
      }
    }
    // Walk the wanted states, not just the ones just loaded, so a read
    // interrupted between its queries still fills its missing whos and looks.
    final whos = <int>{};
    final looks = <int>{};
    for (final id in wanted) {
      final s = out.states[id];
      if (s == null) continue;
      whos.add(s.who);
      looks.add(s.look);
    }
    t.mark('states', 'missing=${missing.length} whos=${whos.length}');
    final missingWhos = [
      for (final id in whos)
        if (out.whos[id] == null) id,
    ];
    for (final part in _idChunks(missingWhos)) {
      final rows = await _db.rawQuery(
        'SELECT id, user_id, login, display_name, (display_name IS NULL) '
        'AS no_name FROM users WHERE channel = ? AND id IN '
        '(${part.join(', ')})',
        [channel],
      );
      for (final r in rows) {
        final id = r['id']! as int;
        out.putWho(
          id,
          Who(
            userId: r['user_id']! as String,
            login: r['login']! as String,
            displayName: r['no_name'] == 1 ? null : r['display_name'] as String?,
          ),
        );
      }
    }
    final missingLooks = [
      for (final id in looks)
        if (out.looks[id] == null) id,
    ];
    for (final part in _idChunks(missingLooks)) {
      final rows = await _db.rawQuery(
        'SELECT id, color, (color IS NULL) AS no_color, badges, extra '
        'FROM looks WHERE channel = ? AND id IN (${part.join(', ')})',
        [channel],
      );
      for (final r in rows) {
        final id = r['id']! as int;
        final extra = r['extra'] as String?;
        out.putLook(
          id,
          Look(
            color: r['no_color'] == 1 ? null : r['color'] as String?,
            badges: r['badges']! as String,
            extra: extra == null || extra.isEmpty
                ? const []
                : [for (final pair in jsonDecode(extra) as List) ((pair as List)[0] as String, pair[1] as String)],
          ),
        );
      }
    }
    t.end('whos=${out.whos.count} looks=${out.looks.count}');
    return out;
  }

  /// The archived name color of [login] in [channel], from the newest state
  /// that holds one. Null when the archive has no colored state for it.
  Future<String?> colorForLogin(String channel, String login) async {
    final rows = await _db.rawQuery(
      'SELECT l.color AS color FROM users u '
      'JOIN user_states s ON s.channel = u.channel AND s.who = u.id '
      'JOIN looks l ON l.channel = u.channel AND l.id = s.look '
      'WHERE u.channel = ? AND u.login = ? COLLATE NOCASE AND l.color IS NOT NULL '
      'ORDER BY s.id DESC LIMIT 1',
      [channel, login],
    );
    return rows.isEmpty ? null : rows.first['color'] as String?;
  }

  /// [ids] in groups that stay under SQLite's bound-parameter limit.
  static Iterable<List<int>> _idChunks(List<int> ids) sync* {
    for (var i = 0; i < ids.length; i += 500) {
      yield ids.sublist(i, i + 500 > ids.length ? ids.length : i + 500);
    }
  }

  /// Notes that [channel]'s tables were read, so upkeep keeps them cached
  /// briefly instead of dropping what the read just loaded.
  void noteRead(String channel) {
    _reads.remove(channel);
    _reads[channel] = _now();
    if (_reads.length > _readsKept) {
      final evicted = _reads.keys.first;
      _reads.remove(evicted);
      // Upkeep holds a table across awaits and releases it at the end.
      if (_compacting == null) _release(evicted);
    }
    if (_partialTables.length > _readsKept) {
      _partialTables.removeWhere((c, _) => !_reads.containsKey(c));
    }
  }

  /// Reads the three tables as a few joined strings and parses them on a
  /// background isolate. A busy channel keeps tens of thousands of chatters;
  /// row by row, decoding the query results alone stalls the UI isolate for
  /// seconds at startup.
  Future<_ChannelTables> _loadTables(String channel) async {
    final t = SlowTrace('loadTables $channel');
    final users = await _joined(
      channel,
      'users',
      "id || char(31) || user_id || char(31) || login || char(31) || "
          "ifnull(display_name, '') || char(31) || (display_name IS NULL)",
    );
    t.mark('users', 'parts=${users.length}');
    final looks = await _joined(
      channel,
      'looks',
      "id || char(31) || ifnull(color, '') || char(31) || (color IS NULL) || "
          "char(31) || badges || char(31) || ifnull(extra, '')",
    );
    t.mark('looks', 'parts=${looks.length}');
    final states = await _joined(channel, 'user_states', 'id || char(31) || who || char(31) || look');
    t.mark('states', 'parts=${states.length}');
    final parsed = await Isolate.run(() => parseJoinedTables(users, looks, states));
    t.end('whos=${parsed.whos.length} looks=${parsed.looks.length}');
    return _ChannelTables(parsed);
  }

  /// [expr] for every row of a per-channel [table], fields split by char 31
  /// and rows by char 30, one string per [page] rows. Pages follow the rows
  /// themselves, so the id gaps pruning leaves cost no empty query each.
  /// Ranges keep each string far below Android's 2 MB cursor window.
  Future<List<String>> _joined(String channel, String table, String expr) async {
    const page = 5000;
    final out = <String>[];
    var after = -1;
    while (true) {
      final r = await _db.rawQuery(
        'SELECT group_concat(e, char(30)) AS g, count(*) AS n, '
        'max(id) AS top FROM (SELECT $expr AS e, id FROM $table '
        'WHERE channel = ? AND id > ? ORDER BY id LIMIT $page)',
        [channel, after],
      );
      final count = r.first['n'] as int? ?? 0;
      if (count == 0) return out;
      if (r.first['g'] case final String g) out.add(g);
      after = r.first['top']! as int;
      if (count < page) return out;
    }
  }

  // ---- Writes --------------------------------------------------------------

  /// Whether [e] is SQLite refusing a statement because another connection
  /// holds the lock, which a short wait clears.
  static bool isLocked(Object e) => e is DatabaseException && '$e'.contains('is locked');

  /// Stores one sealed block, any user rows not yet saved for [channel], and
  /// the per-minute counts, in one transaction. [minutes] maps epoch minute to
  /// the number of rows the block adds, [refs] each reply root to its newest
  /// reply's time and the number of replies, [refRows] the row index of each
  /// ref key naming a row of this block, and [states] the user states the
  /// rows name.
  Future<void> appendBlock({
    required String channel,
    required int startTs,
    required int endTs,
    required int count,
    required Uint8List data,
    required Map<int, int> minutes,
    Map<String, String> emoteDefs = const {},
    Map<String, ThreadRootRef> refs = const {},
    Map<String, int> refRows = const {},
    Set<String>? words,
    Set<int>? senders,
    Set<int>? states,
  }) => _withVocab((v) async {
    await tables(channel);
    final saved = await _tables[channel]!;
    final t = saved.tables;
    final whoTo = t.nextWho;
    final lookTo = t.nextLook;
    final stateTo = t.nextState;
    final first = v.length;
    final ids = words == null ? null : v.assign(words);
    try {
      await _db.transaction((txn) async {
        final rootIds = await _ensureRootIds(txn, channel, refs.keys);
        final b = txn.batch();
        if (v.length > first) {
          b.insert('vocab', {
            'first': first,
            'words': encodeVocabChunk(v.from(first)),
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
        for (var i = saved.whoSaved; i < whoTo; i++) {
          final w = t.whos[i];
          if (w == null) continue;
          b.insert('users', {
            'channel': channel,
            'id': i,
            'user_id': w.userId,
            'login': w.login,
            'display_name': w.displayName,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
        for (var i = saved.lookSaved; i < lookTo; i++) {
          final l = t.looks[i];
          if (l == null) continue;
          b.insert('looks', _lookRow(channel, i, l), conflictAlgorithm: ConflictAlgorithm.ignore);
        }
        for (var i = saved.stateSaved; i < stateTo; i++) {
          final s = t.states[i];
          if (s == null) continue;
          b.insert('user_states', {
            'channel': channel,
            'id': i,
            'who': s.who,
            'look': s.look,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
        final blockId = await txn.insert('blocks', {
          'channel': channel,
          'start_ts': startTs,
          'end_ts': endTs,
          'count': count,
          'data': data,
          // Complete when every ref names a row of this block; older
          // parents resolve through the thread index join at strip time.
          'refs': refs.keys.every(refRows.containsKey) ? 1 : 0,
          'threads': 1,
          'words': ids == null ? null : encodeWordList(ids),
          'senders': senders == null ? null : encodeWordList(senders),
          'states': states == null ? null : encodeWordList(states),
        });
        _putThreadRefs(b, channel, blockId, refs, rootIds);
        _putRefLocations(b, channel, blockId, refs, refRows);
        for (final e in emoteDefs.entries) {
          b.insert('emote_defs', {
            'channel': channel,
            'key': e.key,
            'json': e.value,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
        for (final e in minutes.entries) {
          b.rawInsert('INSERT OR IGNORE INTO minute_counts(channel, minute, count) VALUES(?, ?, 0)', [channel, e.key]);
          b.rawUpdate('UPDATE minute_counts SET count = count + ? WHERE channel = ? AND minute = ?', [
            e.value,
            channel,
            e.key,
          ]);
        }
        await b.commit(noResult: true);
      });
      _invalidateSearch();
    } catch (_) {
      v.truncate(first);
      rethrow;
    }
    saved.whoSaved = whoTo;
    saved.lookSaved = lookTo;
    saved.stateSaved = stateTo;
    final span = _maxSpan[channel];
    if (span != null && endTs - startTs > span) {
      _maxSpan[channel] = endTs - startTs;
    }
  });

  /// Records [refs] against [blockId]; the root row carries the author and
  /// preview when the reply had them.
  static Future<Map<String, int>> _ensureRootIds(Transaction txn, String channel, Iterable<String> uuids) async {
    final distinct = uuids.toSet().toList();
    if (distinct.isEmpty) return const {};
    // One statement per root: row values stay out for old platform SQLite.
    final batch = txn.batch();
    for (final uuid in distinct) {
      batch.rawInsert('INSERT OR IGNORE INTO thread_roots(channel, root_uuid, author, preview) VALUES(?, ?, ?, ?)', [
        channel,
        uuid,
        '',
        '',
      ]);
    }
    await batch.commit(noResult: true);
    final out = <String, int>{};
    // SQLite caps bound parameters; stay well under it.
    for (var i = 0; i < distinct.length; i += 500) {
      final part = distinct.sublist(i, min(i + 500, distinct.length));
      for (final r in await txn.rawQuery(
        'SELECT id, root_uuid FROM thread_roots WHERE channel = ? AND root_uuid IN '
        '(${List.filled(part.length, '?').join(', ')})',
        [channel, ...part],
      )) {
        out[r['root_uuid']! as String] = r['id']! as int;
      }
    }
    return out;
  }

  /// Records [refs] against [blockId] under the roots in [ids]; the root row
  /// carries the author and preview when the reply had them. The first
  /// direct reply wins: a later one never overwrites its preview.
  static void _putThreadRefs(
    Batch b,
    String channel,
    int blockId,
    Map<String, ThreadRootRef> refs,
    Map<String, int> ids,
  ) {
    for (final MapEntry(key: root, value: r) in refs.entries) {
      b.rawInsert(
        'INSERT OR IGNORE INTO thread_refs(channel, thread_root, block_id, ts, count) VALUES(?, ?, ?, ?, ?)',
        [channel, ids[root], blockId, r.ts, r.count],
      );
      if (r.author.isNotEmpty || r.preview.isNotEmpty) {
        b.rawUpdate('UPDATE thread_roots SET author = ?, preview = ? WHERE id = ? AND author = ? AND preview = ?', [
          r.author,
          r.preview,
          ids[root],
          '',
          '',
        ]);
      }
    }
  }

  /// Records the locations of the reply roots in [rows] against [blockId],
  /// so stripping keeps exactly those rows. Roots naming older blocks are
  /// skipped: their ids either left with the block or resolve through the
  /// thread index join when a strip reads them.
  static void _putRefLocations(
    Batch b,
    String channel,
    int blockId,
    Map<String, ThreadRootRef> refs,
    Map<String, int> rows,
  ) {
    for (final MapEntry(key: id, value: r) in refs.entries) {
      final row = rows[id];
      if (row == null) continue;
      b.rawInsert('INSERT OR IGNORE INTO ref_ids(channel, block_id, row_idx, ts) VALUES(?, ?, ?, ?)', [
        channel,
        blockId,
        row,
        r.ts,
      ]);
      b.rawUpdate(
        'UPDATE ref_ids SET ts = ? WHERE channel = ? AND block_id = ? AND row_idx = ? '
        'AND ts < ?',
        [r.ts, channel, blockId, row, r.ts],
      );
    }
  }

  // ---- Search index --------------------------------------------------------

  Future<_Vocab>? _vocab;
  Future<void> _vocabLock = Future.value();

  /// Runs [body] with the vocabulary, one at a time, so word ids are handed
  /// out once and a failed write takes back its new words.
  Future<T> _withVocab<T>(Future<T> Function(_Vocab v) body) {
    final run = _vocabLock.then((_) async => body(await _loadVocabCached()));
    _vocabLock = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  Future<_Vocab> _loadVocabCached() {
    final load = _vocab ??= _loadVocab();
    return load.catchError((Object e, StackTrace stack) {
      if (identical(_vocab, load)) _vocab = null;
      Error.throwWithStackTrace(e, stack);
    });
  }

  Future<_Vocab> _loadVocab() async {
    final r = await _db.rawQuery('SELECT first, words FROM vocab ORDER BY first');
    return _vocabOffIsolate([for (final row in r) (row['first']! as int, row['words']! as Uint8List)]);
  }

  static Future<_Vocab> _vocabOffIsolate(List<(int, Uint8List)> chunks) => Isolate.run(() => _Vocab.fromChunks(chunks));

  /// Indexes up to [limit] blocks sealed before the index existed, or whose
  /// lists are missing, and lists their user states. Returns blocks indexed.
  Future<int> backfillWordsChunk({int limit = 64}) async {
    final blocks = await _db.rawQuery(
      'SELECT id, channel, data FROM blocks '
      'WHERE words IS NULL OR senders IS NULL OR states IS NULL LIMIT $limit',
    );
    if (blocks.isEmpty) return 0;
    final found = await _wordsOffIsolate([for (final block in blocks) block['data']! as Uint8List]);
    final senders = await _sendersOf(blocks, found);
    await _withVocab((vocab) async {
      final firstNew = vocab.length;
      final words = [for (final f in found) encodeWordList(vocab.assign(f.words))];
      try {
        await _db.transaction((txn) async {
          final batch = txn.batch();
          if (vocab.length > firstNew) {
            batch.insert('vocab', {'first': firstNew, 'words': encodeVocabChunk(vocab.from(firstNew))});
          }
          for (var i = 0; i < blocks.length; i++) {
            batch.rawUpdate(
              'UPDATE blocks SET words = ?, senders = ?, states = ? '
              'WHERE id = ?',
              [words[i], senders[i], encodeWordList(found[i].all), blocks[i]['id']],
            );
          }
          await batch.commit(noResult: true);
          _invalidateSearch();
        });
      } catch (_) {
        vocab.truncate(firstNew);
        rethrow;
      }
    });
    return blocks.length;
  }

  /// Indexes blocks sealed before the index existed, or whose lists are
  /// missing, and lists their user states. Returns blocks indexed.
  Future<int> backfillWords() async {
    var done = 0;
    while (true) {
      final n = await backfillWordsChunk();
      if (n == 0) return done;
      done += n;
    }
  }

  /// Indexes reply roots for up to [limit] blocks sealed before the thread
  /// index existed, and marks them done. Blocks older than the reply window
  /// are skipped: pruning drops their roots, so indexing them only remakes
  /// what the next prune deletes. Returns blocks indexed.
  Future<int> backfillThreadsChunk({int limit = 64}) async {
    final cutoff = _now().subtract(threadReplyWindow).millisecondsSinceEpoch;
    final blocks = await _db.rawQuery(
      'SELECT id, channel, data FROM blocks WHERE threads = 0 AND end_ts >= ? LIMIT $limit',
      [cutoff],
    );
    if (blocks.isEmpty) return 0;
    final found = await _threadRefsOffIsolate([for (final b in blocks) b['data']! as Uint8List]);
    await _db.transaction((txn) async {
      final batch = txn.batch();
      // One delete for the batch: each single-block delete scans the whole
      // channel's refs, while the rows removed are the same.
      batch.rawDelete('DELETE FROM thread_refs WHERE block_id IN (${[for (final b in blocks) b['id']].join(',')})');
      // One lookup per channel for the batch: roots repeat across blocks.
      final byChannel = <String, Set<String>>{};
      for (var i = 0; i < blocks.length; i++) {
        (byChannel[blocks[i]['channel']! as String] ??= {}).addAll(found[i].refs.keys);
      }
      final rootIds = <String, Map<String, int>>{};
      for (final entry in byChannel.entries) {
        rootIds[entry.key] = await _ensureRootIds(txn, entry.key, entry.value);
      }
      for (var i = 0; i < blocks.length; i++) {
        final id = blocks[i]['id']! as int;
        final channel = blocks[i]['channel']! as String;
        // A reindex replaces the block's old roots, so a baked edit that
        // removed replies also drops their counts.
        _putThreadRefs(batch, channel, id, found[i].refs, rootIds[channel]!);
        // Locations of the roots naming this block's own rows; older
        // parents resolve through the thread index join at strip time.
        _putRefLocations(batch, channel, id, found[i].refs, found[i].rows);
        batch.rawUpdate('UPDATE blocks SET threads = 1, refs = ? WHERE id = ?', [
          found[i].refs.keys.every(found[i].rows.containsKey) ? 1 : 0,
          id,
        ]);
      }
      await batch.commit(noResult: true);
    });
    return blocks.length;
  }

  /// Indexes reply roots for blocks sealed before the thread index existed,
  /// and marks them done. Returns blocks indexed.
  Future<int> backfillThreads() async {
    var done = 0;
    while (true) {
      final n = await backfillThreadsChunk();
      if (n == 0) return done;
      done += n;
    }
  }

  static Future<List<({Map<String, ThreadRootRef> refs, Map<String, int> rows})>> _threadRefsOffIsolate(
    List<Uint8List> blocks,
  ) => Isolate.run(() => [for (final b in blocks) blockThreadRefsAndRows(b)]);

  /// Drops thread previews no index row names any more, left by retention or
  /// a merge. Previews whose replies all left the window go blank, but the
  /// row stays: thread panels still match threads by their ids. Opening an
  /// older thread reads its replies, so it needs no preview.
  Future<void> pruneThreadRoots() async {
    final since = _now().subtract(threadReplyWindow).millisecondsSinceEpoch;
    await _db.rawDelete(
      'DELETE FROM thread_roots WHERE NOT EXISTS ('
      'SELECT 1 FROM thread_refs t WHERE t.channel = thread_roots.channel AND t.thread_root = thread_roots.id)',
    );
    await _db.rawUpdate(
      "UPDATE thread_roots SET author = '', preview = '' WHERE NOT EXISTS ("
      'SELECT 1 FROM thread_refs t WHERE t.channel = thread_roots.channel AND t.thread_root = thread_roots.id '
      'AND t.ts >= ?)',
      [since],
    );
  }

  /// Each block's senders: rows name user states, and the index keeps who
  /// wrote.
  Future<List<Uint8List>> _sendersOf(
    List<Map<String, Object?>> blocks,
    List<({Set<String> words, Set<int> states, Set<int> all})> found,
  ) async {
    final senders = <Uint8List>[];
    for (var i = 0; i < blocks.length; i++) {
      final users = await tables(blocks[i]['channel']! as String);
      senders.add(
        encodeWordList({
          for (final state in found[i].states)
            if (users.states[state] case final user?) user.who,
        }),
      );
    }
    return senders;
  }

  static Future<List<({Set<String> words, Set<int> states, Set<int> all})>> _wordsOffIsolate(List<Uint8List> blocks) =>
      Isolate.run(() => blockWords(blocks));

  /// Vocabulary ids of every word containing each of [tokens]. Small
  /// vocabularies scan inline and skip the isolate hop.
  Future<List<Set<int>>> wordIds(List<String> tokens) async {
    final (joined, starts) = (await _loadVocabCached()).joined();
    if (joined.length < 1048576) {
      return wordsContaining(joined, starts, tokens);
    }
    return _containingOffIsolate(joined, starts, tokens);
  }

  static Future<List<Set<int>>> _containingOffIsolate(String joined, Int32List starts, List<String> tokens) =>
      Isolate.run(() => wordsContaining(joined, starts, tokens));

  /// Blocks of [channels] that may hold a match: for one entry of [words],
  /// every set has an id in the block, or one of the channel's [senders]
  /// wrote in it. Blocks not yet indexed always qualify. Ending at or before
  /// [beforeTs] and at or after [afterTs], with each block's time span
  /// (epoch ms).
  Future<List<({String channel, int id, int start, int end})>> searchBlocks(
    List<String> channels, {
    List<List<Set<int>>>? words,
    Map<String, Set<int>> senders = const {},
    bool both = false,
    List<List<Set<int>>>? system,
    int? beforeTs,
    int? afterTs,
  }) async {
    if (channels.isEmpty || words == null && senders.isEmpty && system == null) {
      return const [];
    }
    // Cached candidates are reused while no block or index list changed.
    // Typing re-runs a search per keystroke over the same blocks, and a hit
    // skips their fetch and decode. The generation covers this connection's
    // writes; the change counter covers other connections (PRAGMA
    // data_version does not move for this connection's own WAL commits).
    final version = (await _db.rawQuery('PRAGMA data_version')).first.values.first as int;
    final key = '${channels.join(',')}|$beforeTs|$afterTs';
    final remembered = _searchCache;
    late final List<({String channel, int id, int start, int end})> found;
    late final List<Int32List?> indexWords;
    late final List<Int32List?> indexSenders;
    if (remembered != null && remembered.gen == _searchGen && remembered.version == version && remembered.key == key) {
      found = remembered.blocks;
      indexWords = remembered.words;
      indexSenders = remembered.senders;
    } else {
      final rows = <Map<String, Object?>>[];
      // SQLite caps bound parameters; stay well under it.
      for (var i = 0; i < channels.length; i += 500) {
        final part = channels.sublist(i, min(i + 500, channels.length));
        final where = [
          'channel IN (${List.filled(part.length, '?').join(', ')})',
          if (beforeTs != null) 'start_ts <= $beforeTs',
          if (afterTs != null) 'end_ts >= $afterTs',
        ].join(' AND ');
        rows.addAll(
          await _db.rawQuery(
            'SELECT channel, id, start_ts, end_ts, words, senders FROM blocks '
            'WHERE $where',
            part,
          ),
        );
      }
      final index = await _indexOf(channels, rows, whole: beforeTs == null && afterTs == null);
      found = [
        for (final r in rows)
          (
            channel: r['channel']! as String,
            id: r['id']! as int,
            start: r['start_ts']! as int,
            end: r['end_ts']! as int,
          ),
      ];
      indexWords = index.words;
      indexSenders = index.senders;
      _searchCache = (
        key: key,
        gen: _searchGen,
        version: version,
        blocks: found,
        words: indexWords,
        senders: indexSenders,
      );
    }
    final want = [for (final b in found) senders[b.channel]];
    // A few hundred blocks probe inline and skip the isolate hop.
    final List<bool> matched;
    if (found.length <= 1024) {
      matched = matchBlocks(indexWords, indexSenders, words, want, both: both, wantSystem: system);
    } else {
      matched = await Isolate.run(
        () => matchBlocks(indexWords, indexSenders, words, want, both: both, wantSystem: system),
      );
    }
    return [
      for (var j = 0; j < found.length; j++)
        if (matched[j]) (channel: found[j].channel, id: found[j].id, start: found[j].start, end: found[j].end),
    ];
  }

  /// Decoded word and sender lists of searched blocks, by block id, with the
  /// stored bytes they came from. Typing re-runs a search per keystroke, and
  /// these spare it the decode. [dropSearchIndex] frees them.
  final Map<int, _BlockIndex> _searchIndex = {};

  /// Most blocks a search keeps decoded. Older accesses go first, so a long
  /// search over days of blocks stays flat. A dropped block decodes again.
  static const int searchIndexLimit = 1024;

  /// Candidates of the last [searchBlocks] call, with the generation they
  /// were read at. A repeat call at the same generation reuses them.
  _SearchCache? _searchCache;

  /// Bumped whenever blocks or their word, sender or state lists change. A
  /// spurious bump only costs a refetch; a missed one would serve stale
  /// candidates, so every path that inserts, deletes or rewrites those
  /// calls [_invalidateSearch] once its write lands.
  int _searchGen = 0;

  /// Marks cached search candidates stale. Called after the write commits,
  /// with no await between, so no search can slip into the gap.
  void _invalidateSearch() => _searchGen++;

  /// The decoded lists of [rows], from [_searchIndex] while a block's bytes
  /// are unchanged. When [rows] are every block of [channels], blocks gone
  /// from them leave the index.
  Future<({List<Int32List?> words, List<Int32List?> senders})> _indexOf(
    List<String> channels,
    List<Map<String, Object?>> rows, {
    required bool whole,
  }) async {
    final have = <int, _BlockIndex>{};
    final stale = <Map<String, Object?>>[];
    for (final row in rows) {
      final e = _searchIndex[row['id']];
      if (e != null &&
          e.wordsRaw.sameAs(row['words'] as Uint8List?) &&
          e.sendersRaw.sameAs(row['senders'] as Uint8List?)) {
        final id = row['id']! as int;
        have[id] = e;
        // Keep the map in access order for eviction below.
        _searchIndex.remove(id);
        _searchIndex[id] = e;
      } else {
        stale.add(row);
      }
    }
    final rawWords = [for (final row in stale) row['words'] as Uint8List?];
    final rawSenders = [for (final row in stale) row['senders'] as Uint8List?];
    final decoded = stale.isEmpty
        ? null
        : await Isolate.run(
            () => (
              words: [for (final w in rawWords) decodeIndexList(w)],
              senders: [for (final s in rawSenders) decodeIndexList(s)],
            ),
          );
    for (var i = 0; i < stale.length; i++) {
      have[stale[i]['id']! as int] = _searchIndex[stale[i]['id']! as int] = (
        channel: stale[i]['channel']! as String,
        wordsRaw: rawWords[i],
        words: decoded!.words[i],
        sendersRaw: rawSenders[i],
        senders: decoded.senders[i],
      );
    }
    if (whole) {
      _searchIndex.removeWhere((id, e) => channels.contains(e.channel) && !have.containsKey(id));
    }
    while (_searchIndex.length > searchIndexLimit) {
      _searchIndex.remove(_searchIndex.keys.first);
    }
    return (
      words: [for (final row in rows) have[row['id']]!.words],
      senders: [for (final row in rows) have[row['id']]!.senders],
    );
  }

  /// Frees the decoded lists kept for searching.
  void dropSearchIndex() {
    _searchIndex.clear();
    _searchCache = null;
  }

  /// Channels with archived blocks.
  Future<List<String>> channels() async => [
    for (final r in await _db.rawQuery('SELECT DISTINCT channel FROM blocks')) r['channel']! as String,
  ];

  /// Blocks by key, in the order given; missing keys are skipped.
  Future<List<StoredBlock>> blocksByKey(List<int> keys) async {
    if (keys.isEmpty) return const [];
    final byKey = <int, StoredBlock>{};
    // SQLite caps bound parameters; stay well under it.
    for (var i = 0; i < keys.length; i += 500) {
      final part = keys.sublist(i, min(i + 500, keys.length));
      final r = await _db.rawQuery(
        'SELECT $_cols FROM blocks WHERE id IN '
        '(${List.filled(part.length, '?').join(', ')})',
        part,
      );
      for (final row in r) {
        byKey[row['id']! as int] = _block(row);
      }
    }
    return [for (final k in keys) ?byKey[k]];
  }

  /// Keeps [startTs]..[endTs] (epoch ms, inclusive) out of retention pruning.
  Future<void> addPin(String channel, int startTs, int endTs, String kind) => _db.insert('pins', {
    'channel': channel,
    'start_ts': startTs,
    'end_ts': endTs,
    'kind': kind,
  }, conflictAlgorithm: ConflictAlgorithm.ignore);

  /// Releases the [kind] pins that start within [startTs] to [endTs], so
  /// retention covers them again. A day kept in another time zone has other
  /// bounds but still starts inside the day it shows on.
  Future<void> removePin(String channel, int startTs, int endTs, String kind) => _db.delete(
    'pins',
    where: 'channel = ? AND kind = ? AND start_ts BETWEEN ? AND ?',
    whereArgs: [channel, kind, startTs, endTs],
  );

  /// The pins of [channel], as (start, end, kind).
  Future<List<({int startTs, int endTs, String kind})>> pins(String channel) async {
    final r = await _db.rawQuery('SELECT start_ts, end_ts, kind FROM pins WHERE channel = ?', [channel]);
    return [
      for (final row in r)
        (startTs: row['start_ts']! as int, endTs: row['end_ts']! as int, kind: row['kind']! as String),
    ];
  }

  /// Remembers the video on demand of the broadcast [id].
  Future<void> setVod(String id, String vodId) =>
      _db.rawUpdate('UPDATE streams SET vod_id = ? WHERE stream_id = ?', [vodId, id]);

  /// Records a broadcast seen live. A later call for the same [id] only
  /// clears its end, since Helix listing it live means it has not ended.
  /// Returns whether anything changed.
  Future<bool> putStream({
    required String channel,
    required String id,
    required int startedTs,
    String? title,
    String? game,
  }) async {
    final held = await _db.rawQuery('SELECT ended_at FROM streams WHERE stream_id = ?', [id]);
    if (held.isNotEmpty) {
      if (held.first['ended_at'] == null) return false;
      await _db.rawUpdate('UPDATE streams SET ended_at = NULL WHERE stream_id = ?', [id]);
      return true;
    }
    await _db.insert('streams', {
      'stream_id': id,
      'channel': channel,
      'started_at': startedTs,
      'title': title,
      'game': game,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    return true;
  }

  /// Sets the end of the broadcast [id] (epoch ms), capped at Twitch's 48
  /// hour limit.
  Future<void> endStream(String id, int endedTs) => _db.rawUpdate(
    'UPDATE streams SET ended_at = MIN(?, started_at + ?) '
    'WHERE stream_id = ?',
    [endedTs, maxStream.inMilliseconds, id],
  );

  /// Closes an open stream at the last archived chat minute before a long
  /// gap. A stream with a newer stream in the same channel always closes. The
  /// latest stream closes only when its own chat has been quiet for the gap,
  /// so a live stream with recent chat stays open. A stream with no archived
  /// chat is left alone rather than inventing a time. Runs on open, so a
  /// missed end write heals on the next launch.
  Future<int> _healStreams() async {
    final now = _now().millisecondsSinceEpoch;
    // Twitch ends a broadcast at 48 hours. Clamp any stored end that runs
    // past that, including rows written by older builds.
    var healed = await _db.rawUpdate(
      'UPDATE streams SET ended_at = started_at + ? '
      'WHERE ended_at > started_at + ?',
      [maxStream.inMilliseconds, maxStream.inMilliseconds],
    );
    final rows = await _db.rawQuery(
      'SELECT s.stream_id, s.channel, s.started_at, '
      '(SELECT MIN(n.started_at) FROM streams n '
      ' WHERE n.channel = s.channel AND n.started_at > s.started_at) '
      'AS next_start FROM streams s WHERE s.ended_at IS NULL',
    );
    for (final row in rows) {
      final channel = row['channel'];
      final started = row['started_at']! as int;
      final next = row['next_start'] as int?;
      final upper = next ?? now;
      if (upper <= started) continue;
      final first = started ~/ 60000;
      final cap = started + maxStream.inMilliseconds;
      if (next == null) {
        // The latest stream may still be live: one indexed max, no scan.
        final last =
            (await _db.rawQuery(
                  'SELECT MAX(minute) AS last FROM minute_counts '
                  'WHERE channel = ? AND minute >= ? AND minute < ?',
                  [channel, first, upper ~/ 60000],
                )).first['last']
                as int?;
        if (last == null) {
          if (now < cap) continue;
          await _db.rawUpdate(
            'UPDATE streams SET ended_at = ? '
            'WHERE stream_id = ? AND ended_at IS NULL',
            [cap, row['stream_id']],
          );
          healed++;
          continue;
        }
        final quiet = now - (last + 1) * 60000 >= _streamGap.inMilliseconds;
        if (!quiet && now < cap) continue;
        await _db.rawUpdate(
          'UPDATE streams SET ended_at = ? '
          'WHERE stream_id = ? AND ended_at IS NULL',
          [min((last + 1) * 60000, cap), row['stream_id']],
        );
        healed++;
        continue;
      }
      // A newer stream exists, so this one ended. Find the last chat minute
      // before the first long gap.
      final minutes = await _db.rawQuery(
        'SELECT minute FROM minute_counts WHERE channel = ? '
        'AND minute >= ? AND minute < ? ORDER BY minute',
        [channel, first, next ~/ 60000],
      );
      int? previous;
      int? beforeGap;
      for (final m in minutes) {
        final minute = m['minute']! as int;
        if (previous != null && minute - previous >= _streamGap.inMinutes) {
          beforeGap = previous;
          break;
        }
        previous = minute;
      }
      final last = beforeGap ?? previous;
      if (last == null) continue;
      await _db.rawUpdate(
        'UPDATE streams SET ended_at = ? '
        'WHERE stream_id = ? AND ended_at IS NULL',
        [min(min((last + 1) * 60000, next), cap), row['stream_id']],
      );
      healed++;
    }
    return healed;
  }

  /// Marks rows by [login] (every chatter when null) from [fromTs] to
  /// [toTs] (epoch ms, inclusive) deleted.
  Future<void> addModeration(String channel, String? login, int fromTs, int toTs, {int? atTs}) async {
    await _db.insert('moderation', {
      'channel': channel,
      'login': login,
      'from_ts': fromTs,
      'to_ts': toTs,
      'at_ts': atTs,
    });
    _moderated[channel] = Future.value(true);
  }

  /// Records an edit of every id in [messageIds] in one transaction.
  Future<void> addEdits(String channel, Iterable<String> messageIds, ArchiveEdit edit) async {
    final ids = messageIds.toList();
    if (ids.isEmpty) return;
    await _db.transaction((txn) async {
      final b = txn.batch();
      for (final id in ids) {
        b.insert('edits', {
          'channel': channel,
          'message_id': id,
          'kind': edit.name,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await b.commit(noResult: true);
    });
    _edited[channel] = Future.value(true);
  }

  // ---- Reads ---------------------------------------------------------------

  /// Channels known to have moderation rows, so decoding a clean channel
  /// never queries the table.
  final Map<String, Future<bool>> _moderated = {};

  /// Channels known to have pending edits, so decoding a clean channel never
  /// queries the table.
  final Map<String, Future<bool>> _edited = {};

  /// Pending edits of [channel] by message id.
  Future<Map<String, ArchiveEdit>> edits(String channel) async {
    final any = await (_edited[channel] ??= _db
        .rawQuery('SELECT 1 FROM edits WHERE channel = ? LIMIT 1', [channel])
        .then((r) => r.isNotEmpty));
    if (!any) return const {};
    final r = await _db.rawQuery('SELECT message_id, kind FROM edits WHERE channel = ?', [channel]);
    return {for (final row in r) row['message_id']! as String: ArchiveEdit.values.byName(row['kind']! as String)};
  }

  /// Moderation ranges of [channel] overlapping [fromTs]..[toTs].
  Future<List<({String? login, int fromTs, int toTs, int? atTs})>> moderation(
    String channel,
    int fromTs,
    int toTs,
  ) async {
    final any = await (_moderated[channel] ??= _db
        .rawQuery('SELECT 1 FROM moderation WHERE channel = ? LIMIT 1', [channel])
        .then((r) => r.isNotEmpty));
    if (!any) return const [];
    final r = await _db.rawQuery(
      'SELECT login, from_ts, to_ts, at_ts FROM moderation '
      'WHERE channel = ? AND to_ts >= ? AND from_ts <= ?',
      [channel, fromTs, toTs],
    );
    return [
      for (final row in r)
        (
          login: row['login'] as String?,
          fromTs: row['from_ts']! as int,
          toTs: row['to_ts']! as int,
          atTs: row['at_ts'] as int?,
        ),
    ];
  }

  static StoredBlock _block(Map<String, Object?> r) => StoredBlock(
    key: r['id']! as int,
    startTs: r['start_ts']! as int,
    endTs: r['end_ts']! as int,
    count: r['count']! as int,
    data: r['data']! as Uint8List,
  );

  static const _cols = 'id, start_ts, end_ts, count, data';

  /// The newest blocks holding at least [rows] rows, newest first, plus one
  /// spare block because block time ranges can overlap.
  Future<List<StoredBlock>> newestBlocks(String channel, int rows) async {
    final heads = await _db.rawQuery(
      'SELECT id, count FROM blocks WHERE channel = ? '
      'ORDER BY start_ts DESC, id DESC LIMIT ?',
      [channel, rows < 1 ? 1 : rows],
    );
    final ids = <int>[];
    var have = 0;
    for (final h in heads) {
      ids.add(h['id']! as int);
      have += h['count']! as int;
      if (have >= rows) {
        break;
      }
    }
    if (have >= rows && ids.length < heads.length) {
      ids.add(heads[ids.length]['id']! as int);
    }
    if (ids.isEmpty) {
      return const [];
    }
    final found = await _db.rawQuery('SELECT $_cols FROM blocks WHERE id IN (${ids.join(',')})');
    final byId = {for (final r in found) r['id']! as int: _block(r)};
    return [
      for (final id in ids)
        if (byId[id] != null) byId[id]!,
    ];
  }

  // ---- Thread index --------------------------------------------------------

  /// Block ids holding replies to [rootId] in [channel]. A ref left by a
  /// merged away block names no block and is skipped.
  Future<List<int>> threadBlocks(String channel, String rootId) async {
    final gate = _threadsGate;
    if (gate != null) await gate.future;
    return [
      for (final r in await _db.rawQuery(
        'SELECT t.block_id FROM thread_refs t '
        'JOIN thread_roots r ON r.id = t.thread_root AND r.channel = t.channel '
        'JOIN blocks b ON b.id = t.block_id '
        'WHERE r.channel = ? AND r.root_uuid = ?',
        [channel, rootId],
      ))
        r['block_id']! as int,
    ];
  }

  /// Roots with a reply at or after [since], most replies first and newest
  /// activity breaking ties. Single-reply roots are left out, matching the
  /// live Active list; pruned blocks lose their refs, so none surface here.
  /// [author] and [preview] come from the thread's first direct reply.
  Future<List<({String rootId, int lastTs, int replies, String author, String preview})>> recentThreads(
    String channel,
    DateTime since, {
    int limit = 50,
  }) async {
    final gate = _threadsGate;
    if (gate != null) await gate.future;
    // The aggregate runs without its joins: previews of only the surviving
    // roots are fetched after, instead of joining every ref's preview row.
    // Retention pruning drops refs whose block is gone, so the blocks join
    // that used to skip them reads nothing new.
    final rows = await _db.rawQuery(
      'SELECT g.root AS root, g.last AS last, g.replies AS replies, '
      'r.root_uuid AS uuid, r.author AS author, r.preview AS preview '
      'FROM (SELECT t.thread_root AS root, MAX(t.ts) AS last, SUM(t.count) AS replies '
      'FROM thread_refs t WHERE t.channel = ? AND t.ts >= ? '
      'GROUP BY t.thread_root HAVING SUM(t.count) > 2 '
      'ORDER BY replies DESC, last DESC LIMIT ?) g '
      'LEFT JOIN thread_roots r ON r.id = g.root AND r.channel = ?',
      [channel, since.millisecondsSinceEpoch, limit, channel],
    );
    return [
      for (final r in rows)
        (
          rootId: r['uuid'] as String? ?? '',
          lastTs: r['last']! as int,
          replies: r['replies']! as int,
          author: r['author'] as String? ?? '',
          preview: r['preview'] as String? ?? '',
        ),
    ];
  }

  /// Up to [before] blocks older than the anchor, the anchor, and up to
  /// [after] newer, oldest first. The anchor is the last block starting at or
  /// before [timeMs], or the first block when [timeMs] precedes them all.
  Future<List<StoredBlock>> blocksAround(String channel, int timeMs, int before, int after) async {
    var anchor = await _db.rawQuery(
      'SELECT $_cols FROM blocks WHERE channel = ? AND start_ts <= ? '
      'ORDER BY start_ts DESC, id DESC LIMIT 1',
      [channel, timeMs],
    );
    if (anchor.isEmpty) {
      anchor = await _db.rawQuery(
        'SELECT $_cols FROM blocks WHERE channel = ? '
        'ORDER BY start_ts, id LIMIT 1',
        [channel],
      );
    }
    if (anchor.isEmpty) {
      return const [];
    }
    final a = _block(anchor.first);
    final older = before <= 0
        ? const <Map<String, Object?>>[]
        : await _db.rawQuery(
            'SELECT $_cols FROM blocks WHERE channel = ? AND '
            '(start_ts < ? OR (start_ts = ? AND id < ?)) '
            'ORDER BY start_ts DESC, id DESC LIMIT ?',
            [channel, a.startTs, a.startTs, a.key, before],
          );
    final newer = after <= 0
        ? const <Map<String, Object?>>[]
        : await _db.rawQuery(
            'SELECT $_cols FROM blocks WHERE channel = ? AND '
            '(start_ts > ? OR (start_ts = ? AND id > ?)) '
            'ORDER BY start_ts, id LIMIT ?',
            [channel, a.startTs, a.startTs, a.key, after],
          );
    return [...older.reversed.map(_block), a, ...newer.map(_block)];
  }

  /// Widest block per channel (end minus start, ms), so a lookup for blocks
  /// spanning a time can stay on the start index. Never shrinks; a stale
  /// value only widens the scan.
  final Map<String, int> _maxSpan = {};

  Future<int> _spanOf(String channel) async {
    final known = _maxSpan[channel];
    if (known != null) return known;
    final r = await _db.rawQuery('SELECT MAX(end_ts - start_ts) AS span FROM blocks WHERE channel = ?', [channel]);
    return _maxSpan[channel] = (r.first['span'] as int?) ?? 0;
  }

  /// Every block holding rows at [timeMs], up to [before] blocks ending
  /// earlier and up to [after] starting later, oldest first. Block time
  /// ranges can overlap, so a block left out may still hold rows near the
  /// ones returned: only rows after [floorTs] and before [ceilTs] are
  /// complete. A null bound means nothing lies beyond it.
  Future<({List<StoredBlock> blocks, int? floorTs, int? ceilTs})> blocksNear(
    String channel,
    int timeMs,
    int before,
    int after,
  ) async {
    final span = await _spanOf(channel);
    final spanning = await _db.rawQuery(
      'SELECT $_cols FROM blocks WHERE channel = ? AND start_ts >= ? '
      'AND start_ts <= ? AND end_ts >= ?',
      [channel, timeMs - span, timeMs, timeMs],
    );
    // Equal bounds would cut every row of the last block taken, so blocks
    // sharing the edge value join the take.
    Future<(List<Map<String, Object?>>, int?)> side(String where, String order, String edge, int n) async {
      if (n <= 0) return (const <Map<String, Object?>>[], null);
      // Bounds first: the take usually drops most of the spare rows, whose
      // block data would only be read and thrown away.
      final bounds = await _db.rawQuery(
        'SELECT id, start_ts, end_ts FROM blocks WHERE channel = ? AND $where '
        'ORDER BY $order LIMIT ?',
        [channel, timeMs, n + 8],
      );
      var take = bounds.length < n ? bounds.length : n;
      while (take < bounds.length && bounds[take][edge] == bounds[take - 1][edge]) {
        take++;
      }
      final bound = take < bounds.length ? bounds[take][edge] as int : null;
      final ids = [for (var i = 0; i < take; i++) bounds[i]['id'] as int];
      if (ids.isEmpty) return (const <Map<String, Object?>>[], bound);
      final rows = await _db.rawQuery('SELECT $_cols FROM blocks WHERE id IN (${ids.join(', ')})');
      // A prune between the two reads can drop a block; only taken ones join.
      final byId = {for (final r in rows) r['id'] as int: r};
      return ([for (final id in ids) ?byId[id]], bound);
    }

    final (older, floor) = await side('end_ts < ?', 'end_ts DESC, id DESC', 'end_ts', before);
    final (newer, ceil) = await side('start_ts > ?', 'start_ts, id', 'start_ts', after);
    final blocks = [...older.reversed.map(_block), ...spanning.map(_block), ...newer.map(_block)];
    // A block ending before [timeMs] may sit beyond the floor; with no older
    // block taken, everything older is unread.
    return (
      blocks: blocks,
      floorTs: before > 0 ? floor : (blocks.isEmpty ? null : timeMs - 1),
      ceilTs: after > 0 ? ceil : (blocks.isEmpty ? null : timeMs + 1),
    );
  }

  Future<StoredBlock?> blockAt(String channel, int key) async {
    final r = await _db.rawQuery('SELECT $_cols FROM blocks WHERE channel = ? AND id = ?', [channel, key]);
    return r.isEmpty ? null : _block(r.first);
  }

  /// Row counts for epoch minutes in [fromMinute]..[toMinute], summed per
  /// [per] minutes; each entry's minute starts its group.
  Future<List<({int minute, int count})>> minuteCounts(
    String channel,
    int fromMinute,
    int toMinute, {
    int per = 1,
  }) async {
    final r = await _db.rawQuery(
      'SELECT minute / ? * ? AS minute, SUM(count) AS count FROM minute_counts '
      'WHERE channel = ? AND minute >= ? AND minute <= ? '
      'GROUP BY minute / ? ORDER BY minute',
      [per, per, channel, fromMinute, toMinute, per],
    );
    return [for (final row in r) (minute: row['minute']! as int, count: row['count']! as int)];
  }

  /// Broadcasts of [channel] still live or ended at or after [fromTs],
  /// oldest first. A live one has a null end.
  Future<List<({String id, int startedTs, int? endedTs, String? title, String? game, String? vodId})>> streams(
    String channel,
    int fromTs,
  ) async {
    final r = await _db.rawQuery(
      'SELECT stream_id, started_at, ended_at, title, game, vod_id FROM streams '
      'WHERE channel = ? AND (ended_at IS NULL OR ended_at >= ?) '
      'ORDER BY started_at',
      [channel, fromTs],
    );
    return [
      for (final row in r)
        (
          id: row['stream_id']! as String,
          startedTs: row['started_at']! as int,
          endedTs: row['ended_at'] as int?,
          title: row['title'] as String?,
          game: row['game'] as String?,
          vodId: row['vod_id'] as String?,
        ),
    ];
  }

  // ---- Saved threads -------------------------------------------------------

  /// All saved thread bookmarks, newest saved first.
  Future<List<StoredThread>> savedThreads() async {
    final r = await _db.rawQuery(
      'SELECT channel, root_id, login, author, preview, saved_at '
      'FROM saved_threads ORDER BY saved_at DESC, channel, root_id',
    );
    return [
      for (final row in r)
        StoredThread(
          channel: row['channel']! as String,
          rootId: row['root_id']! as String,
          login: row['login']! as String,
          author: row['author']! as String,
          preview: row['preview']! as String,
          savedAtMs: row['saved_at']! as int,
        ),
    ];
  }

  /// Message rows of one thread, newest first.
  Future<List<StoredThreadMessage>> threadMessages(String channel, String rootId) async {
    final r = await _db.rawQuery(
      'SELECT message_id, ts, data FROM thread_messages '
      'WHERE channel = ? AND root_id = ? ORDER BY ts DESC',
      [channel, rootId],
    );
    return [
      for (final row in r)
        StoredThreadMessage(
          channel: channel,
          rootId: rootId,
          messageId: row['message_id']! as String,
          ts: row['ts']! as int,
          data: row['data']! as Uint8List,
        ),
    ];
  }

  /// Saves [thread] with exactly [messages], replacing any earlier rows, in
  /// one transaction. Threads in [evict] are deleted in the same one.
  Future<void> putThread(
    StoredThread thread,
    List<StoredThreadMessage> messages, {
    Iterable<(String, String)> evict = const [],
  }) => _db.transaction((txn) async {
    final b = txn.batch();
    for (final (channel, rootId) in evict) {
      _deleteThread(b, channel, rootId);
    }
    _deleteThread(b, thread.channel, thread.rootId);
    _insertThread(b, thread, ConflictAlgorithm.replace);
    for (final m in messages) {
      _insertMessage(b, m);
    }
    await b.commit(noResult: true);
  });

  /// Deletes a thread's bookmark and all its message rows.
  Future<void> deleteThread(String channel, String rootId) => _db.transaction((txn) async {
    final b = txn.batch();
    _deleteThread(b, channel, rootId);
    await b.commit(noResult: true);
  });

  /// Inserts new message rows in one transaction; an existing id is kept.
  Future<void> appendThreadMessages(List<StoredThreadMessage> rows) => _db.transaction((txn) async {
    final b = txn.batch();
    for (final m in rows) {
      _insertMessage(b, m);
    }
    await b.commit(noResult: true);
  });

  static void _deleteThread(Batch b, String channel, String rootId) {
    final args = [channel, rootId];
    b.rawDelete('DELETE FROM thread_messages WHERE channel = ? AND root_id = ?', args);
    b.rawDelete('DELETE FROM saved_threads WHERE channel = ? AND root_id = ?', args);
  }

  static void _insertThread(Batch b, StoredThread t, ConflictAlgorithm c) => b.insert('saved_threads', {
    'channel': t.channel,
    'root_id': t.rootId,
    'login': t.login,
    'author': t.author,
    'preview': t.preview,
    'saved_at': t.savedAtMs,
  }, conflictAlgorithm: c);

  static void _insertMessage(Batch b, StoredThreadMessage m) => b.insert('thread_messages', {
    'channel': m.channel,
    'root_id': m.rootId,
    'message_id': m.messageId,
    'ts': m.ts,
    'data': m.data,
  }, conflictAlgorithm: ConflictAlgorithm.ignore);

  // ---- Retention -----------------------------------------------------------

  /// The writer's uncommitted message ids and the user states its unsealed
  /// rows name, per channel, so upkeep never clears an edit or drops a user
  /// a seal still needs. [ArchiveWriter] sets them as the store opens, before
  /// it takes any row.
  Set<String> Function(String channel)? heldEdits;
  Set<int> Function(String channel)? heldStates;

  /// Whether the writer holds [channel]'s user tables. Upkeep keeps those
  /// cached: dropping one would split the writer from the store.
  bool Function(String channel)? writing;

  /// Prunes when none ran in the last [pruneEvery]. Returns blocks deleted.
  /// Upkeep waits for [upkeepIfDue], an idle call, so an open or a seal never
  /// queues seconds of merging and table drops.
  Future<int> pruneIfDue() async {
    final now = _now();
    final last = _lastPrune;
    if (last != null && now.difference(last) < pruneEvery) {
      return 0;
    }
    _lastPrune = now;
    final sw = Stopwatch()..start();
    final deleted = await serializeMaintenance(() async {
      final count = await prune(now);
      await _savePruneClock(now);
      return count;
    });
    logDebug('[Archive] pruned $deleted blocks in ${sw.elapsedMilliseconds}ms');
    return deleted;
  }

  /// Whether a full upkeep is due: none finished within [upkeepEvery], or the
  /// last one broke off part way through its steps.
  bool get upkeepDue {
    final last = _lastUpkeep;
    return last == null || _now().difference(last) >= upkeepEvery;
  }

  /// Runs one upkeep step when [upkeepDue], so no pass holds the write lock
  /// for long. The steps are idempotent and their place is stored, so a
  /// stopped pass resumes at the next launch until all of them finish.
  Future<void> upkeepIfDue() async {
    if (_upkeepRunning || !upkeepDue) return;
    _upkeepRunning = true;
    try {
      await serializeMaintenance(_runUpkeepStep);
    } finally {
      _upkeepRunning = false;
    }
  }

  /// Merge small blocks, bake pending edits, strip ids, backfill block
  /// indexes, drop unused users, thread previews and words, drop old set
  /// observations, then hand free pages back, in this order, one step per
  /// call.
  static const int upkeepSteps = 9;

  Future<void> _runUpkeepStep() async {
    final step = _upkeepStep;
    final now = _now();
    switch (step) {
      case 0:
        await compact(now);
      case 1:
        await bakeEdits();
      case 2:
        await strip(now);
      case 3:
        await _runBackfill();
      case 4:
        await pruneThreadRoots();
      case 5:
        await pruneUsers();
      case 6:
        await pruneVocab();
      case 7:
        await pruneObservations(now);
      case 8:
        await reclaimSpace();
    }
    if (step + 1 < upkeepSteps) {
      _upkeepStep = step + 1;
      await _saveMeta('upkeep_step', '$_upkeepStep');
      return;
    }
    _upkeepStep = 0;
    _lastUpkeep = now;
    await _saveMeta('upkeep_step', '0');
    await _saveUpkeepClock(now);
  }

  Future<void>? _compacting;

  /// Runs [action] after active upkeep and makes later upkeep wait for it.
  Future<T> serializeMaintenance<T>(Future<T> Function() action) {
    final previous = _compacting ?? Future<void>.value();
    late final Future<void> tail;
    final result = previous.then((_) => action());
    tail = result.then<void>((_) {}, onError: (Object _) {});
    _compacting = tail;
    return result.whenComplete(() {
      if (identical(_compacting, tail)) _compacting = null;
    });
  }

  /// Drops user states no block names and no row in [held] (the writer's
  /// unsealed rows, [heldStates] by default) uses, then the whos and looks left unused. Runs under
  /// the write lock, so no block lands between the scan and the drop. A
  /// channel with blocks not yet listed waits. Returns states dropped.
  Future<int> pruneUsers({Set<int> Function(String channel)? held}) => _withVocab((_) async {
    var dropped = 0;
    final channels = await _db.rawQuery('SELECT DISTINCT channel FROM user_states');
    for (final c in channels) {
      final channel = c['channel']! as String;
      final r = await _db.rawQuery('SELECT states FROM blocks WHERE channel = ?', [channel]);
      if (r.any((row) => row['states'] == null)) continue;
      final live = await _statesOffIsolate([for (final row in r) row['states']! as Uint8List]);
      final t = await tables(channel);
      // Read now, after the last await: the writer may have registered
      // or taken rows since the call.
      live.addAll((held ?? heldStates)?.call(channel) ?? const {});
      final dead = t.prune(live);
      if (dead.states.isEmpty) {
        _release(channel);
        continue;
      }
      dropped += dead.states.length;
      await _db.transaction((txn) async {
        final b = txn.batch();
        for (final (table, ids) in [('user_states', dead.states), ('users', dead.whos), ('looks', dead.looks)]) {
          for (var i = 0; i < ids.length; i += 500) {
            final part = ids.skip(i).take(500);
            b.rawDelete(
              'DELETE FROM $table WHERE channel = ? AND id IN '
              '(${part.join(',')})',
              [channel],
            );
          }
        }
        await b.commit(noResult: true);
      });
      if (t.sparse) await _compactUsers(channel);
      _release(channel);
    }
    return dropped;
  });

  /// Drops [channel]'s user tables from memory unless the writer holds them
  /// or a read used them in the last [keepTablesAfterRead]. The next read
  /// loads them again.
  void _release(String channel) {
    if (writing?.call(channel) ?? false) return;
    final read = _reads[channel];
    if (read != null && _now().difference(read) < keepTablesAfterRead) return;
    _tables.remove(channel);
    _tablesNow.remove(channel);
  }

  /// Drops [channel]'s cached tables once its last seal lands, instead of
  /// waiting for the next prune. A rejoin before then keeps them. The
  /// maintenance lock keeps a prune from holding them across this drop.
  Future<void> _forget(String channel) => serializeMaintenance(() async {
    if (writing?.call(channel) ?? false) return;
    final pending = _tables.remove(channel);
    if (pending != null) {
      try {
        await pending;
      } catch (_) {}
    }
    if (writing?.call(channel) ?? false) return;
    _tablesNow.remove(channel);
    _partialTables.remove(channel);
    _reads.remove(channel);
  });

  /// Closes the gaps pruning left in [channel]'s whos and looks. The stored
  /// rows that name them change first, so a failed write leaves memory
  /// matching the store. Users interned meanwhile sit past the plan and
  /// shift down with it.
  Future<void> _compactUsers(String channel) async {
    final saved = await _tables[channel]!;
    final t = saved.tables;
    final plan = t.compactPlan();
    int whoTo(int id) => plan.whos[id];
    int lookTo(int id) => plan.looks[id];
    final whoSaved = saved.whoSaved;
    final lookSaved = saved.lookSaved;
    final blocks = await _db.rawQuery('SELECT id, senders FROM blocks WHERE channel = ? AND senders IS NOT NULL', [
      channel,
    ]);
    await _db.transaction((txn) async {
      final b = txn.batch();
      for (final table in ['users', 'looks', 'user_states']) {
        b.delete(table, where: 'channel = ?', whereArgs: [channel]);
      }
      for (final (id, w) in t.whos.entries) {
        if (id >= whoSaved) break;
        b.insert('users', {
          'channel': channel,
          'id': whoTo(id),
          'user_id': w.userId,
          'login': w.login,
          'display_name': w.displayName,
        });
      }
      for (final (id, l) in t.looks.entries) {
        if (id >= lookSaved) break;
        b.insert('looks', _lookRow(channel, lookTo(id), l));
      }
      for (final (id, s) in t.states.entries) {
        if (id >= saved.stateSaved) continue;
        b.insert('user_states', {'channel': channel, 'id': id, 'who': whoTo(s.who), 'look': lookTo(s.look)});
      }
      for (final row in blocks) {
        final List<int> who;
        try {
          who = decodeWordList(row['senders']! as Uint8List);
        } on ArchiveFormatException {
          // Indexing builds a damaged list again.
          b.update('blocks', {'senders': null}, where: 'id = ?', whereArgs: [row['id']]);
          continue;
        }
        b.update(
          'blocks',
          {
            'senders': encodeWordList([
              for (final id in who)
                if (id < plan.whos.length && whoTo(id) >= 0) whoTo(id),
            ]),
          },
          where: 'id = ?',
          whereArgs: [row['id']],
        );
      }
      await b.commit(noResult: true);
    });
    _invalidateSearch();
    t.compact();
    saved.whoSaved = plan.whos.take(whoSaved).where((id) => id >= 0).length;
    saved.lookSaved = plan.looks.take(lookSaved).where((id) => id >= 0).length;
  }

  static Map<String, Object?> _lookRow(String channel, int id, Look l) => {
    'channel': channel,
    'id': id,
    'color': l.color,
    'badges': l.badges,
    'extra': l.extra.isEmpty
        ? null
        : jsonEncode([
            for (final (k, v) in l.extra) [k, v],
          ]),
  };

  static Future<Set<int>> _statesOffIsolate(List<Uint8List> lists) =>
      Isolate.run(() => {for (final l in lists) ...decodeWordList(l)});

  /// Vocabulary size at the last check of how much of it blocks still use.
  int? _vocabChecked;

  /// Rebuilds the vocabulary from the words blocks still hold once pruned
  /// blocks leave most of it unused, renumbering every block's list in one
  /// transaction. Checks again after the vocabulary grows by a quarter.
  /// Returns words dropped.
  Future<int> pruneVocab() => _withVocab((v) async {
    final checked = _vocabChecked;
    if (v.length < 1000) return 0;
    if (checked != null && v.length < checked * 5 ~/ 4) return 0;
    _vocabChecked = v.length;
    final r = await _db.rawQuery('SELECT id, words FROM blocks WHERE words IS NOT NULL');
    final lists = [for (final row in r) row['words']! as Uint8List];
    final used = await _usedOffIsolate(lists);
    if (used.length * 2 > v.length) return 0;
    final remapped = await _renumberOffIsolate(lists, used);
    final words = [for (final id in used) v.table[id] ?? ''];
    await _db.transaction((txn) async {
      final b = txn.batch();
      b.delete('vocab');
      for (var i = 0; i < words.length; i += _vocabChunk) {
        b.insert('vocab', {
          'first': i,
          'words': encodeVocabChunk(words.sublist(i, min(i + _vocabChunk, words.length))),
        });
      }
      for (var i = 0; i < r.length; i++) {
        b.rawUpdate('UPDATE blocks SET words = ? WHERE id = ?', [remapped[i], r[i]['id']]);
      }
      await b.commit(noResult: true);
    });
    final dropped = v.length - words.length;
    v.replaceWith(words);
    _vocabChecked = words.length;
    return dropped;
  });

  static Future<List<int>> _usedOffIsolate(List<Uint8List> lists) => Isolate.run(() => usedWords(lists));

  static Future<List<Uint8List?>> _renumberOffIsolate(List<Uint8List> lists, List<int> used) =>
      Isolate.run(() => renumberWords(lists, used));

  /// Words per vocabulary row a rebuild writes, so a row stays far below
  /// Android's 2 MB cursor window.
  static const int _vocabChunk = 20000;

  /// Write-ahead log bytes kept after a checkpoint.
  static const int _walLimit = 4 * 1024 * 1024;

  /// How long a statement waits for another connection's lock before SQLite
  /// reports the database busy.
  static const int _busyTimeout = 5000;

  /// Hands free pages back to the file system once they pass a quarter of
  /// the file or 4 MB, or always with [all]. Returns bytes freed.
  Future<int> reclaimSpace({bool all = false}) async {
    Future<int> pragma(String name) async => (await _db.rawQuery('PRAGMA $name')).first.values.first as int? ?? 0;
    final pageSize = await pragma('page_size');
    final free = await pragma('freelist_count');
    final pages = await pragma('page_count');
    if (free == 0) return 0;
    if (!all && free * 4 < pages && free * pageSize < 4 * 1024 * 1024) {
      return 0;
    }
    await _db.rawQuery('PRAGMA incremental_vacuum');
    await _db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    return free * pageSize;
  }

  /// Message ids kept per channel, newest first. Robotty's fetch (800) and
  /// the live buffer dedup by id, and replies and mod actions need them;
  /// past this only reply roots and parents keep theirs.
  static const int keepIdRows = 1000;

  /// Rows this recent keep their ids past [keepIdRows], so a reply can reach
  /// back through a day's stream, up to [keepIdMaxRows] per channel (about
  /// 15 bytes each).
  static const Duration keepIdAge = Duration(hours: 24);
  static const int keepIdMaxRows = 100000;

  /// Drops message ids from blocks wholly past the newest [keepIdRows] rows
  /// of their channel and older than [keepIdAge] (or past [keepIdMaxRows]),
  /// keeping every id a reply references. Blocks the thread index never saw
  /// keep their ids: without it no one can tell a reply parent from a plain
  /// row. A channel with references not yet recorded waits. Returns blocks
  /// stripped.
  Future<int> strip([DateTime? now]) async {
    final recent = (now ?? _now()).subtract(keepIdAge).millisecondsSinceEpoch;
    var stripped = 0;
    final channels = await _db.rawQuery('SELECT DISTINCT channel FROM blocks');
    for (final c in channels) {
      final channel = c['channel']! as String;
      final blocks = await _db.rawQuery(
        'SELECT id, count, stripped, threads, end_ts FROM blocks WHERE channel = ? '
        'ORDER BY end_ts DESC, id DESC',
        [channel],
      );
      final targets = <int>[];
      var newer = 0;
      for (final b in blocks) {
        final young = (b['end_ts']! as int) >= recent;
        if (newer >= keepIdRows && (!young || newer >= keepIdMaxRows) && b['stripped'] == 0 && b['threads'] != 0) {
          targets.add(b['id']! as int);
        }
        newer += b['count']! as int;
      }
      if (targets.isEmpty) continue;
      // Rows the thread index still names, by location, plus every id a
      // live thread references. The join covers parents sealed before their
      // location was recorded.
      final keepRows = <int, Set<int>>{};
      for (final r in await _db.rawQuery('SELECT block_id, row_idx FROM ref_ids WHERE channel = ?', [channel])) {
        (keepRows[r['block_id']! as int] ??= {}).add(r['row_idx']! as int);
      }
      final keepUuids = {
        for (final r in await _db.rawQuery(
          'SELECT DISTINCT r.root_uuid AS uuid FROM thread_roots r WHERE r.channel = ? AND EXISTS ('
          'SELECT 1 FROM thread_refs t WHERE t.channel = r.channel AND t.thread_root = r.id)',
          [channel],
        ))
          r['uuid']! as String,
      };
      for (var i = 0; i < targets.length; i += 64) {
        final part = targets.sublist(i, i + 64 > targets.length ? targets.length : i + 64);
        final r = await _db.rawQuery(
          'SELECT id, data FROM blocks WHERE id IN '
          '(${List.filled(part.length, '?').join(', ')})',
          part,
        );
        final out = await _stripOffIsolate(
          [for (final row in r) row['data']! as Uint8List],
          [for (final row in r) keepRows[row['id']] ?? const <int>{}],
          keepUuids,
        );
        await _db.transaction((txn) async {
          final b = txn.batch();
          for (var k = 0; k < r.length; k++) {
            final data = out[k];
            if (data == null) continue;
            b.rawUpdate(
              'UPDATE blocks SET data = ?, stripped = 1 '
              'WHERE id = ? AND stripped = 0',
              [data, r[k]['id']],
            );
            stripped++;
          }
          await b.commit(noResult: true);
        });
      }
    }
    return stripped;
  }

  /// Blocks one bake reads per channel. Edits name rows the archive just
  /// sealed, so the newest blocks hold them; anything older stays pending,
  /// which reads already apply.
  static const int bakeWindow = 128;

  /// Applies pending edits to the newest [bakeWindow] blocks that still hold
  /// message ids (`stripped = 0`), then clears them. Ids no block read holds
  /// were stripped or never sealed, so they are cleared too, unless a reply
  /// keeps the id alive in a stripped block or the writer still holds it in
  /// [held] ([heldEdits] by default). Returns edits baked.
  Future<int> bakeEdits({Set<String> Function(String channel)? held}) async {
    var baked = 0;
    final channels = await _db.rawQuery('SELECT DISTINCT channel FROM edits');
    for (final c in channels) {
      final channel = c['channel']! as String;
      final pending = await edits(channel);
      if (pending.isEmpty) continue;
      final rows = await _db.rawQuery(
        'SELECT id, data, count FROM blocks WHERE channel = ? AND stripped = 0 '
        'ORDER BY start_ts DESC, id DESC LIMIT ?',
        [channel, bakeWindow + 1],
      );
      // Blocks past the window went unread, so no pending id is known gone.
      final whole = rows.length <= bakeWindow;
      final blocks = whole ? rows : rows.sublist(0, bakeWindow);
      final applied = <String>{};
      final removedMinutes = <int, int>{};
      if (blocks.isNotEmpty) {
        final results = await _bakeOffIsolate([for (final b in blocks) b['data']! as Uint8List], pending);
        // The changed blocks rebuild their refs below; one delete covers them
        // instead of scanning the channel's refs per block.
        final changed = [
          for (var i = 0; i < blocks.length; i++)
            if (results[i].data != null) blocks[i]['id'] as int,
        ];
        await _db.transaction((txn) async {
          final rootIds = await _ensureRootIds(txn, channel, [
            for (var i = 0; i < blocks.length; i++)
              if (results[i].data != null) ...results[i].refs.keys,
          ]);
          final b = txn.batch();
          if (changed.isNotEmpty) {
            b.rawDelete('DELETE FROM thread_refs WHERE channel = ? AND block_id IN (${changed.join(',')})', [channel]);
          }
          for (var i = 0; i < blocks.length; i++) {
            final r = results[i];
            applied.addAll(r.applied);
            var removed = 0;
            for (final e in r.removedMinutes.entries) {
              removed += e.value;
              removedMinutes.update(e.key, (n) => n + e.value, ifAbsent: () => e.value);
            }
            if (r.data == null) continue;
            final blockId = blocks[i]['id']! as int;
            // A block left with no rows goes, so paging never lands on it.
            // Its recorded locations go with it.
            if (removed >= (blocks[i]['count']! as int)) {
              b.rawDelete('DELETE FROM blocks WHERE id = ?', [blockId]);
              b.rawDelete('DELETE FROM ref_ids WHERE channel = ? AND block_id = ?', [channel, blockId]);
              continue;
            }
            // The words and users of a removed row stay in the block's search
            // lists, so a stale list only makes search decode the block. Its
            // reply roots are rebuilt, since a thread panel would list them.
            b.rawUpdate('UPDATE blocks SET data = ?, count = count - ? WHERE id = ?', [r.data, removed, blockId]);
            // Dropped rows shift every later row down; recorded locations
            // move with them so strip keeps the right rows. Descending order
            // keeps the shifts from colliding with each other.
            if (r.removedIdx.isNotEmpty) {
              b.rawDelete(
                'DELETE FROM ref_ids WHERE channel = ? AND block_id = ? AND row_idx IN (${r.removedIdx.join(',')})',
                [channel, blockId],
              );
              for (final idx in r.removedIdx.toList()..sort((a, b) => b.compareTo(a))) {
                b.rawUpdate(
                  'UPDATE ref_ids SET row_idx = row_idx - 1 WHERE channel = ? AND block_id = ? AND row_idx > ?',
                  [channel, blockId, idx],
                );
              }
            }
            _putThreadRefs(b, channel, blockId, r.refs, rootIds);
          }
          // A removed row leaves the block and its minute bucket, so the
          // activity rail stays exact.
          for (final e in removedMinutes.entries) {
            b.rawUpdate(
              'UPDATE minute_counts SET count = count - ? '
              'WHERE channel = ? AND minute = ?',
              [e.value, channel, e.key],
            );
          }
          // Matching the kind keeps an edit that replaced this one mid-bake.
          for (final id in applied) {
            b.rawDelete(
              'DELETE FROM edits WHERE channel = ? AND message_id = ? '
              'AND kind = ?',
              [channel, id, pending[id]!.name],
            );
          }
          await b.commit(noResult: true);
        });
        if (changed.isNotEmpty) _invalidateSearch();
        baked += applied.length;
      }
      if (!whole) continue;
      // Reply parents keep their id in a stripped block, and a seal still
      // writing may yet store the row, so an edit for one stays pending
      // rather than being dropped as gone.
      final keep = (held ?? heldEdits)?.call(channel) ?? const <String>{};
      final refs = {
        for (final r in await _db.rawQuery(
          'SELECT DISTINCT r.root_uuid AS uuid FROM thread_roots r WHERE r.channel = ? AND EXISTS ('
          'SELECT 1 FROM thread_refs t WHERE t.channel = r.channel AND t.thread_root = r.id)',
          [channel],
        ))
          r['uuid']! as String,
      };
      for (final id in pending.keys) {
        if (applied.contains(id) || refs.contains(id) || keep.contains(id)) {
          continue;
        }
        await _db.delete(
          'edits',
          where: 'channel = ? AND message_id = ? AND kind = ?',
          whereArgs: [channel, id, pending[id]!.name],
        );
      }
    }
    return baked;
  }

  static Future<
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
  _bakeOffIsolate(List<Uint8List> blocks, Map<String, ArchiveEdit> edits) =>
      Isolate.run(() => bakeBlocks(blocks, edits));

  static Future<List<Uint8List?>> _stripOffIsolate(
    List<Uint8List> blocks,
    List<Set<int>> keepRows,
    Set<String> keepUuids,
  ) => Isolate.run(() => stripBlocks(blocks, keepRows, keepUuids));

  /// Blocks this old or older may merge; newer ones are still the writer's
  /// recent past and stay as sealed.
  static const Duration compactAfter = Duration(hours: 1);

  /// Rows a merged block holds at most, the writer's seal size.
  static const int compactRows = 256;

  // Static, so the isolate's closure captures only the blocks, not the store.
  static Future<List<MergedBlock>> _mergeOffIsolate(List<List<Uint8List>> data) => Isolate.run(() => mergeBlocks(data));

  /// The sources' search lists for a merged block. A column with a missing or
  /// damaged source stays null, so the merged block is searched by decoding
  /// instead of dropping rows from search.
  static _MergedIndex _carryIndex(List<Map<String, Object?>> rows) {
    Uint8List? join(String column) {
      final ids = <int>{};
      for (final row in rows) {
        if (row[column] case final Uint8List stored) {
          try {
            ids.addAll(decodeWordList(stored));
          } on ArchiveFormatException {
            return null;
          }
        } else {
          return null;
        }
      }
      return encodeWordList(ids);
    }

    return (words: join('words'), senders: join('senders'), states: join('states'));
  }

  /// Merges runs of small blocks into blocks of up to [compactRows]. The 30 s
  /// seal leaves quiet channels with blocks of a handful of rows, which
  /// compress poorly and cost a table row each. Only blocks next to each
  /// other in time order merge, so no merged block overlaps a full one.
  /// Rows, their order within the run, and every count keep. Returns blocks
  /// merged away.
  Future<int> compact(DateTime now) async {
    final before = now.toUtc().subtract(compactAfter).millisecondsSinceEpoch;
    final groups = <List<int>>[];
    final groupCounts = <List<int>>[];
    final channels = await _db.rawQuery('SELECT DISTINCT channel FROM blocks');
    for (final c in channels) {
      final blocks = await _db.rawQuery(
        'SELECT id, count FROM blocks WHERE channel = ? AND end_ts < ? '
        'ORDER BY start_ts, id',
        [c['channel'], before],
      );
      var run = <int>[];
      var runCounts = <int>[];
      var rows = 0;
      void close() {
        if (run.length > 1) {
          groups.add(run);
          groupCounts.add(runCounts);
        }
        run = [];
        runCounts = [];
        rows = 0;
      }

      for (final b in blocks) {
        final n = b['count']! as int;
        if (n >= compactRows) {
          close();
          continue;
        }
        if (rows + n > compactRows) close();
        run.add(b['id']! as int);
        runCounts.add(n);
        rows += n;
      }
      close();
    }
    if (groups.isEmpty) return 0;
    final data = <List<Uint8List>>[];
    final indexes = <_MergedIndex>[];
    for (final g in groups) {
      final r = await _db.rawQuery(
        'SELECT id, data, words, senders, states FROM blocks WHERE id IN '
        '(${List.filled(g.length, '?').join(', ')})',
        g,
      );
      final byId = {for (final row in r) row['id']! as int: row};
      // A pruned block shortens the run; the transaction below rejects it.
      final rows = [
        for (final id in g)
          if (byId[id] != null) byId[id]!,
      ];
      data.add([for (final row in rows) row['data']! as Uint8List]);
      indexes.add(_carryIndex(rows));
    }
    final merged = await _mergeOffIsolate(data);
    var removed = 0;
    for (var i = 0; i < groups.length; i++) {
      final m = merged[i];
      final mergedData = m.data;
      if (mergedData == null) continue;
      final g = groups[i];
      final marks = List.filled(g.length, '?').join(', ');
      final ok = await _db.transaction((txn) async {
        final span = await txn.rawQuery(
          'SELECT channel, MIN(start_ts) AS s, MAX(end_ts) AS e, '
          'SUM(count) AS n, COUNT(*) AS k, MIN(refs) AS r, '
          'MIN(stripped) AS x FROM blocks WHERE id IN ($marks)',
          g,
        );
        final row = span.first;
        // A block gone since the scan (a prune) leaves the run alone.
        if (row['k'] != g.length) return false;
        final channel = row['channel']! as String;
        await txn.rawDelete('DELETE FROM blocks WHERE id IN ($marks)', g);
        final blockId = await txn.insert('blocks', {
          'channel': channel,
          'start_ts': row['s'],
          'end_ts': row['e'],
          'count': row['n'],
          'data': mergedData,
          // A merge keeps the least done of its sources' upkeep.
          'refs': row['r'],
          'threads': 1,
          'stripped': row['x'],
          // The sources' search lists, so a merge costs no reindex.
          'words': indexes[i].words,
          'senders': indexes[i].senders,
          'states': indexes[i].states,
        });
        // The merged rows are the same replies, under a new block id. Their
        // recorded locations move with them, in the same transaction: each
        // source's rows shift by the rows merged before it.
        var offset = 0;
        for (var j = 0; j < g.length; j++) {
          final n = groupCounts[i][j];
          if (n > 0) {
            await txn.rawUpdate(
              'UPDATE ref_ids SET block_id = ?, row_idx = row_idx + ? WHERE channel = ? AND block_id = ?',
              [blockId, offset, channel, g[j]],
            );
          }
          offset += n;
        }
        await txn.rawDelete('DELETE FROM thread_refs WHERE block_id IN ($marks)', g);
        final rootIds = await _ensureRootIds(txn, channel, m.refs.keys);
        final b = txn.batch();
        _putThreadRefs(b, channel, blockId, m.refs, rootIds);
        await b.commit(noResult: true);
        _maxSpan.remove(channel);
        return true;
      });
      if (ok) {
        removed += g.length - 1;
        _invalidateSearch();
      }
    }
    return removed;
  }

  /// SQL true when a kept day overlaps the `blocks` row.
  static const _pinnedBlock =
      'SELECT 1 FROM pins p WHERE p.channel = blocks.channel '
      'AND p.start_ts <= blocks.end_ts AND p.end_ts >= blocks.start_ts';

  /// SQL true when a kept day overlaps the `streams` row.
  static const _pinnedStream =
      'SELECT 1 FROM pins p WHERE p.channel = streams.channel '
      'AND p.start_ts <= streams.ended_at AND p.end_ts >= streams.started_at';

  /// Bytes of chat that kept days hold.
  Future<int> keptBytes() async {
    final rows = await _db.rawQuery(
      'SELECT COALESCE(SUM(length(data)), 0) AS n FROM blocks '
      'WHERE EXISTS ($_pinnedBlock)',
    );
    return (rows.first['n'] as num).toInt();
  }

  /// Drops thread refs and reply parents older than the reply window, kept
  /// days aside. Runs on its own because blocks outlive threads: a young
  /// archive with no block past retention still ages its threads out.
  Future<void> _pruneThreads(int threadCutoff) async {
    final channels = {
      for (final r in await _db.rawQuery('SELECT DISTINCT channel FROM thread_refs WHERE ts < ?', [threadCutoff]))
        r['channel']! as String,
      for (final r in await _db.rawQuery('SELECT DISTINCT channel FROM ref_ids WHERE ts < ?', [threadCutoff]))
        r['channel']! as String,
    }.toList();
    if (channels.isEmpty) return;
    // SQLite caps bound parameters; stay well under it.
    await _db.transaction((txn) async {
      for (var i = 0; i < channels.length; i += 500) {
        final part = channels.sublist(i, min(i + 500, channels.length));
        final marks = 'channel IN (${List.filled(part.length, '?').join(', ')})';
        // Roots and parents older than the reply window go even when their
        // blocks stay: no new reply can reference them.
        await txn.rawDelete(
          'DELETE FROM thread_refs WHERE $marks AND ts < ? AND NOT EXISTS ('
          'SELECT 1 FROM pins p WHERE p.channel = thread_refs.channel '
          'AND p.start_ts <= thread_refs.ts AND p.end_ts >= thread_refs.ts)',
          [...part, threadCutoff],
        );
        await txn.rawDelete(
          'DELETE FROM ref_ids WHERE $marks AND ts < ? AND NOT EXISTS ('
          'SELECT 1 FROM pins p WHERE p.channel = ref_ids.channel '
          'AND p.start_ts <= ref_ids.ts AND p.end_ts >= ref_ids.ts)',
          [...part, threadCutoff],
        );
      }
    });
  }

  /// Deletes blocks, minute counts, moderation and ended broadcasts older
  /// than [retention] relative to [now], then each channel's oldest blocks
  /// past [channelCapBytes]. Reply roots, reply parents and dead previews
  /// older than the reply window prune earlier: the composer closes threads
  /// past it, so no new reply can reference them. Pinned ranges stay and do
  /// not count toward the cap. Open broadcasts stay open until a poll
  /// records their end. Returns blocks deleted.
  Future<int> prune(DateTime now) async {
    final cutoff = now.toUtc().subtract(retention).millisecondsSinceEpoch;
    final threadCutoff = now.toUtc().subtract(threadReplyWindow).millisecondsSinceEpoch;
    final cap = channelCapBytes;
    // Thread refs and reply parents age out on their own clock even when no
    // block is past retention.
    await _pruneThreads(threadCutoff);
    // With nothing past the cutoff the deletes only scan minute_counts,
    // seconds on a large archive. One index seek answers.
    final stale = await _db.rawQuery('SELECT 1 FROM blocks WHERE end_ts < ? LIMIT 1', [cutoff]);
    if (stale.isEmpty && cap == null) {
      // Only broadcasts outlive their chat, so those rows age out even when
      // no block is old. The deletes below would scan seconds for nothing.
      await _db.rawDelete('DELETE FROM streams WHERE ended_at < ? AND NOT EXISTS ($_pinnedStream)', [cutoff]);
      return 0;
    }
    final minuteCutoff = cutoff ~/ 60000;
    return _db.transaction((txn) async {
      var deleted = 0;
      if (stale.isNotEmpty) {
        // Only these channels can hold rows past the cutoff, and leading
        // with the channel lets each index seek instead of scanning. A block
        // starting before the cutoff can hold older refs and minutes.
        final channels = [
          for (final r in await txn.rawQuery('SELECT DISTINCT channel FROM blocks WHERE start_ts < ?', [cutoff]))
            r['channel']! as String,
        ];
        // SQLite caps bound parameters; stay well under it.
        for (var i = 0; i < channels.length; i += 500) {
          final part = channels.sublist(i, min(i + 500, channels.length));
          final marks = 'channel IN (${List.filled(part.length, '?').join(', ')})';
          deleted += await txn.rawDelete(
            'DELETE FROM blocks WHERE $marks AND end_ts < ? '
            'AND NOT EXISTS ($_pinnedBlock)',
            [...part, cutoff],
          );
          // Kept days keep their threads too, as the rows below do.
          await txn.rawDelete(
            'DELETE FROM minute_counts WHERE $marks AND minute < ? '
            'AND NOT EXISTS ('
            'SELECT 1 FROM pins p WHERE p.channel = minute_counts.channel '
            'AND p.start_ts <= minute_counts.minute * 60000 + 59999 '
            'AND p.end_ts >= minute_counts.minute * 60000)',
            [...part, minuteCutoff],
          );
          await txn.rawDelete(
            'DELETE FROM moderation WHERE $marks AND to_ts < ? '
            'AND NOT EXISTS ('
            'SELECT 1 FROM pins p WHERE p.channel = moderation.channel '
            'AND p.start_ts <= moderation.to_ts AND p.end_ts >= moderation.from_ts)',
            [...part, cutoff],
          );
        }
      }
      // Broadcasts outlive their chat in a quiet channel, so they prune even
      // when no block is old.
      await txn.rawDelete('DELETE FROM streams WHERE ended_at < ? AND NOT EXISTS ($_pinnedStream)', [cutoff]);
      if (deleted > 0) {
        // Refs of deleted blocks go too, so the thread index never names a
        // block that is gone. Deleted blocks also invalidate cached search
        // candidates, which name them by id.
        await txn.rawDelete(
          'DELETE FROM thread_refs WHERE NOT EXISTS (SELECT 1 FROM blocks b WHERE b.id = thread_refs.block_id)',
        );
        await txn.rawDelete(
          'DELETE FROM ref_ids WHERE NOT EXISTS (SELECT 1 FROM blocks b WHERE b.id = ref_ids.block_id)',
        );
        _invalidateSearch();
      }
      if (cap == null) return deleted;
      // Kept days are the user's own and never count toward the cap.
      final over = await txn.rawQuery(
        'SELECT channel FROM blocks WHERE NOT EXISTS ($_pinnedBlock) '
        'GROUP BY channel HAVING SUM(length(data)) > ?',
        [cap],
      );
      for (final row in over) {
        final channel = row['channel'] as String;
        final blocks = await txn.rawQuery(
          'SELECT id, length(data) AS size FROM blocks '
          'WHERE channel = ? AND NOT EXISTS ($_pinnedBlock) '
          'ORDER BY end_ts DESC',
          [channel],
        );
        var kept = 0;
        final drop = <int>[];
        for (final b in blocks) {
          kept += b['size'] as int;
          if (kept > cap) drop.add(b['id'] as int);
        }
        for (var i = 0; i < drop.length; i += 500) {
          final ids = drop.skip(i).take(500).toList();
          deleted += await txn.rawDelete('DELETE FROM blocks WHERE id IN (${ids.join(',')})');
          // A dropped block's refs go with it, so no lookup meets a dead id.
          await txn.rawDelete(
            'DELETE FROM thread_refs WHERE channel = ? AND block_id IN '
            '(${ids.join(',')})',
            [channel],
          );
          await txn.rawDelete(
            'DELETE FROM ref_ids WHERE channel = ? AND block_id IN '
            '(${ids.join(',')})',
            [channel],
          );
        }
        // The rail shows no activity older than the rows that remain, kept
        // days aside.
        await txn.rawDelete(
          'DELETE FROM minute_counts WHERE channel = ? AND minute < ('
          'SELECT min(start_ts) / 60000 FROM blocks WHERE channel = ? '
          'AND NOT EXISTS ($_pinnedBlock)'
          ') AND NOT EXISTS (SELECT 1 FROM pins p WHERE p.channel = ? '
          'AND p.start_ts <= minute_counts.minute * 60000 + 59999 '
          'AND p.end_ts >= minute_counts.minute * 60000)',
          [channel, channel, channel],
        );
      }
      return deleted;
    });
  }

  /// Drops observations older than [retention], except each set's newest full
  /// snapshot and the rows after it, which a delta replays from. Returns rows
  /// deleted.
  Future<int> pruneObservations(DateTime now) async {
    final cutoff = now.toUtc().subtract(retention).millisecondsSinceEpoch;
    return _db.rawDelete(
      'DELETE FROM observations WHERE at_ms < ? AND at_ms < ('
      'SELECT MAX(o.at_ms) FROM observations o '
      'WHERE o.kind = observations.kind AND o.scope = observations.scope '
      'AND o.source = observations.source AND o.full = 1)',
      [cutoff],
    );
  }
}

/// Rebuilds the user tables from joined table strings, each entry at its
/// saved id.
UserTables parseJoinedTables(List<String> users, List<String> looks, List<String> states) {
  Iterable<List<String>> rows(List<String> joined) => [
    for (final g in joined)
      for (final row in g.split('\u001e')) row.split('\u001f'),
  ];

  final t = UserTables();
  for (final r in rows(users)) {
    t.putWho(int.parse(r[0]), Who(userId: r[1], login: r[2], displayName: r[4] == '1' ? null : r[3]));
  }
  for (final r in rows(looks)) {
    final extra = r[4];
    t.putLook(
      int.parse(r[0]),
      Look(
        color: r[2] == '1' ? null : r[1],
        badges: r[3],
        extra: extra.isEmpty
            ? const []
            : [for (final pair in jsonDecode(extra) as List) ((pair as List)[0] as String, pair[1] as String)],
      ),
    );
  }
  for (final r in rows(states)) {
    t.putState(int.parse(r[0]), int.parse(r[1]), int.parse(r[2]));
  }
  return t;
}

/// One compacted block: its bytes plus the reply roots its rows name.
typedef MergedBlock = ({Uint8List? data, Map<String, ThreadRootRef> refs});

/// The index lists one merged block inherits from its sources, null where a
/// source has none.
typedef _MergedIndex = ({Uint8List? words, Uint8List? senders, Uint8List? states});

/// Each group of packed blocks merged into one block in the given order, or
/// null for a group with a block that fails to decode.
List<MergedBlock> mergeBlocks(List<List<Uint8List>> groups) => [
  for (final g in groups)
    () {
      try {
        final rows = [for (final b in g) ...ArchiveBlock.decode(b)];
        return (data: ArchiveBlock.encode(rows), refs: replyRoots(rows));
      } on ArchiveFormatException {
        return (data: null, refs: const <String, ThreadRootRef>{});
      }
    }(),
];

/// A block's reply roots, or none when it fails to decode.
Map<String, ThreadRootRef> blockThreadRefs(Uint8List data) {
  try {
    return replyRoots(ArchiveBlock.decode(data));
  } on ArchiveFormatException {
    return const {};
  }
}

/// A block's reply roots plus the row index of each root naming one of its
/// own rows, or empties when it fails to decode. Backfill indexes both in
/// one pass over the block.
({Map<String, ThreadRootRef> refs, Map<String, int> rows}) blockThreadRefsAndRows(Uint8List data) {
  try {
    final rows = ArchiveBlock.decode(data);
    final refs = replyRoots(rows);
    return (
      refs: refs,
      rows: {
        for (var i = 0; i < rows.length; i++)
          if (rows[i].messageId case final id? when refs.containsKey(id)) id: i,
      },
    );
  } on ArchiveFormatException {
    return (refs: const <String, ThreadRootRef>{}, rows: const <String, int>{});
  }
}

/// Message ids in [keyset] with their row index, per block; a damaged block
/// yields none. The store and the migration locate referenced messages with
/// it, so stripping keeps exactly those rows.
List<List<(String, int)>> blockRefRows(List<Uint8List> blocks, Set<String> keyset) => [
  for (final b in blocks)
    () {
      try {
        final rows = ArchiveBlock.decode(b);
        return [
          for (var i = 0; i < rows.length; i++)
            if (rows[i].messageId case final id? when keyset.contains(id)) (id, i),
        ];
      } on ArchiveFormatException {
        return const <(String, int)>[];
      }
    }(),
];

/// The thread root each reply in [rows] answers (its parent when the root is
/// missing), with the time of the newest reply to it and the reply count.
/// Roots keep their ids so archived threads still group; a reply carries its
/// parent's name and text itself.
Map<String, ThreadRootRef> replyRoots(Iterable<ArchiveRow> rows) {
  final out = <String, ThreadRootRef>{};
  for (final r in rows) {
    final root = r.threadRootId ?? r.replyParentId;
    if (root == null) continue;
    final ts = r.timestampMs;
    final held = out[root];
    // Only a direct reply carries the root's own author and text, and rows
    // are oldest first, so the first one wins.
    final direct = r.replyParentId == root;
    out[root] = (
      ts: held == null || ts > held.ts ? ts : held.ts,
      count: (held?.count ?? 0) + 1,
      author: (held?.author.isNotEmpty ?? false) ? held!.author : (direct ? r.replyToUser ?? '' : ''),
      preview: (held?.preview.isNotEmpty ?? false) ? held!.preview : (direct ? r.replyToText ?? '' : ''),
    );
  }
  return out;
}

/// Each block re-packed keeping only protected message ids: a row stays when
/// its index is in [keepRows] or its id names a live thread in [keepUuids].
/// Shared-chat source ids always drop. Null for a damaged block.
List<Uint8List?> stripBlocks(List<Uint8List> blocks, List<Set<int>> keepRows, Set<String> keepUuids) => [
  for (var k = 0; k < blocks.length; k++)
    () {
      try {
        final decoded = ArchiveBlock.decode(blocks[k]);
        final keepIdx = keepRows[k];
        return ArchiveBlock.encode([
          for (var i = 0; i < decoded.length; i++)
            decoded[i].withoutIds(keep: keepIdx.contains(i) || keepUuids.contains(decoded[i].messageId)),
        ]);
      } on ArchiveFormatException {
        return null;
      }
    }(),
];

/// Each block re-packed with [edits] applied: rows to remove are dropped, rows
/// to delete get the flag. Returns the new bytes (null when unchanged or
/// damaged), the edit ids the block matched, removed rows per epoch minute,
/// the dropped rows' indices, and the reply roots the remaining rows name.
List<
  ({
    Uint8List? data,
    Set<String> applied,
    Map<int, int> removedMinutes,
    List<int> removedIdx,
    Map<String, ThreadRootRef> refs,
  })
>
bakeBlocks(List<Uint8List> blocks, Map<String, ArchiveEdit> edits) => [
  for (final b in blocks)
    () {
      try {
        final rows = <ArchiveRow>[];
        final applied = <String>{};
        final removedMinutes = <int, int>{};
        final removedIdx = <int>[];
        var i = 0;
        for (final r in ArchiveBlock.decode(b)) {
          final id = r.messageId;
          final edit = id == null ? null : edits[id];
          if (edit == null) {
            rows.add(r);
          } else if (edit == ArchiveEdit.remove) {
            applied.add(id!);
            removedIdx.add(i);
            final minute = r.timestampMs ~/ 60000;
            removedMinutes.update(minute, (n) => n + 1, ifAbsent: () => 1);
          } else {
            applied.add(id!);
            rows.add(r.asDeleted());
          }
          i++;
        }
        if (applied.isEmpty) {
          return (
            data: null,
            applied: applied,
            removedMinutes: const <int, int>{},
            removedIdx: const <int>[],
            refs: const <String, ThreadRootRef>{},
          );
        }
        return (
          data: ArchiveBlock.encode(rows),
          applied: applied,
          removedMinutes: removedMinutes,
          removedIdx: removedIdx,
          refs: replyRoots(rows),
        );
      } on ArchiveFormatException {
        return (
          data: null,
          applied: <String>{},
          removedMinutes: const <int, int>{},
          removedIdx: const <int>[],
          refs: const <String, ThreadRootRef>{},
        );
      }
    }(),
];

/// The search vocabulary in memory: words interned to their ids.
class _Vocab {
  _Vocab();

  /// Rebuilds from stored runs. A run that overlaps one before it skips the
  /// overlap; a gap stays empty, so ids stay where they were.
  factory _Vocab.fromChunks(List<(int, Uint8List)> chunks) {
    final v = _Vocab();
    for (final (first, data) in chunks) {
      final run = decodeVocabChunk(data);
      for (var i = max(0, v.length - first); i < run.length; i++) {
        v.table.put(first + i, run[i]);
      }
    }
    return v;
  }

  final table = InternTable<String>();

  int get length => table.length;

  /// Words from id [first] on, a gap as empty.
  List<String> from(int first) => [for (var id = first; id < table.length; id++) table[id] ?? ''];

  /// Ids of [ws], adding the new ones.
  List<int> assign(Iterable<String> ws) => [for (final w in ws) table.intern(w)];

  /// Swaps in [words], ids by position; an empty word is a gap.
  void replaceWith(List<String> words) {
    table.reset([for (final w in words) w.isEmpty ? null : w]);
    _joined = null;
  }

  /// Drops words from id [length] on, after a write that added them failed.
  void truncate(int length) {
    table.truncate(length);
    _joined = null;
  }

  // Every word joined by newlines with each word's offset: one flat string
  // and one typed list cross to an isolate cheaply. Rebuilt when words
  // change.
  String? _joined;
  Int32List _starts = Int32List(0);

  /// [words] as a newline-joined string and each word's offset in it.
  (String, Int32List) joined() {
    var joined = _joined;
    if (joined == null || _starts.length != length) {
      final words = from(0);
      joined = _joined = words.join('\n');
      _starts = Int32List(words.length);
      var at = 0;
      for (var i = 0; i < words.length; i++) {
        _starts[i] = at;
        at += words[i].length + 1;
      }
    }
    return (joined, _starts);
  }
}

/// Per token (none holding a newline), the ids of the words in [joined]
/// (see [_Vocab.joined]) that contain it.
List<Set<int>> wordsContaining(String joined, Int32List starts, List<String> tokens) => [
  for (final t in tokens)
    () {
      final out = <int>{};
      // Match offsets grow, so the owning word only moves forward.
      var lo = 0;
      var p = joined.indexOf(t);
      while (p >= 0) {
        while (lo + 1 < starts.length && starts[lo + 1] <= p) {
          lo++;
        }
        out.add(lo);
        if (lo + 1 >= starts.length) break;
        p = joined.indexOf(t, starts[lo + 1]);
      }
      return out;
    }(),
];

/// Every word id the packed [lists] hold, ascending. A damaged list holds
/// none.
List<int> usedWords(List<Uint8List> lists) {
  final used = <int>{};
  for (final l in lists) {
    try {
      used.addAll(decodeWordList(l));
    } on ArchiveFormatException {
      continue;
    }
  }
  return used.toList()..sort();
}

/// [lists] with each id replaced by its index in [used] (ascending). A
/// damaged list comes back null, so indexing builds it again.
List<Uint8List?> renumberWords(List<Uint8List> lists, List<int> used) {
  final to = {for (var i = 0; i < used.length; i++) used[i]: i};
  return [
    for (final l in lists)
      () {
        try {
          return encodeWordList([for (final id in decodeWordList(l)) to[id]!]);
        } on ArchiveFormatException {
          return null;
        }
      }(),
  ];
}

/// Each block's distinct search words, the user states that wrote it, and
/// every user state its rows name; empty for a damaged one.
List<({Set<String> words, Set<int> states, Set<int> all})> blockWords(List<Uint8List> blocks) => [
  for (final b in blocks)
    () {
      try {
        final words = <String>{};
        final states = <int>{};
        final all = <int>{};
        for (final r in ArchiveBlock.decode(b)) {
          all.add(r.user);
          words.addAll(searchWords(r.text));
          if (!r.isSystem) states.add(r.user);
        }
        return (words: words, states: states, all: all);
      } on ArchiveFormatException {
        return (words: <String>{}, states: <int>{}, all: <int>{});
      }
    }(),
];

typedef _BlockIndex = ({
  String channel,
  Uint8List? wordsRaw,
  Int32List? words,
  Uint8List? sendersRaw,
  Int32List? senders,
});

/// Candidate blocks of one [ArchiveStore.searchBlocks] call: the rows, with
/// their decoded word and sender lists, and the generation, change counter
/// and query bounds they were read at.
typedef _SearchCache = ({
  String key,
  int gen,
  int version,
  List<({String channel, int id, int start, int end})> blocks,
  List<Int32List?> words,
  List<Int32List?> senders,
});

extension on Uint8List? {
  bool sameAs(Uint8List? other) {
    final a = this;
    if (a == null || other == null) return a == other;
    if (a.length != other.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != other[i]) return false;
    }
    return true;
  }
}

/// A block's word or sender list; null when missing or damaged, which
/// [matchBlocks] treats as a possible match.
Int32List? decodeIndexList(Uint8List? data) {
  if (data == null) return null;
  try {
    return Int32List.fromList(decodeWordList(data));
  } on ArchiveFormatException {
    return null;
  }
}

/// Whether each block may hold a match (see [ArchiveStore.searchBlocks]);
/// [wantSenders] is per block. A null list matches, so unindexed blocks are
/// searched.
List<bool> matchBlocks(
  List<Int32List?> words,
  List<Int32List?> senders,
  List<List<Set<int>>>? wantWords,
  List<Set<int>?> wantSenders, {
  bool both = false,
  List<List<Set<int>>>? wantSystem,
}) {
  // One bit per vocabulary id: a probe is a shift and a mask.
  Uint32List bits(Set<int> ids) {
    var top = 0;
    for (final i in ids) {
      if (i > top) top = i;
    }
    final b = Uint32List(ids.isEmpty ? 0 : (top >> 5) + 1);
    for (final i in ids) {
      b[i >> 5] |= 1 << (i & 31);
    }
    return b;
  }

  bool any(Int32List ids, Uint32List bits) {
    for (final i in ids) {
      final w = i >> 5;
      if (w < bits.length && bits[w] & (1 << (i & 31)) != 0) return true;
    }
    return false;
  }

  List<List<Uint32List>>? bitsOf(List<List<Set<int>>>? want) => want == null
      ? null
      : [
          for (final all in want) [for (final s in all) bits(s)],
        ];
  final textBits = bitsOf(wantWords);
  final systemBits = bitsOf(wantSystem);
  final senderBits = <Set<int>, Uint32List>{};

  bool hasWords(Int32List? list, List<List<Uint32List>>? want) =>
      want != null && (list == null || want.any((all) => all.every((b) => any(list, b))));

  bool bySender(int i) {
    final want = wantSenders[i];
    if (want == null) return false;
    final list = senders[i];
    return list == null || any(list, senderBits[want] ??= bits(want));
  }

  return [
    for (var i = 0; i < words.length; i++)
      if ((hasWords(words[i], textBits), bySender(i)) case (final byWords, final bySender))
        both ? byWords && bySender : byWords || bySender || hasWords(words[i], systemBits),
  ];
}

/// Releases [channel]'s cached tables after a leave. Declared here so the
/// writer can drop them without widening the store's public API.
Future<void> releaseChannelTables(ArchiveStore store, String channel) => store._forget(channel);
