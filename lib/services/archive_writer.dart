import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import '../archive/archive_block.dart';
import '../archive/archive_io.dart';
import '../archive/archive_row.dart';
import '../archive/archive_users.dart';
import '../archive/archive_words.dart';
import '../models/twitch_message.dart';
import '../util/log.dart';
import '../util/semaphore.dart';
import 'archive_adapter.dart';
import 'archive_store.dart';
import 'fake_chat_feed.dart';
import 'set_history.dart';

Future<Uint8List> encodeOffIsolate(List<ArchiveRow> rows) => Isolate.run(() => ArchiveBlock.encode(rows));

/// Message ids of each packed block, oldest block first; a damaged block
/// yields none.
List<List<String>> blockMessageIds(List<Uint8List> blocks) => [
  for (final b in blocks)
    () {
      try {
        return [for (final r in ArchiveBlock.decode(b)) ?r.messageId];
      } on ArchiveFormatException {
        return const <String>[];
      }
    }(),
];

class _Chan {
  UserTables? tables;
  Future<void>? loading;
  final waiting = <TwitchMessage>[];

  /// Rows refused while the tables loaded, so the log names the gap.
  int dropped = 0;
  final tail = <ArchiveRow>[];

  /// Messages of [tail], kept in step with it.
  final tailMsgs = <TwitchMessage>[];

  /// Rows of seals still writing, with the messages they hold.
  final sealing = <({List<ArchiveRow> rows, List<TwitchMessage> msgs})>[];

  /// The tail's messages plus those of seals still writing, oldest first.
  final unsealed = <TwitchMessage>[];

  /// Recent message ids (insertion ordered): the unsealed tail plus the
  /// newest sealed block, so a row arriving twice is stored once.
  final ids = <String>{};

  /// Emote definitions the tail uses that no seal has sent yet, as JSON by
  /// key, and the keys sent this session.
  final defs = <String, String>{};
  final sentDefs = <String>{};
  Timer? timer;
  Future<void> chain = Future.value();
}

/// Appends accepted messages to an in-memory tail per channel and seals the
/// tail into one block every [sealCount] rows or [sealAfter] after its first
/// row. Encoding runs off the UI isolate and each block is written in one
/// transaction with its minute counts. Nothing waits for lifecycle events: a
/// kill loses at most the unsealed tail.
class ArchiveWriter {
  ArchiveWriter(
    this._store, {
    this.sealCount = 256,
    this.sealAfter = const Duration(seconds: 30),
    this.createTimer = Timer.new,
    this.encode = encodeOffIsolate,
  }) {
    // Registered before any row arrives, so no upkeep misses one.
    _store.then((s) {
      s?.heldEdits = heldIds;
      s?.heldStates = heldStates;
      s?.writing = _writing;
    }, onError: (_) {});
  }

  /// Message ids remembered per channel for dedup.
  static const int idWindow = 4096;

  /// Tries per seal while the store reports its database locked, and the
  /// pause before the first retry, grown by that much each later one. A
  /// checkpoint or a reader's snapshot holds the write lock only briefly.
  static const int sealAttempts = 4;
  static const Duration sealBackoff = Duration(milliseconds: 100);

  /// Messages parked per channel while the user tables load. Past it new rows
  /// are dropped and logged, so a stalled open leaves a trace instead of
  /// growing the queue without limit.
  static const int maxWaiting = 1024;

  /// A cold load scans whole user tables and decodes recent ids off-isolate.
  /// Bound the whole operation so a channel fan-out cannot flood SQLite or
  /// isolate work at once.
  static const _maxLoads = 2;
  final _loadGate = Semaphore(_maxLoads);

  final Future<ArchiveStore?> _store;
  final int sealCount;
  final Duration sealAfter;

  /// Injectable so tests fire the seal timer by hand.
  final Timer Function(Duration, void Function()) createTimer;

  /// Packs one tail; off the UI isolate by default.
  final Future<Uint8List> Function(List<ArchiveRow> rows) encode;
  final Map<String, _Chan> _chans = {};

  /// Channels forgotten while their last seal still writes.
  final _leaving = <String, Future<void>>{};

  /// Store edits not yet written, in order.
  Future<void> _pending = Future.value();
  bool _disposed = false;
  bool _wiping = false;

  /// Queues [msg] for [channel]. Never throws and never blocks the caller.
  void add(String channel, TwitchMessage msg) {
    if (_disposed || _wiping || (!FakeChatFeed.archived && FakeChatFeed.owns(msg))) {
      return;
    }
    final c = _chans.putIfAbsent(channel, _Chan.new);
    if (c.tables == null) {
      if (c.waiting.length < maxWaiting) {
        c.waiting.add(msg);
      } else if (c.dropped++ == 0) {
        logDebug('[ArchiveWriter] $channel parked $maxWaiting rows, dropping');
      }
      _armLoad(channel, c);
      return;
    }
    _append(channel, c, msg);
  }

  Future<void>? _armLoad(String channel, _Chan c) {
    if (c.tables != null) return c.loading;
    if (c.waiting.isEmpty && c.loading == null) return null;
    return c.loading ??= _loadGate.withPermit(() => _load(channel, c));
  }

  /// Forgets [channel]: seals what it holds, then drops its user tables,
  /// dedup window and emote definitions. A rejoin loads them again, and
  /// upkeep keeps them until the seal lands.
  void forget(String channel) {
    final c = _chans.remove(channel);
    if (c == null) return;
    final loading = _armLoad(channel, c);
    final Future<void> chain;
    if (loading == null) {
      chain = _seal(channel, c);
    } else {
      final ready = c.chain.then((_) => loading);
      chain = ready.then((_) => _seal(channel, c));
    }
    _leaving[channel] = chain;
    chain.whenComplete(() {
      if (identical(_leaving[channel], chain)) _leaving.remove(channel);
      if (!_chans.containsKey(channel)) unawaited(_release(channel));
    });
  }

  /// Drops the store's copy of a left channel's tables once the seal lands.
  Future<void> _release(String channel) async {
    try {
      final store = await _store;
      if (store != null) await releaseChannelTables(store, channel);
    } catch (e) {
      logDebug('[ArchiveWriter] release failed for $channel: $e');
    }
  }

  /// Whether [channel]'s tables belong to the writer: it holds rows for the
  /// channel, or is sealing the last ones after a [forget].
  bool _writing(String channel) => _chans.containsKey(channel) || _leaving.containsKey(channel);

  Future<void> _load(String channel, _Chan c) async {
    try {
      final store = await _store;
      if (store == null) {
        c.waiting.clear();
        return;
      }
      final tables = await store.tables(channel);
      // Oldest first, so the dedup window keeps the newest ids. Decoding up
      // to [idWindow] rows is too much for the UI isolate.
      final blocks = await store.newestBlocks(channel, idWindow);
      final data = [for (final b in blocks.reversed) b.data];
      final ids = await Isolate.run(() => blockMessageIds(data));
      for (final part in ids) {
        c.ids.addAll(part);
      }
      while (c.ids.length > idWindow) {
        c.ids.remove(c.ids.first);
      }
      c.tables = tables;
      final queued = List.of(c.waiting);
      c.waiting.clear();
      for (final m in queued) {
        _append(channel, c, m);
      }
      if (c.dropped > 0) {
        logDebug('[ArchiveWriter] $channel dropped ${c.dropped} parked rows');
      }
    } catch (e) {
      logDebug('[ArchiveWriter] load failed for $channel: $e');
    } finally {
      c.loading = null;
    }
  }

  void _append(String channel, _Chan c, TwitchMessage msg) {
    final id = msg.messageId;
    if (id != null) {
      if (!c.ids.add(id)) {
        return;
      }
      if (c.ids.length > idWindow) {
        c.ids.remove(c.ids.first);
      }
    }
    c.tail.add(ArchiveAdapter(c.tables!).toRow(msg));
    c.tailMsgs.add(msg);
    for (final t in ArchiveAdapter.storedTokens(msg) ?? const []) {
      final key = SetHistory.emoteKey(t.emote!);
      if (c.sentDefs.contains(key) || c.defs.containsKey(key)) continue;
      c.defs[key] = jsonEncode(t.emote!.toJson());
    }
    c.unsealed.add(msg);
    if (c.tail.length >= sealCount) {
      _seal(channel, c);
    } else {
      c.timer ??= createTimer(sealAfter, () => _seal(channel, c));
    }
  }

  /// Records an edit of every id in [messageIds]. Ids the writer still holds
  /// change in place; the rest are written to the store in one transaction.
  Future<void> recordEdits(String channel, Iterable<String> messageIds, ArchiveEdit edit) {
    if (_disposed) return Future.value();
    final c = _chans[channel];
    final stored = <String>[];
    for (final id in messageIds) {
      if (!FakeChatFeed.archived && FakeChatFeed.ownsId(id)) continue;
      if (c != null && _applyEdit(c, id, edit)) continue;
      stored.add(id);
    }
    if (stored.isEmpty) return Future.value();
    return _pending = _pending.then((_) => _writeEdits(channel, stored, edit));
  }

  /// Message ids [channel] the writer still holds: parked or in a seal that has
  /// not committed. Upkeep must not clear a pending edit for one.
  Set<String> heldIds(String channel) {
    final c = _chans[channel];
    if (c == null) return const {};
    return {for (final m in c.waiting) ?m.messageId, for (final m in c.unsealed) ?m.messageId};
  }

  /// User states the unsealed rows of [channel] name. Pruning the user
  /// tables must keep them.
  Set<int> heldStates(String channel) {
    final c = _chans[channel];
    if (c == null) return const {};
    return {
      for (final r in c.tail) r.user,
      for (final s in c.sealing)
        for (final r in s.rows) r.user,
    };
  }

  /// [edit] on [messageId] in the unchanging tail. A row in a seal still
  /// writing is already sealed from this side, so the store takes that edit.
  bool _applyEdit(_Chan c, String messageId, ArchiveEdit edit) {
    if (c.tables == null) {
      for (var i = 0; i < c.waiting.length; i++) {
        if (c.waiting[i].messageId != messageId) continue;
        if (edit == ArchiveEdit.remove) {
          c.waiting.removeAt(i);
        } else {
          c.waiting[i].deleted = true;
        }
        return true;
      }
      return false;
    }
    for (var i = 0; i < c.tail.length; i++) {
      if (c.tail[i].messageId != messageId) continue;
      if (edit == ArchiveEdit.remove) {
        c.tail.removeAt(i);
        c.tailMsgs.removeAt(i);
        c.unsealed.removeWhere((m) => m.messageId == messageId);
      } else {
        c.tail[i] = c.tail[i].asDeleted();
        for (final m in c.unsealed) {
          if (m.messageId == messageId) m.deleted = true;
        }
      }
      return true;
    }
    return false;
  }

  Future<void> _writeEdits(String channel, List<String> messageIds, ArchiveEdit edit) async {
    try {
      final store = await _store;
      await store?.addEdits(channel, messageIds, edit);
    } catch (e) {
      logDebug('[ArchiveWriter] edits failed for $channel: $e');
    }
  }

  Future<void> _seal(String channel, _Chan c) {
    c.timer?.cancel();
    c.timer = null;
    if (c.tail.isEmpty) {
      return Future.value();
    }
    final rows = List.of(c.tail);
    final msgs = List.of(c.tailMsgs);
    c.tail.clear();
    c.tailMsgs.clear();
    final defs = Map.of(c.defs);
    c.sentDefs.addAll(defs.keys);
    c.defs.clear();
    final seal = (rows: rows, msgs: msgs);
    c.sealing.add(seal);
    c.chain = c.chain.then((_) async {
      final ok = await _write(channel, rows, defs);
      c.sealing.remove(seal);
      // Readable from the store now, or lost to a failed write. Lost rows
      // forget their ids and defs so a re-fetch stores them.
      if (!ok) {
        for (final m in msgs) {
          c.ids.remove(m.messageId);
        }
        c.sentDefs.removeAll(defs.keys);
      }
      c.unsealed.removeRange(0, msgs.length);
    });
    return c.chain;
  }

  /// Messages of [channel] not yet readable from the store, oldest first:
  /// parked, in the tail, or in a seal still writing.
  List<TwitchMessage> unsealed(String channel) {
    final c = _chans[channel];
    if (c == null) return const [];
    return [...c.waiting, ...c.unsealed];
  }

  Future<bool> _write(String channel, List<ArchiveRow> rows, Map<String, String> defs) async {
    try {
      final data = await encode(rows);
      final store = await _store;
      if (store == null) {
        return true;
      }
      final tables = await store.tables(channel);
      var start = rows.first.timestampMs;
      var end = start;
      final minutes = <int, int>{};
      final refs = replyRoots(rows);
      // Row index of each ref key naming a row of this block, so the store
      // records message locations without decoding the block it just packed.
      final refRows = {
        for (var i = 0; i < rows.length; i++)
          if (rows[i].messageId case final id? when refs.containsKey(id)) id: i,
      };
      for (final r in rows) {
        final t = r.timestampMs;
        if (t < start) start = t;
        if (t > end) end = t;
        minutes.update(t ~/ 60000, (n) => n + 1, ifAbsent: () => 1);
      }
      await _retryLocked(
        channel,
        () => store.appendBlock(
          channel: channel,
          startTs: start,
          endTs: end,
          count: rows.length,
          data: data,
          minutes: minutes,
          emoteDefs: defs,
          refs: refs,
          refRows: refRows,
          words: {for (final r in rows) ...searchWords(r.text)},
          senders: {
            for (final r in rows)
              if (!r.isSystem)
                if (tables.states[r.user] case final s?) s.who,
          },
          states: {for (final r in rows) r.user},
        ),
      );
      if (debugLogEnabled) {
        JankLog.note('archive seal $channel ${rows.length} rows');
      }
    } catch (e) {
      logDebug('[ArchiveWriter] seal failed for $channel: $e');
      return false;
    }
    try {
      await (await _store)?.pruneIfDue();
    } catch (e) {
      logDebug('[ArchiveWriter] prune failed for $channel: $e');
    }
    return true;
  }

  /// Runs [write] while the store reports its database locked, up to
  /// [sealAttempts] times. A locked write stored nothing, so a retry cannot
  /// duplicate the block. The pause goes through [createTimer], so a test
  /// fires the retry by hand.
  Future<void> _retryLocked(String channel, Future<void> Function() write) async {
    for (var attempt = 1; ; attempt++) {
      try {
        return await write();
      } catch (e) {
        if (attempt >= sealAttempts || !ArchiveStore.isLocked(e)) rethrow;
        logDebug('[ArchiveWriter] $channel locked, retry $attempt');
        final done = Completer<void>();
        createTimer(sealBackoff * attempt, done.complete);
        await done.future;
      }
    }
  }

  /// Completes when every load and queued seal has finished.
  Future<void> settled() async {
    for (final c in List.of(_chans.values)) {
      await c.loading;
      await c.chain;
    }
    for (final chain in List.of(_leaving.values)) {
      await chain;
    }
    await _pending;
  }

  /// Seals every tail now and waits for the writes.
  Future<void> flush() async {
    for (final e in List.of(_chans.entries)) {
      await _armLoad(e.key, e.value);
      if (e.value.tables == null && e.value.waiting.isNotEmpty) {
        await _armLoad(e.key, e.value);
      }
    }
    for (final e in _chans.entries) {
      _seal(e.key, e.value);
    }
    await settled();
  }

  /// Drops every tail and wipes the store once no write is in flight. Rows
  /// arriving meanwhile are dropped.
  Future<void> wipe() async {
    _wiping = true;
    try {
      for (final c in _chans.values) {
        c.timer?.cancel();
      }
      await settled();
      _chans.clear();
      await (await _store)?.wipe();
    } finally {
      _wiping = false;
    }
  }

  /// Seals what is pending, then closes the store.
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    await flush();
    _disposed = true;
    for (final c in _chans.values) {
      c.timer?.cancel();
    }
    await (await _store)?.close();
  }
}
