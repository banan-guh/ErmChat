import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import '../archive/archive_block.dart';
import '../archive/archive_io.dart';
import '../archive/archive_row.dart';
import '../archive/archive_users.dart';
import '../archive/archive_words.dart';
import '../emotes/emote.dart';
import '../emotes/emote_canon.dart';
import '../models/twitch_message.dart';
import '../util/chat_search.dart';
import '../util/history_timeline.dart';
import '../util/log.dart';
import '../util/signal.dart';
import '../util/slow_trace.dart';
import 'archive_adapter.dart';
import 'archive_store.dart';
import 'set_history.dart';

/// One decoded block of the windowed list.
class ArchiveWindowBlock {
  const ArchiveWindowBlock({required this.key, required this.start, required this.end, required this.rows});

  final int key;
  final DateTime start;
  final DateTime end;

  /// Oldest first.
  final List<TwitchMessage> rows;
}

/// Rows per minute for the days waveforms.
class MinuteCount {
  const MinuteCount(this.minute, this.count);

  /// Start of the minute, UTC.
  final DateTime minute;
  final int count;
}

/// One row of the archive's thread index: a reply root, its newest activity
/// and reply count, and the root's own author and preview.
typedef ArchivedThreadRow = ({String rootId, DateTime lastActivity, int replyCount, String author, String preview});

/// Lowercased texts and sender states a row may match by (both when
/// [both]), text a system row must hold, the times (epoch ms, inclusive) it
/// must fall in, or the one thread root it must answer (see [decodeBlocks]).
typedef ArchiveRowFilter = ({
  List<String> texts,
  Set<int> states,
  bool both,
  String? system,
  int? fromMs,
  int? toMs,
  String? threadRoot,
});

/// Decodes packed blocks; a damaged block yields null instead of throwing.
Future<List<List<ArchiveRow>?>> decodeOffIsolate(List<Uint8List> blocks, ArchiveRowFilter? keep) =>
    Isolate.run(() => decodeBlocks(blocks, keep));

/// Rows of each block, or null for a damaged one. With [keep], only rows in
/// its times that it matches (see [ArchiveRowFilter]).
List<List<ArchiveRow>?> decodeBlocks(List<Uint8List> blocks, [ArchiveRowFilter? keep]) {
  final out = <List<ArchiveRow>?>[];
  for (final b in blocks) {
    try {
      final rows = ArchiveBlock.decode(b);
      if (keep == null) {
        out.add(rows);
      } else {
        final matched = <ArchiveRow>[];
        for (final r in rows) {
          if (_rowMatches(r, keep)) matched.add(r);
        }
        out.add(matched);
      }
    } on ArchiveFormatException {
      out.add(null);
    }
  }
  return out;
}

bool _rowMatches(ArchiveRow r, ArchiveRowFilter f) {
  if (f.threadRoot != null) {
    // The root row rides along so its color and badges reach the panel.
    final root = f.threadRoot;
    return r.messageId == root || (r.threadRootId ?? r.replyParentId) == root;
  }
  if (f.fromMs != null && r.timestampMs < f.fromMs!) return false;
  if (f.toMs != null && r.timestampMs > f.toMs!) return false;
  if (r.isSystem) {
    final system = f.system;
    return system != null && _containsLower(r.text, system);
  }
  final texts = f.texts;
  final states = f.states;
  if (f.both) {
    if (!states.contains(r.user)) return false;
    if (texts.isEmpty) return false;
    for (var i = 0; i < texts.length; i++) {
      if (_containsLower(r.text, texts[i])) return true;
    }
    return false;
  }
  if (states.contains(r.user)) return true;
  if (texts.isEmpty) return false;
  for (var i = 0; i < texts.length; i++) {
    if (_containsLower(r.text, texts[i])) return true;
  }
  return false;
}

/// Whether [haystack] holds [needle], which is already lowercase. ASCII
/// haystacks compare folded on the fly with no lowered copy. Anything else
/// uses the exact lowercase scan so Unicode matches never change.
bool _containsLower(String haystack, String needle) {
  if (needle.isEmpty) return true;
  for (var i = 0; i < needle.length; i++) {
    if (needle.codeUnitAt(i) >= 128) {
      return haystack.toLowerCase().contains(needle);
    }
  }
  final first = needle.codeUnitAt(0);
  outer:
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var h = haystack.codeUnitAt(i);
    if (h >= 128) {
      return haystack.toLowerCase().contains(needle);
    }
    if (h >= 65 && h <= 90) h += 32;
    if (h != first) continue;
    for (var j = 1; j < needle.length; j++) {
      var hj = haystack.codeUnitAt(i + j);
      if (hj >= 128) {
        return haystack.toLowerCase().contains(needle);
      }
      if (hj >= 65 && hj <= 90) hj += 32;
      if (hj != needle.codeUnitAt(j)) continue outer;
    }
    return true;
  }
  return false;
}

/// What an archive lookup decodes: blocks holding every word of one of
/// [texts] (as substrings of indexed words), or a row by a chatter
/// [sender] accepts; both when [both]. System rows holding [system] count
/// too.
class ArchiveTerms {
  const ArchiveTerms({this.texts = const [], this.sender, this.userId, this.both = false, this.system});

  /// Terms for [q] (see [ChatQuery]).
  factory ArchiveTerms.search(ChatQuery q) {
    final user = q.user;
    return ArchiveTerms(
      texts: [if (q.text.isNotEmpty) q.text],
      sender: user == null
          ? null
          : (login, displayName) => login.contains(user) || (displayName?.toLowerCase().contains(user) ?? false),
      both: !q.either && user != null && q.text.isNotEmpty,
      system: q.systemText,
    );
  }

  final List<String> texts;
  final bool Function(String login, String? displayName)? sender;

  /// A stable user id to match as well as [sender], so a renamed login keeps
  /// its rows.
  final String? userId;
  final bool both;
  final String? system;
}

/// Reads blocks from the archive, decodes them off the UI isolate, and
/// returns [TwitchMessage]s. A block that fails to decode is skipped.
class ArchiveReader {
  /// The pin kind of a kept day.
  static const dayPin = 'day';

  ArchiveReader(this._store, {this.decode = decodeOffIsolate, this.unsealed = _none, this.sets});

  static List<TwitchMessage> _none(String channel) => const [];

  /// Deletes recorded after rows were read, by channel, for readers that
  /// hold rows.
  final clears = ChatSignal<(String, HistoryClear)>();

  /// Stored emote definitions by channel, then key; one instance per key.
  /// Kept for the channels read most recently, since a reload is harmless.
  final Map<String, Map<String, Emote>> _defs = {};

  /// Channels whose definitions [_defs] keeps.
  static const _defsKept = 8;

  /// A broadcast started, ended, or reopened, in some channel.
  final streamsChanged = ChatVoidSignal();

  /// Rows the writer holds that no block has yet; reads include them so a
  /// row is never missing between the store and the live buffer.
  final List<TwitchMessage> Function(String channel) unsealed;

  final Future<ArchiveStore?> _store;

  /// The emote and badge sets over time that rows draw with; without it
  /// rows draw with today's.
  final SetHistory? sets;

  /// Emote ids 7TV confirmed gone this session; rows skip their tokens.
  Set<String> Function()? deadIds;

  /// Today's keyword rules, applied to each row's text as sent.
  void Function(TwitchMessage msg)? rewrite;

  /// Unpacks blocks, keeping only rows a filter allows (see
  /// [decodeBlocks]); off the UI isolate by default.
  final Future<List<List<ArchiveRow>?>> Function(List<Uint8List> blocks, ArchiveRowFilter? keep) decode;

  /// Runs [body] with the open store, or returns [fallback] when the archive
  /// never opened.
  Future<T> _with<T>(T fallback, Future<T> Function(ArchiveStore store) body) async {
    final store = await _store;
    if (store == null) return fallback;
    return body(store);
  }

  /// The newest [limit] rows of [channel], oldest first, for cold start.
  Future<List<TwitchMessage>> newestRows(String channel, int limit) => _with(const <TwitchMessage>[], (store) async {
    if (limit <= 0) {
      return const [];
    }
    final t = SlowTrace('newestRows $channel', limitMs: 300);
    final edits = await store.edits(channel);
    t.mark('edits');
    final blocks = await store.newestBlocks(channel, limit);
    t.mark('blocks', 'n=${blocks.length}');
    final decoded = await _decodeAll(channel, blocks, asHistory: true, edits: edits, sortRows: false);
    t.mark('decodeAll');
    final rows = [for (final b in decoded) ...b.rows];
    _sortStable(rows);
    final out = rows.length > limit ? rows.sublist(rows.length - limit) : rows;
    t.end('limit=$limit rows=${out.length}');
    return out;
  });

  /// Roots with a reply at or after [since] in [channel], most replies first.
  /// [author] and [preview] are the root's own, from its first direct reply.
  Future<List<ArchivedThreadRow>> recentThreads(String channel, DateTime since, {int limit = 50}) =>
      _with(const <ArchivedThreadRow>[], (store) async {
        return [
          for (final r in await store.recentThreads(channel, since, limit: limit))
            (
              rootId: r.rootId,
              lastActivity: DateTime.fromMillisecondsSinceEpoch(r.lastTs, isUtc: true),
              replyCount: r.replies,
              author: r.author,
              preview: r.preview,
            ),
        ];
      });

  /// Replies to [rootId] in [channel] from the blocks the thread index
  /// lists, oldest first. The root row joins when its block holds a reply.
  /// Damaged blocks are skipped.
  Future<List<TwitchMessage>> threadRows(String channel, String rootId) =>
      _with(const <TwitchMessage>[], (store) async {
        final keys = await store.threadBlocks(channel, rootId);
        if (keys.isEmpty) return const [];
        final edits = await store.edits(channel);
        final blocks = await store.blocksByKey(keys);
        final out = <TwitchMessage>[];
        for (final b in await _decodeAll(
          channel,
          blocks,
          edits: edits,
          sortRows: false,
          keep: (
            texts: const [],
            states: const <int>{},
            both: false,
            system: null,
            fromMs: null,
            toMs: null,
            threadRoot: rootId,
          ),
        )) {
          out.addAll(b.rows);
        }
        _sortStable(out);
        return out;
      });

  /// The archived name color of [login] in [channel], or null when the
  /// archive holds none.
  Future<String?> colorForLogin(String channel, String login) =>
      _with(null, (store) => store.colorForLogin(channel, login));

  /// Blocks around [time]: [before] older, the anchor, [after] newer.
  Future<List<ArchiveWindowBlock>> blocksAround(
    String channel,
    DateTime time, {
    required int before,
    required int after,
  }) => _with(const <ArchiveWindowBlock>[], (store) async {
    final edits = await store.edits(channel);
    final blocks = await store.blocksAround(channel, time.millisecondsSinceEpoch, before, after);
    return _decodeAll(channel, blocks, edits: edits);
  });

  /// Rows of every block at [time] plus [before] blocks older and [after]
  /// newer, oldest first, cut to the range those blocks cover completely
  /// (see [ArchiveStore.blocksNear]).
  Future<List<TwitchMessage>> rowsNear(String channel, DateTime time, {required int before, required int after}) =>
      _with(const <TwitchMessage>[], (store) async {
        final t = SlowTrace('rowsNear $channel', limitMs: 300);
        final edits = await store.edits(channel);
        t.mark('edits');
        final near = await store.blocksNear(channel, time.millisecondsSinceEpoch, before, after);
        t.mark('blocksNear', 'n=${near.blocks.length}');
        final at = time.millisecondsSinceEpoch;
        // With nothing asked for on a side, the read stops at [time] there.
        final floor = before > 0 ? near.floorTs : at - 1;
        final ceil = after > 0 ? near.ceilTs : at + 1;
        bool inRange(TwitchMessage m) {
          final ts = m.timestamp.millisecondsSinceEpoch;
          return (floor == null || ts > floor) && (ceil == null || ts < ceil);
        }

        final decoded = await _decodeAll(channel, near.blocks, edits: edits, sortRows: false);
        t.mark('decodeAll');
        final rows = [
          for (final b in decoded)
            for (final m in b.rows)
              if (inRange(m)) m,
          for (final m in unsealed(channel))
            if (inRange(m)) m,
        ];
        _sortStable(rows);
        t.end('before=$before after=$after rows=${rows.length}');
        return rows;
      });

  Future<ArchiveWindowBlock?> blockAt(String channel, int blockKey) => _with(null, (store) async {
    final edits = await store.edits(channel);
    final block = await store.blockAt(channel, blockKey);
    if (block == null) {
      return null;
    }
    final decoded = await _decodeAll(channel, [block], edits: edits);
    return decoded.isEmpty ? null : decoded.first;
  });

  /// Buckets of [per] with rows between [from] and [to], oldest first.
  Future<List<MinuteCount>> minuteCounts(
    String channel,
    DateTime from,
    DateTime to, {
    Duration per = const Duration(minutes: 1),
  }) => _with(const <MinuteCount>[], (store) async {
    final counts = await store.minuteCounts(
      channel,
      from.millisecondsSinceEpoch ~/ 60000,
      to.millisecondsSinceEpoch ~/ 60000,
      per: per.inMinutes,
    );
    return [
      for (final c in counts) MinuteCount(DateTime.fromMillisecondsSinceEpoch(c.minute * 60000, isUtc: true), c.count),
    ];
  });

  /// Broadcasts still live or ended at or after [from], oldest first. A live
  /// one ends at [now].
  Future<List<HistoryStream>> streams(String channel, DateTime from, DateTime now) =>
      _with(const <HistoryStream>[], (store) async {
        final rows = await store.streams(channel, from.millisecondsSinceEpoch);
        DateTime at(int ms) => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
        return [
          for (final r in rows)
            HistoryStream(
              id: r.id,
              start: at(r.startedTs),
              end: r.endedTs == null ? now : at(r.endedTs!),
              title: r.title ?? '',
              game: r.game ?? '',
              live: r.endedTs == null,
              vodId: r.vodId,
            ),
        ];
      });

  /// Starts of [channel]'s kept days (see `Archive.setDayKept`).
  Future<Set<DateTime>> keptDays(String channel) => _with(const <DateTime>{}, (store) async {
    return {
      for (final p in await store.pins(channel))
        if (p.kind == dayPin) DateTime.fromMillisecondsSinceEpoch(p.startTs, isUtc: true),
    };
  });

  Future<List<ArchiveWindowBlock>> _decodeAll(
    String channel,
    List<StoredBlock> blocks, {
    bool asHistory = false,
    ArchiveRowFilter? keep,
    Map<String, ArchiveEdit>? edits,
    ChannelSets? loadedSets,
    // False when the caller sorts the joined rows anyway; the joined stable
    // sort keeps ties in the same order.
    bool sortRows = true,
    // Moderation already read for these blocks, sparing a query.
    List<({String? login, int fromTs, int toTs, int? atTs})>? moderation,
  }) async {
    if (blocks.isEmpty) {
      return const [];
    }
    final t = SlowTrace('decodeAll $channel', limitMs: 250);
    final store = (await _store)!;
    final data = [for (final b in blocks) b.data];
    final decoded = await decode(data, keep);
    t.mark('decode', 'rows=${decoded.fold<int>(0, (n, b) => n + (b?.length ?? 0))}');
    // Only the users this read names; loading a busy channel's whole table
    // here would hold the first rows for seconds.
    final cached = store.cachedTables(channel);
    final stateIds = <int>{
      for (final rows in decoded)
        for (final r in rows ?? const <ArchiveRow>[]) r.user,
    };
    final tables = cached ?? await store.tablesFor(channel, stateIds);
    t.mark('tables', '${cached != null ? 'cached' : 'partial'} states=${stateIds.length}');
    store.noteRead(channel);
    final adapter = ArchiveAdapter(tables);
    var lo = blocks.first.startTs;
    var hi = blocks.first.endTs;
    for (final b in blocks) {
      if (b.startTs < lo) lo = b.startTs;
      if (b.endTs > hi) hi = b.endTs;
    }
    // Ranges per login (null = whole chat), so a channel with many bans
    // checks each row against its own sender's ranges only.
    final cleared = <String?, List<({int fromTs, int toTs, int? atTs})>>{};
    for (final c in moderation ?? await store.moderation(channel, lo, hi)) {
      (cleared[c.login] ??= []).add((fromTs: c.fromTs, toTs: c.toTs, atTs: c.atTs));
    }
    t.mark('moderation', 'logins=${cleared.length}');
    final all = cleared[null] ?? const [];
    final defs = await _defsFor(channel, decoded);
    t.mark('defs', 'keys=${defs.length}');
    final drawn = loadedSets ?? await sets?.load(channel);
    t.mark('sets', drawn == null ? 'none' : 'loaded');
    final pending = edits ?? await store.edits(channel);
    t.mark('edits', 'n=${pending.length}');
    final dead = deadIds?.call();
    final out = <ArchiveWindowBlock>[];
    for (var i = 0; i < blocks.length; i++) {
      final rows = decoded[i];
      final b = blocks[i];
      if (rows == null) {
        logDebug('[ArchiveReader] skipped damaged block ${b.key}');
        continue;
      }
      final messages = <TwitchMessage>[];
      for (final r in rows) {
        final edit = r.messageId == null ? null : pending[r.messageId];
        if (edit == ArchiveEdit.remove) continue;
        final m = adapter.fromRow(r, channel, asHistory: asHistory, defs: defs, sets: drawn, rewrite: rewrite);
        _dropDeadTokens(m, dead);
        // The reconnect grey marks a catch-up in the session it happened.
        m.isBackfill = false;
        if (edit == ArchiveEdit.deleted) m.deleted = true;
        if (!m.isSystem && !m.deleted && cleared.isNotEmpty) {
          final ts = m.timestamp.millisecondsSinceEpoch;
          ({int fromTs, int toTs, int? atTs})? c;
          final mine = cleared[m.login];
          if (mine != null) {
            for (final range in mine) {
              if (range.fromTs <= ts && ts <= range.toTs) {
                c = range;
                break;
              }
            }
          }
          if (c == null) {
            for (final range in all) {
              if (range.fromTs <= ts && ts <= range.toTs) {
                c = range;
                break;
              }
            }
          }
          if (c != null) {
            m.deleted = true;
            // A range from before action times were kept ends at the action.
            m.deletedAt = DateTime.fromMillisecondsSinceEpoch(c.atTs ?? c.toTs, isUtc: true);
          }
        }
        messages.add(m);
      }
      if (sortRows) _sortStable(messages);
      out.add(
        ArchiveWindowBlock(
          key: b.key,
          start: DateTime.fromMillisecondsSinceEpoch(b.startTs, isUtc: true),
          end: DateTime.fromMillisecondsSinceEpoch(b.endTs, isUtc: true),
          rows: messages,
        ),
      );
    }
    var total = 0;
    for (final b in out) {
      total += b.rows.length;
    }
    if (debugLogEnabled) {
      JankLog.note('archive decode $channel $total rows');
    }
    t.end('blocks=${blocks.length} rows=${out.length}');
    return out;
  }

  /// Drops tokens whose emote 7TV confirmed gone. The row keeps its text.
  void _dropDeadTokens(TwitchMessage m, Set<String>? dead) {
    final tokens = m.emoteTokens;
    if (dead == null || dead.isEmpty || tokens == null || tokens.isEmpty) {
      return;
    }
    final kept = [
      for (final t in tokens)
        if (!dead.contains(t.emote?.id)) t,
    ];
    if (kept.length != tokens.length) m.emoteTokens = kept;
  }

  /// The emote definitions [decoded] rows reference, read once per key.
  Future<Map<String, Emote>> _defsFor(String channel, List<List<ArchiveRow>?> decoded) async {
    final cache = _defs.remove(channel) ?? <String, Emote>{};
    _defs[channel] = cache;
    if (_defs.length > _defsKept) _defs.remove(_defs.keys.first);
    final missing = <String>{
      for (final rows in decoded)
        for (final r in rows ?? const <ArchiveRow>[])
          for (final t in r.tokens)
            if (!cache.containsKey(t.key)) t.key,
    };
    if (missing.isEmpty) return cache;
    final store = (await _store)!;
    for (final MapEntry(:key, :value) in (await store.emoteDefs(channel, missing)).entries) {
      try {
        final parsed = Emote.fromJson(jsonDecode(value) as Map<String, dynamic>);
        // Reuse the live definition when it matches. A miss keeps the
        // stored one without touching the canon, so rows keep their own art.
        cache[key] = EmoteCanon.find(parsed) ?? parsed;
      } on Object catch (e) {
        logDebug('[ArchiveReader] bad emote def $key: $e');
      }
    }
    return cache;
  }

  /// Messages of [channel] matching [query] in [scope] (see [ChatQuery]),
  /// at most [limit]. Newest first, older than
  /// [before] when given; with [after], the oldest at or after it. Only
  /// blocks the index allows are decoded.
  Future<List<TwitchMessage>> search(
    String channel,
    String query, {
    ChatSearchScope scope = ChatSearchScope.messages,
    int limit = 100,
    DateTime? before,
    DateTime? after,
  }) {
    final q = ChatQuery.parse(query, scope);
    if (q.isEmpty) return Future.value(const []);
    return find(ArchiveTerms.search(q), q.matches, channels: [channel], limit: limit, before: before, after: after);
  }

  /// Rows by [login] (exact, case-insensitive) in [channel], newest first;
  /// older than [before] when given. A [userId] match joins the login match,
  /// so a renamed chatter keeps their history.
  Future<List<TwitchMessage>> userRows(
    String channel,
    String login, {
    String? userId,
    int limit = 50,
    DateTime? before,
  }) {
    final want = login.toLowerCase();
    return find(
      ArchiveTerms(sender: (l, _) => l == want, userId: userId),
      (m) => !m.isSystem && (m.login == want || (userId != null && m.userId == userId)),
      channels: [channel],
      limit: limit,
      before: before,
    );
  }

  /// Frees what searches keep between keystrokes, once search closes.
  Future<void> endSearch() async => (await _store)?.dropSearchIndex();

  /// Rows passing [test] in [channels] (every archived channel when null),
  /// at most [limit], newest first; older than [before] when given, with
  /// [after] the oldest at or after it. Only blocks [terms] allows are
  /// decoded, nearest the start point first.
  Future<List<TwitchMessage>> find(
    ArchiveTerms terms,
    bool Function(TwitchMessage m) test, {
    List<String>? channels,
    int limit = 100,
    DateTime? before,
    DateTime? after,
  }) => _with(const <TwitchMessage>[], (store) async {
    if (limit <= 0) return const [];
    final beforeMs = before?.millisecondsSinceEpoch;
    final afterMs = after?.millisecondsSinceEpoch;
    bool hit(TwitchMessage m) {
      final t = m.timestamp.millisecondsSinceEpoch;
      return (beforeMs == null || t < beforeMs) && (afterMs == null || t >= afterMs) && test(m);
    }

    final names = channels ?? await store.channels();
    final out = <TwitchMessage>[
      for (final c in names)
        for (final m in unsealed(c))
          if (hit(m)) m,
    ];
    final blocks = [...await _candidates(store, names, terms, beforeTs: beforeMs, afterTs: afterMs)];
    final forward = after != null;
    final lastMs = beforeMs == null ? null : beforeMs - 1;
    blocks.sort(forward ? (a, b) => a.start.compareTo(b.start) : (a, b) => b.end.compareTo(a.end));
    // The [limit]th match from the start point; a block starting past it
    // holds nothing nearer.
    int? edge() {
      if (out.length < limit) return null;
      final ts = [for (final m in out) m.timestamp.millisecondsSinceEpoch]..sort();
      return forward ? ts[limit - 1] : ts[ts.length - limit];
    }

    // Batches grow from one block, so a common word stops early and a rare
    // one soon reads eight at a time.
    final filters = <String, ArchiveRowFilter>{};
    // One set and edit read per channel per find: every batch decodes the
    // same channel.
    final setLoads = <String, ChannelSets?>{};
    final editLoads = <String, Map<String, ArchiveEdit>>{};
    // One moderation read per channel per find: batches cover parts of the
    // same span, so the union read serves them all.
    final modRanges = <String, ({int lo, int hi})>{};
    for (final b in blocks) {
      final r = modRanges[b.channel];
      modRanges[b.channel] = r == null ? (lo: b.start, hi: b.end) : (lo: min(r.lo, b.start), hi: max(r.hi, b.end));
    }
    final mods = <String, List<({String? login, int fromTs, int toTs, int? atTs})>>{};
    for (final e in modRanges.entries) {
      mods[e.key] = await store.moderation(e.key, e.value.lo, e.value.hi);
    }
    for (var i = 0, n = 1; i < blocks.length; i += n, n = min(n * 2, 8)) {
      final e = edge();
      if (e != null && (forward ? blocks[i].start > e : blocks[i].end < e)) {
        break;
      }
      final end = min(i + n, blocks.length);
      final batchChannels = <String>[];
      for (var j = i; j < end; j++) {
        final channel = blocks[j].channel;
        if (!batchChannels.contains(channel)) batchChannels.add(channel);
      }
      for (final c in batchChannels) {
        final edits = editLoads[c] ??= await store.edits(c);
        final ids = <int>[];
        for (var j = i; j < end; j++) {
          if (blocks[j].channel == c) ids.add(blocks[j].id);
        }
        final stored = await store.blocksByKey(ids);
        final f = filters[c] ??= await _filter(store, c, terms);
        if (!setLoads.containsKey(c)) setLoads[c] = await sets?.load(c);
        // Rows past the [limit]th match so far cannot make the page.
        final keep = (
          texts: f.texts,
          states: f.states,
          both: f.both,
          system: f.system,
          fromMs: forward ? afterMs : _bound(afterMs, e, max),
          toMs: forward ? _bound(lastMs, e, min) : lastMs,
          threadRoot: null,
        );
        for (final d in await _decodeAll(
          c,
          stored,
          keep: keep,
          edits: edits,
          loadedSets: setLoads[c],
          moderation: mods[c],
        )) {
          for (final m in d.rows) {
            if (hit(m)) out.add(m);
          }
        }
      }
    }
    // Unsealed rows can repeat a sealed one mid-seal.
    final seen = <String>{};
    final unique = [
      for (final m in out)
        if (m.messageId == null || seen.add(m.messageId!)) m,
    ]..sort((a, b) => b.timestamp.compareTo(a.timestamp));
    if (unique.length <= limit) return unique;
    return forward ? unique.sublist(unique.length - limit) : unique.sublist(0, limit);
  });

  static int? _bound(int? a, int? b, int Function(int, int) pick) => a == null ? b : (b == null ? a : pick(a, b));

  /// The row-level form of [terms] in [channel]: lowercased texts, and the
  /// sender states it accepts.
  Future<ArchiveRowFilter> _filter(ArchiveStore store, String channel, ArchiveTerms terms) async {
    final texts = [for (final t in terms.texts) t.toLowerCase()];
    final system = terms.system?.toLowerCase();
    if (terms.sender == null && terms.userId == null) {
      return (
        texts: texts,
        states: const <int>{},
        both: false,
        system: system,
        fromMs: null,
        toMs: null,
        threadRoot: null,
      );
    }
    final t = await store.tables(channel);
    final states = <int>{};
    for (final (id, s) in t.states.entries) {
      final w = t.whos[s.who];
      if (w != null && _acceptsSender(terms, w)) states.add(id);
    }
    return (fromMs: null, toMs: null, threadRoot: null, texts: texts, both: terms.both, system: system, states: states);
  }

  /// Whether [w] is a chatter [terms] looks for: the same user id, or a
  /// login/display name its [ArchiveTerms.sender] accepts.
  static bool _acceptsSender(ArchiveTerms terms, Who w) {
    final userId = terms.userId;
    if (userId != null && w.userId == userId) return true;
    final sender = terms.sender;
    if (sender == null) return false;
    return sender(w.login, w.displayName);
  }

  /// Blocks of [channels] that may hold rows [terms] looks for.
  Future<List<({String channel, int id, int start, int end})>> _candidates(
    ArchiveStore store,
    List<String> channels,
    ArchiveTerms terms, {
    int? beforeTs,
    int? afterTs,
  }) async {
    final textLists = <List<String>>[
      for (final text in terms.texts)
        if (searchWords(text).toSet().toList() case final t when t.isNotEmpty) t,
    ];
    final systemLists = <List<String>>[
      if (terms.system case final s?)
        if (searchWords(s).toSet().toList() case final t when t.isNotEmpty) t,
    ];
    // One vocabulary lookup covers every distinct token, so a search with
    // text and system terms crosses to an isolate once.
    final order = <String>[];
    final seen = <String>{};
    for (final t in [...textLists, ...systemLists]) {
      for (final token in t) {
        if (seen.add(token)) order.add(token);
      }
    }
    final byToken = <String, Set<int>>{};
    if (order.isNotEmpty) {
      final found = await store.wordIds(order);
      for (var i = 0; i < order.length; i++) {
        byToken[order[i]] = found[i];
      }
    }
    List<List<Set<int>>> setsOf(List<List<String>> lists) => [
      for (final t in lists) [for (final token in t) byToken[token]!],
    ];
    final words = setsOf(textLists);
    final system = setsOf(systemLists);
    final senders = <String, Set<int>>{};
    if (terms.sender != null || terms.userId != null) {
      for (final channel in channels) {
        final t = await store.tables(channel);
        final who = {
          for (final (id, w) in t.whos.entries)
            if (_acceptsSender(terms, w)) id,
        };
        if (who.isNotEmpty) senders[channel] = who;
      }
    }
    return store.searchBlocks(
      channels,
      words: words.isEmpty ? null : words,
      senders: senders,
      both: terms.both,
      system: system.isEmpty ? null : system,
      beforeTs: beforeTs,
      afterTs: afterTs,
    );
  }

  /// Sort by time, keeping arrival order for equal timestamps (List.sort is
  /// not stable). Zero or one row is already ordered.
  static void _sortStable(List<TwitchMessage> rows) {
    if (rows.length < 2) return;
    final order = [for (var i = 0; i < rows.length; i++) i];
    order.sort((a, b) {
      final c = rows[a].timestamp.compareTo(rows[b].timestamp);
      return c != 0 ? c : a.compareTo(b);
    });
    final sorted = [for (final i in order) rows[i]];
    rows.setAll(0, sorted);
  }
}
