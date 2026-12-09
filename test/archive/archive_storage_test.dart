import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ermchat/archive/archive_block.dart';
import 'package:ermchat/archive/archive_row.dart';
import 'package:ermchat/archive/archive_users.dart';
import 'package:ermchat/archive/archive_words.dart';
import 'package:ermchat/archive/set_log.dart';
import 'package:ermchat/color_utils.dart';
import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/irc/decode/decoder.dart';
import 'package:ermchat/models/twitch_badge.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/services/archive_adapter.dart';
import 'package:ermchat/services/archive_history_source.dart';
import 'package:ermchat/services/archive_reader.dart';
import 'package:ermchat/services/archive_store.dart';
import 'package:ermchat/services/archive_writer.dart';
import 'package:ermchat/services/fake_chat_feed.dart';
import 'package:ermchat/services/set_history.dart';
import 'package:ermchat/util/chat_search.dart';
import 'package:ermchat/util/history_window.dart';
import 'package:ermchat/util/thread_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _channel = 'somechannel';
final _t0 = DateTime.utc(2026, 10, 1, 12);

class _ManualTimer implements Timer {
  _ManualTimer(this.callback);

  final void Function() callback;
  bool cancelled = false;
  bool fired = false;

  void fire() {
    fired = true;
    callback();
  }

  @override
  void cancel() => cancelled = true;

  @override
  bool get isActive => !cancelled && !fired;

  @override
  int get tick => fired ? 1 : 0;
}

/// Store seam for startup tests: each phase waits on an explicit gate, so no
/// test needs a timed delay or a real database load.
class _StartupStore implements ArchiveStore {
  _StartupStore({bool holdTables = false, bool holdState = false, this.failChannel}) {
    if (!holdTables) tableGate.complete();
    if (!holdState) stateGate.complete();
  }

  String? failChannel;
  final tableGate = Completer<void>();
  final stateGate = Completer<void>();
  final _tableEntered = <String, Completer<void>>{};
  final _stateEntered = <String, Completer<void>>{};
  final _tables = <String, UserTables>{};
  final tableOrder = <String>[];
  final stateOrder = <String>[];
  final appended = <String, int>{};
  var activeTables = 0;
  var activeStates = 0;
  var maxActiveTables = 0;
  var maxActiveStates = 0;
  bool closed = false;

  @override
  Set<String> Function(String channel)? heldEdits;

  @override
  Set<int> Function(String channel)? heldStates;

  @override
  bool Function(String channel)? writing;

  Future<void> tableStarted(String channel) => _tableEntered.putIfAbsent(channel, Completer<void>.new).future;

  Future<void> stateStarted(String channel) => _stateEntered.putIfAbsent(channel, Completer<void>.new).future;

  @override
  Future<UserTables> tables(String channel) async {
    final cached = _tables[channel];
    if (cached != null) return cached;
    tableOrder.add(channel);
    final entered = _tableEntered.putIfAbsent(channel, Completer<void>.new);
    if (!entered.isCompleted) entered.complete();
    activeTables++;
    if (activeTables > maxActiveTables) maxActiveTables = activeTables;
    await tableGate.future;
    activeTables--;
    return _tables[channel] = UserTables();
  }

  @override
  Future<List<StoredBlock>> newestBlocks(String channel, int rows) async {
    stateOrder.add(channel);
    final entered = _stateEntered.putIfAbsent(channel, Completer<void>.new);
    if (!entered.isCompleted) entered.complete();
    activeStates++;
    if (activeStates > maxActiveStates) maxActiveStates = activeStates;
    await stateGate.future;
    activeStates--;
    if (channel == failChannel) throw StateError('startup load failed');
    return const [];
  }

  @override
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
  }) async {
    appended.update(channel, (n) => n + count, ifAbsent: () => count);
  }

  @override
  Future<int> pruneIfDue() async => 0;

  @override
  Future<void> close() async {
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

String _id(int i) => '${i.toRadixString(16).padLeft(8, '0')}-0b7d-4c55-9a10-6d2e8f4b7a01';

TwitchMessage _msg(
  int i, {
  String login = 'alice',
  String? channel,
  int? tsMs,
  String? replyToUser,
  String? replyToText,
}) => TwitchMessage(
  login: login,
  text: 'message number $i',
  messageId: _id(i),
  channel: channel ?? _channel,
  userId: '${1000 + login.length}',
  color: '#FF4500',
  replyToUser: replyToUser,
  replyToText: replyToText,
  timestamp: tsMs == null ? _t0.add(Duration(seconds: i)) : DateTime.fromMillisecondsSinceEpoch(tsMs, isUtc: true),
);

late Directory _dir;
int _dbCount = 0;

String _newPath() => '${_dir.path}/archive_${_dbCount++}.db';

Future<ArchiveStore> _open(String path, {DateTime Function()? now}) =>
    ArchiveStore.open(path, factory: databaseFactoryFfi, now: now);

/// A clock just after the fixtures, so reopening a store does not prune them
/// once the wall clock passes the 30-day retention.
DateTime _keptNow() => _t0.add(const Duration(days: 1));

ArchiveWriter _writer(ArchiveStore store, {int sealCount = 256, List<_ManualTimer>? timers}) => ArchiveWriter(
  Future.value(store),
  sealCount: sealCount,
  createTimer: (d, cb) {
    final t = _ManualTimer(cb);
    timers?.add(t);
    return t;
  },
  encode: (rows) async => ArchiveBlock.encode(rows),
);

/// One idle upkeep for [store]: the passes an app runs while it sits still.
Future<void> _upkeep(ArchiveStore store) async {
  for (var i = 0; i < ArchiveStore.upkeepSteps && store.upkeepDue; i++) {
    await store.upkeepIfDue();
  }
}

ArchiveWriter _startupWriter(_StartupStore store) => ArchiveWriter(
  Future.value(store),
  createTimer: (d, cb) => _ManualTimer(cb),
  encode: (rows) async => ArchiveBlock.encode(rows),
);

ArchiveReader _reader(ArchiveStore store, {ArchiveWriter? writer}) => ArchiveReader(
  Future.value(store),
  decode: (blocks, keep) async => decodeBlocks(blocks, keep),
  unsealed: writer?.unsealed ?? (_) => const [],
);

TwitchMessage _reply(int i) => _msg(i)
  ..replyToParentId = _id(0)
  ..replyThreadRootId = _id(0);

/// Seals [count] replies to one root, the setup most thread tests share.
Future<(ArchiveStore, ArchiveWriter)> _sealedReplies(
  String path, {
  int count = 8,
  int sealCount = 4,
  DateTime Function()? now,
}) async {
  final store = await _open(path, now: now);
  final writer = _writer(store, sealCount: sealCount);
  for (var i = 1; i <= count; i++) {
    writer.add(_channel, _reply(i));
  }
  await writer.flush();
  return (store, writer);
}

/// Holds the database write lock, as a checkpoint or reader can, until the
/// returned callback runs.
Future<Future<void> Function()> _holdWriteLock(String path) async {
  final blocker = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
  final ready = Completer<void>();
  final hold = Completer<void>();
  final holding = blocker.transaction((txn) async {
    await txn.execute('CREATE TABLE hold(x)');
    ready.complete();
    await hold.future;
  });
  await ready.future;
  return () async {
    hold.complete();
    await holding;
    await blocker.execute('DROP TABLE hold');
    await blocker.close();
  };
}

/// Thread refs whose block is gone, which pruning must never leave behind.
Future<List<Map<String, Object?>>> _orphanThreadRefs(String path) async {
  final db = await databaseFactoryFfi.openDatabase(path);
  try {
    return await db.rawQuery(
      'SELECT block_id FROM thread_refs t '
      'WHERE NOT EXISTS (SELECT 1 FROM blocks b WHERE b.id = t.block_id)',
    );
  } finally {
    await db.close();
  }
}

/// The threads the live Active list shows, most replies first.
Future<List<({String rootId, int replies, String author, String preview})>> _recent(
  ArchiveStore store, [
  int? limit,
]) async => [
  for (final r in await store.recentThreads(_channel, _t0.subtract(const Duration(seconds: 1)), limit: limit ?? 50))
    (rootId: r.rootId, replies: r.replies, author: r.author, preview: r.preview),
];

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    _dir = Directory.systemTemp.createTempSync('archive_test_');
  });

  tearDownAll(() => _dir.deleteSync(recursive: true));

  test('a write lock waits instead of failing busy immediately', () async {
    final store = await _open(_newPath());
    expect(await store.journalMode(), 'wal');
    expect(await store.busyTimeout(), 5000);
    await store.close();
  });

  test('a half-applied upgrade finishes on the next open', () async {
    final path = _newPath();
    final store = await _open(path);
    await store.close();
    // An upgrade that wrote its tables but not the version leaves the store
    // looking untouched. The next open must finish, not fail on the tables.
    final raw = await databaseFactoryFfi.openDatabase(path);
    await raw.execute('PRAGMA user_version = 11');
    await raw.close();

    final reopened = await _open(path);
    await reopened.close();
    final check = await databaseFactoryFfi.openDatabase(path);
    final version = (await check.rawQuery('PRAGMA user_version')).first.values.first;
    await check.close();
    expect(version, ArchiveStore.schemaVersion);
  });

  test('adapter round trips a realistic message set', () {
    final set = <TwitchMessage>[
      TwitchMessage(
        login: 'alice',
        displayName: 'Alice',
        text: 'hello Kappa world LUL',
        messageId: _id(1),
        channel: _channel,
        userId: '4242',
        color: '#1E90FF',
        timestamp: _t0,
        badges: const [
          MessageBadge(setId: 'subscriber', versionId: '12'),
          MessageBadge(setId: 'premium', versionId: '1'),
        ],
        isFirstMessage: true,
        msgId: 'highlighted-message',
        emotePositions: const [
          EmotePosition(emoteId: '25', startIndex: 6, endIndex: 11, emoteCode: 'Kappa'),
          EmotePosition(emoteId: '425618', startIndex: 18, endIndex: 21, emoteCode: 'LUL'),
        ],
      ),
      TwitchMessage(
        login: 'bob',
        text: 'agreed',
        messageId: _id(2),
        channel: _channel,
        userId: '77',
        color: '#008000',
        timestamp: _t0.add(const Duration(seconds: 1)),
        replyToParentId: _id(1),
        replyToUser: 'Alice',
        replyToText: 'hello Kappa world LUL',
        replyThreadRootId: _id(1),
      ),
      TwitchMessage(
        login: 'carol',
        text: 'waves',
        isAction: true,
        deleted: true,
        bitsAmount: 100,
        pinnedPaidAmount: '5.00',
        customRewardId: _id(9),
        automodApproved: true,
        sourceBroadcasterId: '555',
        sharedChatChannelId: '555',
        sourceMessageId: _id(8),
        messageId: _id(3),
        channel: _channel,
        timestamp: _t0.add(const Duration(seconds: 2)),
        gifAttachments: const [
          GifAttachment(gifId: 'g1', url: 'https://media.example/g1.gif', startIndex: 0, endIndex: 5),
        ],
      ),
      TwitchMessage(
        login: 'twitch',
        text: 'dave subscribed for 5 months',
        isSystem: true,
        systemAccent: const Color(0xFF9146FF),
        channel: _channel,
        timestamp: _t0.add(const Duration(seconds: 3)),
      ),
      TwitchMessage(
        login: 'erin',
        text: 'redeemed Hydrate',
        isSystem: true,
        redemptionImageUrl: 'https://static.example/hydrate.png',
        redemptionPoints: 500,
        isBackfill: true,
        isHistory: true,
        isBanNotice: false,
        channel: _channel,
        timestamp: _t0.add(const Duration(seconds: 4)),
      ),
      TwitchMessage(
        login: 'frank',
        text: 'native shared chat',
        messageId: _id(4),
        channel: _channel,
        timestamp: _t0.add(const Duration(seconds: 5)),
        sharedChatChannelId: '777',
      ),
    ];
    final adapter = ArchiveAdapter(UserTables());
    final rows = [for (final m in set) adapter.toRow(m)];
    final decoded = ArchiveBlock.decode(ArchiveBlock.encode(rows));
    for (var i = 0; i < set.length; i++) {
      final back = adapter.fromRow(decoded[i], _channel);
      expect(back.toJson(), set[i].toJson(), reason: 'message $i');
    }
    expect(adapter.users.whos.length, set.length, reason: 'one who per distinct user');
    expect(adapter.fromRow(decoded[0], _channel, asHistory: true).isHistory, true);
  });

  test('fake chat rows never reach the archive', () async {
    // A feed that ran this session is what makes rows count as fake.
    FakeChatFeed(decoder: IrcChatDecoder(const Stream.empty()), channel: () => null, emotes: (_) => const [])
      ..setRate(1)
      ..dispose();
    final store = await _open(_newPath());
    final writer = _writer(store, sealCount: 2);
    writer.add(
      _channel,
      TwitchMessage(login: 'fake_user7', text: 'fake line', messageId: 'fake-1-0', channel: _channel, timestamp: _t0),
    );
    writer.add(_channel, _msg(1));
    writer.add(_channel, _msg(2));
    await writer.settled();
    final rows = await _reader(store).newestRows(_channel, 1000);
    expect(
      [for (final r in rows) r.text],
      ['message number 1', 'message number 2'],
      reason: 'the fake row is skipped, real ones seal',
    );
    await store.close();
  });

  test('a seal retries while the database is locked', () async {
    final path = _newPath();
    final store = await _open(path);
    final timers = <_ManualTimer>[];
    final retry = Completer<void>();
    final writer = ArchiveWriter(
      Future.value(store),
      sealCount: 2,
      createTimer: (d, cb) {
        final t = _ManualTimer(cb);
        // Only the failed write's backoff is short; the idle pause is 30s,
        // and releasing the lock on that one races the still-running write.
        if (d < const Duration(seconds: 1)) {
          timers.add(t);
          if (!retry.isCompleted) retry.complete();
        }
        return t;
      },
      encode: (rows) async => ArchiveBlock.encode(rows),
    );
    // Another connection holds the write lock, as a checkpoint or a reader
    // can, so the seal's transaction fails with the database locked.
    final releaseLock = await _holdWriteLock(path);

    writer.add(_channel, _msg(0));
    writer.add(_channel, _msg(1));
    await retry.future;
    expect(await store.newestBlocks(_channel, 10), isEmpty, reason: 'the locked transaction stored nothing');

    await releaseLock();
    timers.removeAt(0).fire();
    await writer.settled();
    final blocks = await store.newestBlocks(_channel, 10);
    expect(blocks.single.count, 2, reason: 'the retry stores the tail');
    expect([for (final r in await _reader(store).newestRows(_channel, 10)) r.messageId], [_id(0), _id(1)]);
    await store.close();
  });

  test('a seal that gives up leaves the next one clean', () async {
    final path = _newPath();
    final store = await _open(path);
    final writer = ArchiveWriter(
      Future.value(store),
      sealCount: 2,
      // The pause passes at once, so the seal spends its retries and gives up
      // instead of holding the write forever.
      createTimer: (d, cb) => Timer(Duration.zero, cb),
      encode: (rows) async => ArchiveBlock.encode(rows),
    );
    final releaseLock = await _holdWriteLock(path);
    writer.add(_channel, _msg(0));
    writer.add(_channel, _msg(1));
    await writer.settled();
    expect(
      await store.newestBlocks(_channel, 10),
      isEmpty,
      reason: 'a locked seal gives up instead of retrying forever',
    );
    expect(writer.unsealed(_channel), isEmpty);

    await releaseLock();
    writer.add(_channel, _msg(2));
    writer.add(_channel, _msg(3));
    // The lost rows forgot their ids, so a re-fetch stores them again.
    writer.add(_channel, _msg(0));
    await writer.flush();
    expect([for (final r in await _reader(store).newestRows(_channel, 10)) r.messageId], [_id(0), _id(2), _id(3)]);
    await store.close();
  });

  test('a seal whose rows are already stored writes once', () async {
    final path = _newPath();
    final store = await _open(path);
    final writer = _writer(store, sealCount: 4);
    // The tables load off the empty store, so the writer's save pointers sit
    // behind the rows the next seal replays.
    writer.add(_channel, _msg(0));
    final raw = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    // A write that committed but was reported failed leaves its rows in the
    // database while the pointers never advanced.
    await raw.insert('users', {
      'channel': _channel,
      'id': 0,
      'user_id': '1005',
      'login': 'alice',
      'display_name': null,
    });
    await raw.insert('looks', {'channel': _channel, 'id': 0, 'color': '#FF4500', 'badges': '', 'extra': null});
    await raw.insert('user_states', {'channel': _channel, 'id': 0, 'who': 0, 'look': 0});

    for (var i = 1; i < 4; i++) {
      writer.add(_channel, _msg(i));
    }
    await writer.settled();
    final blocks = await store.newestBlocks(_channel, 10);
    expect(blocks.single.count, 4, reason: 'the replay stores its block');
    final rows = await _reader(store).newestRows(_channel, 10);
    expect([for (final r in rows) r.messageId], [for (var i = 0; i < 4; i++) _id(i)]);
    expect(rows.every((r) => r.login == 'alice'), isTrue);

    // The next seal replays a vocabulary chunk too: the store's copy stopped
    // at the words before `4` while the database already holds it.
    await raw.insert('vocab', {
      'first': 6,
      'words': encodeVocabChunk(['4']),
    });
    await raw.close();
    writer.add(_channel, _msg(4, login: 'bobby'));
    await writer.flush();
    expect((await store.newestBlocks(_channel, 10)).length, 2);
    expect(
      [for (final r in await _reader(store).newestRows(_channel, 10)) r.login],
      ['alice', 'alice', 'alice', 'alice', 'bobby'],
    );
    await store.close();

    final reopened = await _open(path, now: _keptNow);
    expect(
      (await reopened.wordIds(['number'])).single,
      isNotEmpty,
      reason: 'the ignored vocabulary chunk kept its words',
    );
    await reopened.close();
  });

  test('writer seals on time and restarts the timer for the next tail', () async {
    final store = await _open(_newPath());
    final timers = <_ManualTimer>[];
    final writer = _writer(store, timers: timers);
    for (var i = 0; i < 3; i++) {
      writer.add(_channel, _msg(i));
    }
    await writer.settled();
    expect(timers.length, 1, reason: 'one timer per tail, not per message');
    expect(await store.newestBlocks(_channel, 10), isEmpty);
    timers.single.fire();
    await writer.settled();
    expect((await store.newestBlocks(_channel, 10)).single.count, 3);
    writer.add(_channel, _msg(3));
    await writer.settled();
    expect(timers.length, 2, reason: 'a new tail arms a new timer');
    await store.close();
  });

  test('a kill loses only the unsealed tail and sealed blocks survive', () async {
    final path = _newPath();
    var store = await _open(path, now: _keptNow);
    expect(await store.journalMode(), 'wal');
    var writer = _writer(store);
    for (var i = 0; i < 300; i++) {
      writer.add(_channel, _msg(i, login: i.isEven ? 'alice' : 'bobby'));
    }
    await writer.settled();
    // Kill: no flush, no dispose, the 44-row tail is gone.
    await store.close();

    store = await _open(path, now: _keptNow);
    final rows = await _reader(store).newestRows(_channel, 1000);
    expect(rows.length, 256, reason: 'only the sealed block remains');
    expect([for (final r in rows) r.messageId], [for (var i = 0; i < 256; i++) _id(i)]);
    expect(rows[1].login, 'bobby', reason: 'user rows survived with the block');

    writer = _writer(store);
    writer.add(_channel, _msg(1000, login: 'carol'));
    await writer.flush();
    final all = await _reader(store).newestRows(_channel, 1000);
    expect(all.length, 257);
    expect(all.last.login, 'carol', reason: 'new users continue the saved table ids');
    expect(all[255].login, 'bobby');
    await store.close();
  });

  test('user tables load back across id pages after a restart', () async {
    final path = _newPath();
    var store = await _open(path, now: _keptNow);
    final writer = _writer(store);
    // More chatters than one 5000-id page, with and without display names,
    // colors and extras.
    TwitchMessage msg(int i) => TwitchMessage(
      login: 'user$i',
      displayName: i % 3 == 0 ? 'User$i' : 'user$i',
      text: 'hi $i',
      messageId: _id(i),
      channel: _channel,
      userId: '${5000000 + i}',
      color: i % 4 == 0 ? null : '#00FF${(i % 256).toRadixString(16).padLeft(2, '0')}',
      timestamp: _t0.add(Duration(seconds: i)),
      badges: [if (i.isEven) MessageBadge(setId: 'subscriber', versionId: '${i % 12}')],
    );
    const n = 12000;
    writer.add(_channel, msg(0));
    await writer.settled();
    for (var i = 1; i < n; i++) {
      writer.add(_channel, msg(i));
    }
    await writer.flush();
    await store.close();

    store = await _open(path, now: _keptNow);
    final rows = await _reader(store).newestRows(_channel, n);
    expect(rows.length, n);
    for (final i in [0, 1, 3, 4999, 5000, 5001, 9999, 11999]) {
      final want = msg(i);
      final got = rows[i];
      expect(
        (got.login, got.displayName, got.userId, got.color),
        (want.login, want.displayName, want.userId, want.color),
        reason: 'row $i read back with the wrong user',
      );
      expect(
        [for (final b in got.badges ?? const <MessageBadge>[]) b.versionId],
        [for (final b in want.badges ?? const <MessageBadge>[]) b.versionId],
      );
    }
    await store.close();
  });

  test('emotes and badges read back as the sets held them', () async {
    final path = _newPath();
    var store = await _open(path);
    final writer = _writer(store);
    Emote cat(String code, {double aspect = 1.0, bool personal = false}) => Emote(
      id: '01F6',
      code: code,
      meta: SevenTvMeta(baseName: 'catJAM', aspectRatio: aspect),
      scales: {EmoteScale.large: 'https://cdn.7tv.app/emote/01F6/4x.webp'},
      scope: personal ? EmoteScope.personal : EmoteScope.channel,
      isAnimated: true,
    );
    DateTime at(int s) => _t0.add(Duration(seconds: s));
    TwitchMessage msg(int i, String text, [List<EmoteToken>? tokens]) => TwitchMessage(
      login: 'alice',
      text: text,
      messageId: _id(i),
      channel: _channel,
      timestamp: at(i),
      badges: const [MessageBadge(setId: 'subscriber', versionId: '0')],
    )..emoteTokens = tokens ?? const [];
    EmoteToken tok(Emote e, int start) => EmoteToken(emote: e, text: e.code, start: start, end: start + e.code.length);
    final sets = SetHistory(Future.value(store));
    await sets.observeEmotes('', EmoteType.sevenTv, [
      Emote(id: 'g', code: 'EZ', meta: const SevenTvMeta(), scales: const {}),
    ], at: at(0));
    await sets.observeEmotes(_channel, EmoteType.sevenTv, [cat('catJAM', aspect: 1.5)], at: at(1));
    // The channel renames the alias.
    await sets.observeEmotes(_channel, EmoteType.sevenTv, [cat('vibe')], at: at(3));
    BadgeSet sub(String url) => BadgeSet(versions: {'0': BadgeVersion(imageUrl: url)});
    await sets.observeBadges('', {'subscriber': sub('global')}, at: at(0));
    await sets.observeBadges(_channel, {'subscriber': sub('old')}, at: at(1));
    await sets.observeBadges(_channel, {'subscriber': sub('new')}, at: at(3));
    writer.add(_channel, msg(0, 'catJAM EZ'));
    writer.add(_channel, msg(2, 'catJAM hi catJAM'));
    writer.add(_channel, msg(4, 'vibe catJAM'));
    writer.add(_channel, msg(5, 'pepe vibe', [tok(cat('pepe', personal: true), 0)]));
    // A shared-chat row draws from another channel's sets: stored whole.
    writer.add(
      _channel,
      TwitchMessage(
        login: 'alice',
        text: 'catJAM',
        messageId: _id(6),
        channel: _channel,
        timestamp: at(6),
        sourceBroadcasterId: '9',
      )..emoteTokens = [tok(cat('catJAM'), 0)],
    );
    await writer.flush();
    await store.close();

    // A restart, with no emote catalog anywhere on the read side.
    store = await _open(path, now: _keptNow);
    final read = ArchiveReader(
      Future.value(store),
      decode: (blocks, keep) async => decodeBlocks(blocks, keep),
      sets: SetHistory(Future.value(store)),
    );
    final rows = await read.newestRows(_channel, 10);
    List<(String, int, double)>? shape(TwitchMessage m) => [
      for (final t in m.emoteTokens ?? const <EmoteToken>[]) (t.emote!.code, t.start, t.emote!.aspectRatio),
    ];
    expect(shape(rows[0]), [
      ('catJAM', 0, 1.5),
      ('EZ', 7, 1.0),
    ], reason: 'a row older than the channel log reads its first set');
    expect(shape(rows[1]), [
      ('catJAM', 0, 1.5),
      ('catJAM', 10, 1.5),
    ], reason: 'the emote as it was, without today\'s catalog');
    expect(shape(rows[2]), [('vibe', 0, 1.0)], reason: 'renamed away');
    expect(shape(rows[3]), [
      ('pepe', 0, 1.0),
      ('vibe', 5, 1.0),
    ], reason: 'personal emotes are stored, the rest comes from the sets');
    expect(shape(rows[4]), [('catJAM', 0, 1.0)]);
    expect(
      [for (final r in rows.take(4)) r.badges!.single.drawn!.imageUrl],
      ['old', 'old', 'new', 'new'],
      reason: 'a redrawn sub badge keeps its old art on old rows',
    );
    expect(
      rows.take(4).every((r) => r.emotesFromArchive),
      isTrue,
      reason: 'tokens from the sets are history, so no catalog restamps them',
    );

    read.sets!.visibility = () => (disabled: {EmoteType.sevenTv}, allowUnlisted: false);
    final hidden = await read.newestRows(_channel, 10);
    expect(shape(hidden[1]), isEmpty, reason: 'today\'s provider toggles');

    final bare = await _reader(store).newestRows(_channel, 10);
    expect(bare[1].emoteTokens, isNull, reason: 'no sets: parse on render');
    expect(bare[1].emotesFromArchive, isFalse);
    await store.close();
  });

  test('keyword rules never edit the archive', () async {
    final store = await _open(_newPath());
    final writer = _writer(store);
    String? rule;
    void rewrite(TwitchMessage m) {
      final from = m.sent?.text ?? m.text;
      if (m.sent == null && rule == null) return;
      m.sent ??= (text: from, positions: null, gifs: null);
      m.text = rule == null ? from : from.replaceAll('darn', rule);
    }

    rule = '***';
    final sent = _msg(0)..text = 'darn it';
    rewrite(sent);
    expect(sent.text, '*** it');
    writer.add(_channel, sent);
    await writer.flush();
    final reader = _reader(store);
    expect((await reader.newestRows(_channel, 1)).single.text, 'darn it');
    reader.rewrite = rewrite;
    rule = 'heck';
    expect(
      (await reader.newestRows(_channel, 1)).single.text,
      'heck it',
      reason: 'a read applies today\'s rules to the text as sent',
    );
    await store.close();
  });

  test('compaction merges old small blocks and keeps every row', () async {
    // The clock sits two hours after the first rows.
    final store = await _open(_newPath(), now: () => _t0.add(const Duration(hours: 2)));
    final timers = <_ManualTimer>[];
    final writer = _writer(store, timers: timers);
    var i = 0;
    Future<void> seal(int rows, {Duration at = Duration.zero}) async {
      for (var k = 0; k < rows; k++, i++) {
        writer.add(_channel, _msg(i, tsMs: _t0.add(at).millisecondsSinceEpoch + i * 1000));
      }
      await writer.settled();
      if (rows < 256) timers.last.fire();
      await writer.settled();
    }

    // Old: 30 quiet seals of 5 rows, a full block, 3 more small ones.
    for (var k = 0; k < 30; k++) {
      await seal(5);
    }
    await seal(256);
    for (var k = 0; k < 3; k++) {
      await seal(5);
    }
    // Recent: small, but under an hour old.
    await seal(5, at: const Duration(minutes: 90));
    Future<List<String?>> ids() async => [
      for (final m in await _reader(store).newestRows(_channel, 10000)) m.messageId,
    ];
    Future<int> blocks() async => (await store.newestBlocks(_channel, 10000)).length;
    Future<int> bytes() async =>
        [for (final b in await store.newestBlocks(_channel, 10000)) b.data.length].fold<int>(0, (a, b) => a + b);
    final rowsBefore = await ids();
    final bytesBefore = await bytes();
    final minutesBefore = await _reader(store).minuteCounts(_channel, _t0, _t0.add(const Duration(hours: 3)));
    expect(await blocks(), 35);

    // 30 small merge into one (29 gone); the full block stands apart; the
    // 3 after it merge (2 gone); the recent one waits.
    expect(await store.compact(_t0.add(const Duration(hours: 2))), 31);
    expect(await blocks(), 1 + 1 + 1 + 1);
    expect(await ids(), rowsBefore, reason: 'a row moved, went or doubled');
    expect(
      (await _reader(
        store,
      ).minuteCounts(_channel, _t0, _t0.add(const Duration(hours: 3)))).map((m) => (m.minute, m.count)),
      minutesBefore.map((m) => (m.minute, m.count)),
    );
    expect(await bytes(), lessThan(bytesBefore));
    final rows = await _reader(store).newestRows(_channel, 10000);
    expect(rows.first.text, _msg(0).text);
    expect(rows.first.login, 'alice');
    expect(await store.compact(_t0.add(const Duration(hours: 2))), 0, reason: 'a second pass finds nothing to merge');
    await store.close();
  });

  test('a merge keeps its blocks indexed for search', () async {
    final store = await _open(_newPath(), now: () => _t0.add(const Duration(hours: 2)));
    final timers = <_ManualTimer>[];
    final writer = _writer(store, timers: timers);
    for (var i = 0; i < 12; i++) {
      writer.add(_channel, _msg(i));
      if ((i + 1) % 4 == 0) {
        await writer.settled();
        timers.last.fire();
        await writer.settled();
      }
    }

    expect(await store.compact(_t0.add(const Duration(hours: 2))), 2, reason: 'three small blocks merge into one');
    expect(await store.backfillWords(), 0, reason: 'a merge left a block unindexed');
    expect(
      [for (final m in await _reader(store).search(_channel, 'number')) m.text]..sort(),
      [for (var i = 0; i < 12; i++) 'message number $i']..sort(),
    );
    await store.close();
  });

  group('id stripping', () {
    // 1500 rows in 256-row blocks; the newest reply points at row 10.
    Future<ArchiveStore> fill(String path) async {
      final store = await _open(path);
      final writer = _writer(store);
      writer.add(_channel, _msg(0));
      await writer.settled();
      for (var i = 1; i < 1500; i++) {
        final m = _msg(i);
        if (i == 1499) {
          m
            ..replyToParentId = _id(10)
            ..replyThreadRootId = _id(10);
        }
        writer.add(_channel, m);
      }
      await writer.flush();
      return store;
    }

    Future<List<TwitchMessage>> rows(ArchiveStore store) => _reader(store).newestRows(_channel, 10000);

    test('drops ids past the newest 1000 rows, keeps reply parents', () async {
      final store = await fill(_newPath());
      final before = [
        for (final b in await store.newestBlocks(_channel, 10000)) b.data.length,
      ].fold<int>(0, (a, b) => a + b);
      // Blocks of 256 from the newest: 220, 256, 256, 256 keep (988 rows
      // newer than the next), so only the oldest block is wholly past 1000.
      expect(await store.strip(_t0.add(const Duration(hours: 23))), 0, reason: 'rows from the last day keep their ids');
      expect(await store.strip(), 1);
      final all = await rows(store);
      expect(all, hasLength(1500), reason: 'stripping lost rows');
      for (var i = 0; i < 1500; i++) {
        final want = i < 256 && i != 10 ? null : _id(i);
        expect(all[i].messageId, want, reason: 'row $i');
      }
      expect(all.last.replyToParentId, _id(10));
      final after = [
        for (final b in await store.newestBlocks(_channel, 10000)) b.data.length,
      ].fold<int>(0, (a, b) => a + b);
      expect(after, lessThan(before));
      expect(await store.strip(), 0, reason: 'stripping runs once per block');
      await store.close();
    });
  });

  group('search', () {
    // Blocks of 4 rows; one word per block says where it is.
    const texts = [
      'catJAM vibing', 'hello chat', 'nothing here', 'more nothing', //
      'gg wp', 'Neuro sama', 'filler', 'filler', //
      'catjam again', 'hello there', 'filler', 'filler', //
      'just filler', 'filler', 'filler', 'filler',
    ];

    Future<(ArchiveStore, ArchiveWriter)> fill(String path, {DateTime Function()? now}) async {
      final store = await _open(path, now: now);
      final writer = _writer(store, sealCount: 4);
      for (var i = 0; i < texts.length; i++) {
        writer.add(_channel, _msg(i)..text = texts[i]);
        if (i == 0) await writer.settled();
      }
      await writer.flush();
      return (store, writer);
    }

    List<String> textsOf(List<TwitchMessage> rows) => [for (final m in rows) m.text];

    test('finds substrings of words, newest first, decoding only hits', () async {
      final (store, writer) = await fill(_newPath());
      var decoded = 0;
      final reader = ArchiveReader(
        Future.value(store),
        decode: (blocks, keep) async {
          decoded += blocks.length;
          return decodeBlocks(blocks, keep);
        },
        unsealed: writer.unsealed,
      );
      expect(textsOf(await reader.search(_channel, 'CAT')), [
        'catjam again',
        'catJAM vibing',
      ], reason: 'case-insensitive, inside a word, newest first');
      expect(decoded, 2, reason: 'blocks without the word were decoded');
      expect(textsOf(await reader.search(_channel, 'hello th')), [
        'hello there',
      ], reason: 'every word must be present, then the text must match');
      expect(await reader.search(_channel, 'zebra'), isEmpty);
      expect(await reader.search(_channel, '!!'), isEmpty);
      // Paging: the next page starts below the oldest row shown.
      final first = await reader.search(_channel, 'filler', limit: 3);
      expect(first, hasLength(3));
      final next = await reader.search(_channel, 'filler', before: first.last.timestamp);
      expect(
        [...first, ...next].map((m) => m.messageId).toSet(),
        hasLength(8),
        reason: 'pages overlapped or skipped a row',
      );
      // Rows still in the writer's tail are found too.
      writer.add(_channel, _msg(100)..text = 'catJAM fresh');
      await writer.settled();
      expect(textsOf(await reader.search(_channel, 'catjam')).first, 'catJAM fresh');
      await store.close();
    });

    test('scopes match text, chatters or both; after pages forward', () async {
      final path = _newPath();
      final store = await _open(path);
      final writer = _writer(store, sealCount: 4);
      // 'neuro' as a word in one row, as a chatter in another, and in a
      // timeout line.
      for (var i = 0; i < 12; i++) {
        final login = i == 9 ? 'neurofan' : 'alice';
        writer.add(
          _channel,
          i == 11
              ? TwitchMessage(
                  login: '',
                  text: 'alice timed out neurofan',
                  channel: _channel,
                  isSystem: true,
                  timestamp: _msg(i).timestamp,
                )
              : (_msg(i, login: login)..text = i == 2 ? 'neuro is live' : 'chat $i'),
        );
        if (i == 0) await writer.settled();
      }
      await writer.flush();
      final reader = _reader(store);
      Future<List<String>> find(ChatSearchScope scope, [String query = 'NEURO']) async => [
        for (final m in await reader.search(_channel, query, scope: scope)) '${m.login}: ${m.text}',
      ];
      expect(await find(ChatSearchScope.messages), ['alice: neuro is live']);
      expect(await find(ChatSearchScope.chatters), [
        ': alice timed out neurofan',
        'neurofan: chat 9',
      ], reason: 'a chatter search shows moderation lines naming them');
      expect(await find(ChatSearchScope.all), ['neurofan: chat 9', 'alice: neuro is live']);
      expect(await find(ChatSearchScope.all, 'user:alice live'), [
        'alice: neuro is live',
      ], reason: 'user: needs both the chatter and the text');
      expect(await find(ChatSearchScope.messages, 'user:neurofan live'), []);
      // Forward from row 5: the oldest matches first, newest-first order.
      final later = await reader.search(_channel, 'chat', after: _msg(5).timestamp, limit: 3);
      expect([for (final m in later) m.text], ['chat 7', 'chat 6', 'chat 5']);
      await store.close();
    });

    test('a wipe drops sealed rows and the tail, then archives anew', () async {
      final store = await _open(_newPath());
      final writer = _writer(store, sealCount: 4);
      for (var i = 0; i < 6; i++) {
        writer.add(_channel, _msg(i)..text = 'old $i');
        if (i == 0) await writer.settled();
      }
      await writer.settled();
      await writer.wipe();
      final reader = _reader(store);
      expect(await reader.search(_channel, 'old'), isEmpty);
      writer.add(_channel, _msg(10)..text = 'new row');
      await writer.flush();
      expect(
        [for (final m in await reader.search(_channel, 'row')) m.text],
        ['new row'],
        reason: 'the writer reloads its tables after a wipe',
      );
      await store.close();
    });

    test('the search source pages through every match once', () async {
      final store = await _open(_newPath());
      final writer = _writer(store, sealCount: 16);
      for (var i = 0; i < 400; i++) {
        writer.add(_channel, _msg(i)..text = i % 3 == 0 ? 'pog $i' : 'chat');
        if (i == 0) await writer.settled();
      }
      await writer.flush();
      final source = ArchiveFindSource.search(_channel, _reader(store), query: 'pog', scope: ChatSearchScope.messages);
      final w = HistoryWindow(now: source.now)..reset(await source.newest());
      expect(w.length, 100, reason: 'a page');
      while (w.prepend(await source.older(w[w.first].timestamp)) > 0) {}
      expect(
        [for (var p = w.first; p < w.end; p++) w[p].text],
        [for (var i = 0; i < 400; i += 3) 'pog $i'],
        reason: 'a match lost, repeated or out of order',
      );
      // Forward from the middle reaches the newest match.
      w.reset(await source.around(_msg(150).timestamp));
      while (w.append(await source.newer(w[w.end - 1].timestamp)) > 0) {}
      expect(w[w.end - 1].text, 'pog 399');
      await store.close();
    });

    test('a find across channels keeps the newest matches', () async {
      final store = await _open(_newPath());
      final writer = _writer(store, sealCount: 16);
      final t = _t0.millisecondsSinceEpoch;
      // 'other' posts every 20s, all matches: one block spans 300s.
      // [_channel] posts every second; its recent "meh" blocks pass the
      // index but match nothing, and its matches sit at 150..187s.
      for (var s = 0; s < 300; s++) {
        if (s % 20 == 0) {
          writer.add('other', _msg(1000 + s, tsMs: t + s * 1000)..text = 'me $s');
        }
        writer.add(_channel, _msg(s, tsMs: t + s * 1000)..text = s >= 150 && s <= 187 ? 'me $s' : 'meh');
        if (s == 0) await writer.settled();
      }
      writer.add('other', _msg(1300, tsMs: t + 300 * 1000)..text = 'me 300');
      await writer.flush();
      final found = await _reader(
        store,
      ).find(const ArchiveTerms(texts: ['me']), (m) => m.text.startsWith('me '), limit: 10);
      expect(
        [for (final m in found) m.text],
        [for (var s = 300; s >= 200; s -= 20) 'me $s', for (var s = 187; s >= 184; s--) 'me $s'],
        reason: 'a newer match in an undecoded block was skipped',
      );
      await store.close();
    });

    test('unindexed blocks are searched, then indexed, then re-read', () async {
      final path = _newPath();
      final (store, _) = await fill(path);
      final db = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      await db.execute('UPDATE blocks SET words = NULL');
      await db.close();
      final reader = _reader(store);
      expect(textsOf(await reader.search(_channel, 'neuro')), ['Neuro sama']);
      expect(await store.backfillWords(), 4);
      expect(textsOf(await reader.search(_channel, 'neuro')), ['Neuro sama']);

      // A changed word list answers the next search, not a cached one.
      final changed = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      await changed.rawUpdate('UPDATE blocks SET words = ?', [encodeWordList([])]);
      await changed.close();
      expect(
        await reader.search(_channel, 'neuro'),
        isEmpty,
        reason: 'the first search\'s decoded lists answered the second',
      );
      await store.close();
    });

    test('a search sees seals and bakes past its first run', () async {
      final path = _newPath();
      final (store, writer) = await fill(path);
      final reader = _reader(store);
      expect(textsOf(await reader.search(_channel, 'cat')), ['catjam again', 'catJAM vibing']);
      writer.add(_channel, _msg(100)..text = 'catnip fresh');
      await writer.flush();
      expect(textsOf(await reader.search(_channel, 'cat')), [
        'catnip fresh',
        'catjam again',
        'catJAM vibing',
      ], reason: 'a seal after the first search stayed cached');
      await store.addEdits(_channel, [_id(100)], ArchiveEdit.remove);
      expect(await store.bakeEdits(), 1);
      expect(textsOf(await reader.search(_channel, 'cat')), [
        'catjam again',
        'catJAM vibing',
      ], reason: 'a bake after the search stayed cached');
      await store.close();
    });

    test('the vocabulary keeps its ids across a restart', () async {
      final path = _newPath();
      final (store, _) = await fill(path, now: _keptNow);
      await store.close();
      final again = await _open(path, now: _keptNow);
      final writer = _writer(again, sealCount: 4);
      // New words after the restart must not take ids the old ones hold.
      for (var i = 0; i < 4; i++) {
        writer.add(_channel, _msg(200 + i)..text = 'pogchamp $i');
        if (i == 0) await writer.settled();
      }
      await writer.flush();
      final reader = _reader(again);
      expect(textsOf(await reader.search(_channel, 'neuro')), ['Neuro sama']);
      expect(await reader.search(_channel, 'pogchamp'), hasLength(4));
      expect(textsOf(await reader.search(_channel, 'catjam')), ['catjam again', 'catJAM vibing']);
      await again.close();
    });
  });

  test('a message id is stored once, also across a restart', () async {
    final path = _newPath();
    var store = await _open(path);
    var writer = _writer(store, sealCount: 4);
    for (final i in [1, 2, 2, 3, 1, 4]) {
      writer.add(_channel, _msg(i));
    }
    await writer.flush();
    expect((await _reader(store).newestRows(_channel, 100)).length, 4);

    writer = _writer(store, sealCount: 4);
    writer.add(_channel, _msg(3));
    writer.add(_channel, _msg(5));
    await writer.flush();
    final ids = [for (final m in await _reader(store).newestRows(_channel, 100)) m.messageId];
    expect(ids, [
      for (final i in [1, 2, 3, 4, 5]) _id(i),
    ], reason: 'robotty repeat of 3');
    await store.close();
  });

  test('rows past the park limit are dropped, not queued', () async {
    final store = await _open(_newPath());
    final gate = Completer<ArchiveStore>();
    final writer = ArchiveWriter(gate.future);
    for (var i = 0; i < ArchiveWriter.maxWaiting + 3; i++) {
      writer.add(_channel, _msg(i));
    }
    gate.complete(store);
    await writer.flush();
    expect(
      (await _reader(store).newestRows(_channel, ArchiveWriter.maxWaiting + 3)).length,
      ArchiveWriter.maxWaiting,
      reason: 'the park queue grew past its bound, or lost rows under it',
    );
    await store.close();
  });

  test('writer bounds whole startup loads and drains them on dispose', () async {
    final store = _StartupStore(holdTables: true, holdState: true);
    final writer = _startupWriter(store);
    final channels = [for (var i = 0; i < 6; i++) 'startup$i'];
    for (var i = 0; i < channels.length; i++) {
      writer.add(channels[i], _msg(i, channel: channels[i]));
    }

    await store.tableStarted(channels[0]);
    await store.tableStarted(channels[1]);
    expect(store.tableOrder, channels.take(2), reason: 'table scans fanned out');

    store.tableGate.complete();
    await store.stateStarted(channels[0]);
    await store.stateStarted(channels[1]);
    expect(store.stateOrder, channels.take(2), reason: 'loads lost FIFO order');
    expect(store.maxActiveTables, 2);
    expect(store.maxActiveStates, 2, reason: 'the permit covered only SQL');

    final disposed = writer.dispose();
    expect(store.closed, isFalse, reason: 'dispose left queued loads behind');
    store.stateGate.complete();
    await disposed;
    expect(store.closed, isTrue);
    expect(store.tableOrder, channels);
    expect(store.stateOrder, channels);
    writer.add('late', _msg(10, channel: 'late'));
    expect(store.tableOrder, channels, reason: 'a disposed writer loaded again');
  });

  test('a failed startup load releases its permit and retries in order', () async {
    final store = _StartupStore(failChannel: 'bad');
    final writer = _startupWriter(store);
    writer.add('bad', _msg(0, channel: 'bad'));
    writer.add('good', _msg(1, channel: 'good'));
    await writer.settled();
    expect(store.tableOrder, ['bad', 'good']);
    expect(store.stateOrder, ['bad', 'good']);
    expect([for (final m in writer.unsealed('bad')) m.messageId], [_id(0)]);

    store.failChannel = null;
    writer.add('bad', _msg(2, channel: 'bad'));
    await writer.settled();
    expect(store.tableOrder, ['bad', 'good']);
    expect(store.stateOrder, ['bad', 'good', 'bad']);
    expect(
      [for (final m in writer.unsealed('bad')) m.messageId],
      [_id(0), _id(2)],
      reason: 'a retry lost or reordered parked rows',
    );

    // A flush retries a failed load without waiting for another row.
    store.failChannel = 'worse';
    writer.add('worse', _msg(5, channel: 'worse'));
    await writer.settled();
    expect(store.appended['worse'], isNull);
    store.failChannel = null;
    await writer.flush();
    expect(store.stateOrder, ['bad', 'good', 'bad', 'worse', 'worse'], reason: 'flush retried the failed load once');
    expect(store.appended['worse'], 1, reason: 'flush dropped the parked row');
    await writer.dispose();
    expect(store.closed, isTrue);
  });

  test('leaving during a load keeps tables until the parked row seals', () async {
    final store = _StartupStore(holdTables: true, holdState: true);
    final writer = _startupWriter(store);
    writer.add(_channel, _msg(0));
    await store.tableStarted(_channel);

    writer.forget(_channel);
    expect(store.writing!(_channel), isTrue);
    store.tableGate.complete();
    await store.stateStarted(_channel);
    expect(store.writing!(_channel), isTrue, reason: 'load still owns the tables');
    store.stateGate.complete();
    await writer.settled();

    expect(store.appended[_channel], 1, reason: 'leave dropped the parked row');
    expect(store.writing!(_channel), isFalse);
    await writer.dispose();
  });

  test('retention keeps pinned ranges and recent blocks', () async {
    var now = DateTime.utc(2026, 10, 1);
    final store = await _open(_newPath(), now: () => now);
    final data = ArchiveBlock.encode(const []);
    Future<void> put(DateTime start, DateTime end) => store.appendBlock(
      channel: _channel,
      startTs: start.millisecondsSinceEpoch,
      endTs: end.millisecondsSinceEpoch,
      count: 0,
      data: data,
      minutes: {start.millisecondsSinceEpoch ~/ 60000: 1},
    );
    await put(DateTime.utc(2026, 8, 1), DateTime.utc(2026, 8, 1, 1));
    await put(DateTime.utc(2026, 8, 5), DateTime.utc(2026, 8, 5, 1));
    await put(DateTime.utc(2026, 8, 5, 22), DateTime.utc(2026, 8, 6, 2));
    await put(DateTime.utc(2026, 9, 25), DateTime.utc(2026, 9, 25, 1));
    await store.addPin(
      _channel,
      DateTime.utc(2026, 8, 6).millisecondsSinceEpoch,
      DateTime.utc(2026, 8, 6, 23, 59).millisecondsSinceEpoch,
      'day',
    );

    // A channel whose only block is over the cutoff still loses the refs,
    // minutes and moderation that fall before it.
    const straddle = 'straddle';
    final edge = DateTime.utc(2026, 9, 1).millisecondsSinceEpoch;
    await store.appendBlock(
      channel: straddle,
      startTs: DateTime.utc(2026, 8, 31, 23).millisecondsSinceEpoch,
      endTs: DateTime.utc(2026, 9, 1, 3).millisecondsSinceEpoch,
      count: 0,
      data: data,
      minutes: {edge ~/ 60000 - 1: 1, edge ~/ 60000: 1},
      refs: {'root': (ts: edge - 60000, count: 1, author: '', preview: '')},
    );
    await store.addModeration(straddle, 'troll', edge - 60000, edge - 60000);

    now = DateTime.utc(2026, 10, 1);
    expect(await store.prune(now), 2);
    expect(
      await store.threadBlocks(straddle, 'root'),
      isEmpty,
      reason: 'a block over the cutoff kept a ref older than it',
    );
    expect(await store.minuteCounts(straddle, edge ~/ 60000 - 1, edge ~/ 60000), [
      (minute: edge ~/ 60000, count: 1),
    ], reason: 'a block over the cutoff kept a minute older than it');
    expect(
      await store.moderation(straddle, edge - 60000, edge - 60000),
      isEmpty,
      reason: 'a block over the cutoff kept moderation older than it',
    );
    expect(
      [for (final b in await store.blocksAround(straddle, edge, 10, 10)) b.startTs],
      [DateTime.utc(2026, 8, 31, 23).millisecondsSinceEpoch],
      reason: 'the block over the cutoff itself stays',
    );
    final left = await store.blocksAround(_channel, DateTime.utc(2026, 9, 25).millisecondsSinceEpoch, 10, 10);
    expect(
      [for (final b in left) DateTime.fromMillisecondsSinceEpoch(b.startTs, isUtc: true)],
      [DateTime.utc(2026, 8, 5, 22), DateTime.utc(2026, 9, 25)],
      reason: 'the block overlapping the pinned day survives',
    );
    await store.putStream(channel: _channel, id: 'old', startedTs: DateTime.utc(2026, 8, 1).millisecondsSinceEpoch);
    await store.endStream('old', DateTime.utc(2026, 8, 1, 3).millisecondsSinceEpoch);
    await store.putStream(channel: _channel, id: 'live', startedTs: DateTime.utc(2026, 8, 1).millisecondsSinceEpoch);
    await store.prune(now);
    expect(
      [for (final s in await store.streams(_channel, 0)) s.id],
      ['live'],
      reason: 'an ended broadcast past retention goes, a live one stays',
    );
    expect(
      (await store.streams(_channel, 0)).single.endedTs,
      isNull,
      reason: 'quiet chat does not end a live broadcast',
    );
    await store.endStream('live', now.millisecondsSinceEpoch);
    expect(
      await store.putStream(channel: _channel, id: 'live', startedTs: 0),
      isTrue,
      reason: 'a reopen is a change open pages must reload for',
    );
    expect((await store.streams(_channel, 0)).single.endedTs, isNull, reason: 'an ended id seen live again reopens');
    expect(
      await store.putStream(channel: _channel, id: 'live', startedTs: 0),
      isFalse,
      reason: 'a poll of a live stream changes nothing',
    );
    final day = DateTime.utc(2026, 8, 6).millisecondsSinceEpoch;
    expect([for (final p in await store.pins(_channel)) p.startTs], [day], reason: 'a pinned day reads back');
    // Kept seven hours behind UTC, released from the day it shows on here.
    await store.addPin(
      _channel,
      DateTime.utc(2026, 8, 7, 7).millisecondsSinceEpoch,
      DateTime.utc(2026, 8, 8, 6, 59).millisecondsSinceEpoch,
      'day',
    );
    for (final d in [6, 7]) {
      await store.removePin(
        _channel,
        DateTime.utc(2026, 8, d).millisecondsSinceEpoch,
        DateTime.utc(2026, 8, d, 23, 59).millisecondsSinceEpoch,
        'day',
      );
    }
    expect(await store.pins(_channel), isEmpty, reason: 'a day kept in another time zone could never be released');
    expect(await store.prune(now), 1, reason: 'an unpinned day is pruned like any other');
    await put(DateTime.utc(2026, 8, 2), DateTime.utc(2026, 8, 2, 1));
    now = now.add(const Duration(minutes: 30));
    expect(await store.pruneIfDue(), 0, reason: 'at most hourly');
    now = now.add(const Duration(minutes: 31));
    expect(await store.pruneIfDue(), 1);

    final hour = [
      for (final h in [1, 2, 3]) DateTime.utc(2026, 9, 30, h).millisecondsSinceEpoch,
    ];
    for (final ts in hour) {
      await store.appendBlock(
        channel: 'busy',
        startTs: ts,
        endTs: ts + 1000,
        count: 0,
        data: Uint8List(1000),
        minutes: const {},
      );
    }
    await store.addPin('busy', hour[2], hour[2] + 1000, 'day');
    expect(await store.keptBytes(), 1000);
    ArchiveStore.channelCapBytes = 1500;
    addTearDown(() => ArchiveStore.channelCapBytes = null);
    expect(await store.prune(now), 1, reason: 'one block past the cap');
    expect(
      [for (final b in await store.blocksAround('busy', hour[1], 10, 10)) b.startTs],
      [hour[1], hour[2]],
      reason: 'a kept day stays and never counts toward the cap',
    );
    await store.close();
  });

  test('a cap prune drops the thread refs of its blocks', () async {
    final path = _newPath();
    final now = DateTime.utc(2026, 10, 1);
    final store = await _open(path, now: () => now);
    final hour = [
      for (final h in [1, 2, 3]) DateTime.utc(2026, 10, 1, h),
    ];
    for (var i = 0; i < hour.length; i++) {
      final ts = hour[i].millisecondsSinceEpoch;
      await store.appendBlock(
        channel: _channel,
        startTs: ts,
        endTs: ts + 1000,
        count: 0,
        data: Uint8List(1000),
        minutes: const {},
        refs: {_id(i): (ts: ts + 1, count: 1, author: 'a', preview: 'p')},
      );
    }
    ArchiveStore.channelCapBytes = 2000;
    addTearDown(() => ArchiveStore.channelCapBytes = null);
    expect(await store.prune(now), 1, reason: 'one block past the cap');
    await store.close();

    expect(await _orphanThreadRefs(path), isEmpty, reason: 'a block dropped by the cap left its refs in the index');
  });

  test('upkeep runs one idle step and the clocks survive a reopen', () async {
    var now = _t0.add(const Duration(days: 1));
    final path = _newPath();
    var store = await _open(path, now: () => now);
    final writer = _writer(store, sealCount: 1);
    for (var i = 0; i < 3; i++) {
      writer.add(_channel, _msg(i));
      await writer.settled();
    }
    expect(await store.newestBlocks(_channel, 10), hasLength(3));
    // The open and the hourly prune leave upkeep to an idle call.
    expect(await store.pruneIfDue(), 0);
    expect(await store.newestBlocks(_channel, 10), hasLength(3), reason: 'opening the archive must not run upkeep');
    expect(store.upkeepDue, isTrue, reason: 'no upkeep has finished yet');
    await store.upkeepIfDue();
    expect(await store.newestBlocks(_channel, 10), hasLength(1), reason: 'one step per idle pass, not the whole queue');
    expect(store.upkeepDue, isTrue, reason: 'one step of the queue does not finish it');
    await store.close();

    store = await _open(path, now: () => now);
    expect(store.upkeepDue, isTrue, reason: 'a pass stopped part way runs again at the next launch');
    await _upkeep(store);
    expect(store.upkeepDue, isFalse);
    now = now.add(const Duration(hours: 23));
    expect(store.upkeepDue, isFalse, reason: 'a day must pass');
    await store.close();

    store = await _open(path, now: () => now);
    expect(store.upkeepDue, isFalse, reason: 'the upkeep clock survives a reopen');
    now = now.add(const Duration(hours: 2));
    expect(store.upkeepDue, isTrue);

    // The prune clock survives a reopen too: an old row waits out the hour.
    expect(await store.pruneIfDue(), 0);
    final old = now.subtract(const Duration(days: 40));
    await store.appendBlock(
      channel: _channel,
      startTs: old.millisecondsSinceEpoch,
      endTs: old.millisecondsSinceEpoch + 1000,
      count: 0,
      data: ArchiveBlock.encode(const []),
      minutes: const {},
    );
    await store.close();

    now = now.add(const Duration(minutes: 10));
    store = await _open(path, now: () => now);
    expect(await store.newestBlocks(_channel, 10), hasLength(2), reason: 'a relaunch within the hour keeps the row');
    expect(await store.pruneIfDue(), 0, reason: 'at most hourly across launches');
    await store.close();

    now = now.add(const Duration(hours: 2));
    store = await _open(path, now: () => now);
    expect(await store.newestBlocks(_channel, 10), hasLength(1), reason: 'an hour later the prune runs again');
    await store.close();
  });

  test('streams never run past the twitch 48 hour cap', () async {
    // A live end past the cap clamps where twitch would end it.
    final start = DateTime.utc(2026, 10, 1, 9);
    final live = await _open(_newPath(), now: () => _t0);
    await live.putStream(channel: _channel, id: 'long', startedTs: start.millisecondsSinceEpoch);
    await live.endStream('long', start.add(const Duration(hours: 60)).millisecondsSinceEpoch);
    expect(
      (await live.streams(_channel, 0)).single.endedTs,
      start.add(const Duration(hours: 48)).millisecondsSinceEpoch,
      reason: 'twitch ends a broadcast at 48 hours',
    );
    await live.close();

    // A live stream reopened past 48 hours ends there too,
    // whether or not it archived any chat.
    for (final withChat in [false, true]) {
      final path = _newPath();
      var store = await _open(path, now: () => _t0);
      await store.putStream(channel: _channel, id: 'long', startedTs: start.millisecondsSinceEpoch);
      if (withChat) {
        await store.appendBlock(
          channel: _channel,
          startTs: start.millisecondsSinceEpoch,
          endTs: start.add(const Duration(hours: 1)).millisecondsSinceEpoch,
          count: 1,
          data: ArchiveBlock.encode(const []),
          minutes: const {},
        );
      }
      await store.close();

      store = await _open(path, now: () => start.add(const Duration(days: 3)));
      final stream = (await store.streams(_channel, 0)).single;
      await store.close();
      expect(
        stream.endedTs,
        start.add(const Duration(hours: 48)).millisecondsSinceEpoch,
        reason: withChat
            ? 'a stream with archived chat still ends at 48 hours'
            : 'a quiet stream still ends at 48 hours',
      );
    }

    // An end written past the cap, as an older build left it, clamps on open.
    final path = _newPath();
    var store = await _open(path, now: () => _t0);
    await store.putStream(channel: _channel, id: 'long', startedTs: start.millisecondsSinceEpoch);
    await store.close();

    final db = await databaseFactoryFfi.openDatabase(path);
    await db.rawUpdate('UPDATE streams SET ended_at = ? WHERE stream_id = ?', [
      start.add(const Duration(hours: 60)).millisecondsSinceEpoch,
      'long',
    ]);
    await db.close();

    store = await _open(path, now: () => _t0);
    final stream = (await store.streams(_channel, 0)).single;
    await store.close();
    expect(
      stream.endedTs,
      start.add(const Duration(hours: 48)).millisecondsSinceEpoch,
      reason: 'an end past the cap still clamps to 48 hours',
    );
  });

  test('open ends a stale stream at its last archived minute', () async {
    final path = _newPath();
    final start = DateTime.utc(2026, 10, 1, 9);
    final startMinute = start.millisecondsSinceEpoch ~/ 60000;
    final next = start.add(const Duration(days: 2));
    var store = await _open(path, now: () => _t0);
    await store.putStream(channel: _channel, id: 'old', startedTs: start.millisecondsSinceEpoch);
    await store.putStream(channel: _channel, id: 'new', startedTs: next.millisecondsSinceEpoch);
    await store.appendBlock(
      channel: _channel,
      startTs: start.millisecondsSinceEpoch,
      endTs: next.millisecondsSinceEpoch,
      count: 3,
      data: ArchiveBlock.encode(const []),
      minutes: {startMinute: 1, startMinute + 1: 1, startMinute + 420: 1},
    );
    await store.close();

    store = await _open(path, now: () => _t0);
    final streams = await store.streams(_channel, 0);
    await store.close();

    expect(streams, hasLength(2));
    expect(
      streams.first.endedTs,
      (startMinute + 2) * 60000,
      reason: 'the end sits at the last minute before the long gap',
    );
    expect(streams.last.endedTs, isNull, reason: 'the newer stream is open');

    // A quiet latest stream ends after the gap at its last archived minute.
    {
      final path = _newPath();
      final start = DateTime.utc(2026, 10, 1, 9);
      final startMinute = start.millisecondsSinceEpoch ~/ 60000;
      var store = await _open(path, now: () => _t0);
      await store.putStream(channel: _channel, id: 'latest', startedTs: start.millisecondsSinceEpoch);
      await store.appendBlock(
        channel: _channel,
        startTs: start.millisecondsSinceEpoch,
        endTs: start.add(const Duration(hours: 2)).millisecondsSinceEpoch,
        count: 2,
        data: ArchiveBlock.encode(const []),
        minutes: {startMinute: 1, startMinute + 60: 1},
      );
      await store.close();

      store = await _open(path, now: () => start.add(const Duration(days: 2)));
      final streams = await store.streams(_channel, 0);
      await store.close();

      expect(streams.single.endedTs, (startMinute + 61) * 60000, reason: 'the last archived minute bounds the end');
    }
  });

  test('open leaves a stale stream alone without archived chat', () async {
    final path = _newPath();
    final start = DateTime.utc(2026, 10, 1, 9);
    var store = await _open(path, now: () => _t0);
    await store.putStream(channel: _channel, id: 'old', startedTs: start.millisecondsSinceEpoch);
    await store.putStream(
      channel: _channel,
      id: 'new',
      startedTs: start.add(const Duration(days: 2)).millisecondsSinceEpoch,
    );
    await store.close();

    store = await _open(path, now: () => _t0);
    final streams = await store.streams(_channel, 0);
    await store.close();

    expect(streams.first.endedTs, isNull, reason: 'nothing in the archive says when it ended');
  });

  test('an older database gains the read indexes on open', () async {
    final path = _newPath();
    final fromTs = _t0.millisecondsSinceEpoch;
    final store = await _open(path, now: _keptNow);
    await store.addModeration(_channel, 'troll', fromTs, fromTs + 1000);
    await store.close();
    // Roll the schema back to 13 as an older build left it.
    final db = await databaseFactoryFfi.openDatabase(path);
    await db.execute('DROP INDEX blocks_by_time');
    await db.execute('DROP INDEX blocks_by_span');
    await db.execute('DROP INDEX moderation_by_range');
    await db.execute('PRAGMA user_version = 13');
    await db.close();

    final again = await _open(path, now: _keptNow);
    expect(
      await again.moderation(_channel, fromTs, fromTs + 1000),
      hasLength(1),
      reason: 'the index migration lost moderation rows',
    );
    final check = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    final plan = await check.rawQuery('EXPLAIN QUERY PLAN DELETE FROM blocks WHERE end_ts < ?', [0]);
    final span = await check.rawQuery(
      'EXPLAIN QUERY PLAN SELECT MAX(end_ts - start_ts) FROM blocks '
      'WHERE channel = ?',
      [_channel],
    );
    final moderation = await check.rawQuery(
      'EXPLAIN QUERY PLAN SELECT login, from_ts, to_ts, at_ts FROM moderation '
      'WHERE channel = ? AND to_ts >= ? AND from_ts <= ?',
      [_channel, fromTs, fromTs + 1000],
    );
    final columns = await check.rawQuery('PRAGMA index_info(moderation_by_range)');
    await check.close();
    await again.close();
    expect(
      [for (final r in plan) r['detail']],
      contains(contains('blocks_by_time')),
      reason: 'retention reads every block page without it',
    );
    expect(
      [for (final r in span) r['detail']],
      contains(contains('blocks_by_span')),
      reason: 'a read scans every block row without the covering index',
    );
    expect([for (final r in columns) r['name']], ['channel', 'to_ts', 'from_ts', 'login', 'at_ts']);
    expect(
      [for (final r in moderation) r['detail']],
      contains(contains('USING COVERING INDEX moderation_by_range')),
      reason: 'a moderation read scans the channel without the range index',
    );
  });

  test('a launch drops users, roots and words no kept row needs', () async {
    final old = _t0.millisecondsSinceEpoch;
    var now = _t0;
    final path = _newPath();
    var store = await _open(path, now: () => now);
    var writer = _writer(store);
    // Bob's rows age out, with a thread root and words only they use.
    for (var i = 0; i < 300; i++) {
      writer.add(
        _channel,
        _msg(i, login: 'bob', tsMs: old + i * 1000)
          ..text = 'olda$i oldb$i oldc$i oldd$i'
          ..replyThreadRootId = _id(0),
      );
    }
    await writer.flush();
    final recent = _t0.add(const Duration(days: 39)).millisecondsSinceEpoch;
    writer.add(_channel, _msg(300, tsMs: recent)..text = 'freshword');
    await writer.dispose();

    // The launch prunes. Upkeep waits for idle passes, which stand in for
    // the app sitting still while chat arrives. Carol's row is in the
    // writer's tail as they run.
    now = _t0.add(const Duration(days: 40));
    store = await _open(path, now: () => now);
    writer = _writer(store);
    writer.add(_channel, _msg(301, login: 'carol', tsMs: recent + 1000));
    await writer.settled();
    await _upkeep(store);
    await writer.dispose();

    store = await _open(path, now: () => now);
    final logins = {for (final (_, w) in (await store.tables(_channel)).whos.entries) w.login};
    expect(logins, {'alice', 'carol'}, reason: 'held rows keep their user');
    expect((await store.wordIds(['old'])).single, isEmpty, reason: 'words only pruned rows held are gone');
    expect(
      [for (final m in await _reader(store).search(_channel, 'freshword')) m.text],
      ['freshword'],
      reason: 'kept words still find their rows after renumbering',
    );
    final db = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    expect(
      (await db.rawQuery('SELECT count(*) AS n FROM ref_ids')).first['n'],
      0,
      reason: 'a root goes with its last reply',
    );
    await db.close();
    writer = _writer(store);
    writer.add(_channel, _msg(302, login: 'bob', tsMs: recent + 2000));
    await writer.flush();
    expect(
      [for (final m in await _reader(store).newestRows(_channel, 10)) m.login],
      ['alice', 'carol', 'bob'],
      reason: 'kept users read back after a restart, a returning one anew',
    );
    await writer.dispose();
  });

  test('pruning compacts a mostly dead user table and names survive', () async {
    final old = _t0.millisecondsSinceEpoch;
    var now = _t0;
    final path = _newPath();
    var store = await _open(path, now: () => now);
    var writer = _writer(store, sealCount: 4);
    // Eight chatters age out; two stay, so the who table is mostly gaps.
    for (var i = 0; i < 8; i++) {
      writer.add(_channel, _msg(i, login: 'gone$i', tsMs: old + i * 1000));
    }
    final recent = _t0.add(const Duration(days: 39)).millisecondsSinceEpoch;
    writer.add(_channel, _msg(8, login: 'stays', tsMs: recent));
    writer.add(_channel, _msg(9, login: 'kept', tsMs: recent + 1000));
    await writer.dispose();

    now = _t0.add(const Duration(days: 40));
    store = await _open(path, now: () => now);
    writer = _writer(store);
    await store.pruneUsers();
    final t = await store.tables(_channel);
    expect(t.nextWho, 2, reason: 'the gaps closed');

    writer.add(_channel, _msg(10, login: 'fresh', tsMs: recent + 2000));
    await writer.dispose();
    store = await _open(path, now: () => now);
    final reader = _reader(store);
    expect(
      [for (final m in await reader.newestRows(_channel, 10)) m.login],
      ['stays', 'kept', 'fresh'],
      reason: 'rows name the right chatter after renumbering and a restart',
    );
    final found = await reader.find(
      ArchiveTerms(sender: (login, _) => login == 'kept'),
      (m) => m.login == 'kept',
      limit: 10,
    );
    expect([for (final m in found) m.login], ['kept'], reason: 'the search index follows the new ids');
    await store.close();
  });

  test('user tables cache reads and reload after going stale', () async {
    final path = _newPath();
    var now = _keptNow();
    var store = await _open(path, now: () => now);
    final writer = _writer(store, sealCount: 2);
    writer.add(_channel, _msg(0, login: 'alice'));
    writer.add(_channel, _msg(1, login: 'bobby'));
    await writer.flush();
    // Upkeep runs with the writer done with the channel.
    store.writing = (_) => false;

    await _reader(store).newestRows(_channel, 10);
    final read = await store.tables(_channel);
    await store.pruneUsers();
    expect(await store.tables(_channel), same(read), reason: 'a read within the window keeps the tables cached');
    // Stamp the prune clock so the reopen has no maintenance to run before
    // the reads build their partial cache.
    await store.pruneIfDue();
    now = now.add(ArchiveStore.keepTablesAfterRead);
    await store.pruneUsers();
    expect(await store.tables(_channel), isNot(same(read)), reason: 'a stale read leaves the tables to reload');
    now = now.add(const Duration(minutes: 10));
    await store.close();

    store = await _open(path, now: () => now);
    final reader = _reader(store);
    // The first read caches only the state it names (bobby).
    expect((await reader.newestRows(_channel, 1)).single.login, 'bobby');
    // The next names another state, which the cache must load and merge.
    expect(
      [for (final m in await reader.newestRows(_channel, 100)) m.login],
      ['alice', 'bobby'],
      reason: 'a cached partial table gains the states a later read needs',
    );
    await store.close();
  });

  test('reader returns rows in order across blocks and skips damage', () async {
    final store = await _open(_newPath());
    final writer = _writer(store, sealCount: 4);
    for (var i = 0; i < 10; i++) {
      // Row 5 arrives with an older timestamp than row 4.
      writer.add(_channel, _msg(i, tsMs: _t0.millisecondsSinceEpoch + (i == 5 ? 3500 : i * 1000)));
    }
    await writer.flush();
    final reader = _reader(store);

    final newest = await reader.newestRows(_channel, 7);
    expect(
      [for (final m in newest) m.messageId],
      [
        for (final i in [3, 5, 4, 6, 7, 8, 9]) _id(i),
      ],
      reason: 'timestamp order across blocks, 5 sorts before 4',
    );
    expect(newest.every((m) => m.isHistory), true);

    final around = await reader.blocksAround(_channel, _t0.add(const Duration(seconds: 5)), before: 1, after: 1);
    expect(around.length, 3);
    expect([for (final b in around) b.rows.length], [4, 4, 2]);
    expect(around[1].rows.first.messageId, _id(5));
    final one = await reader.blockAt(_channel, around[2].key);
    expect(one!.rows.map((m) => m.messageId), [_id(8), _id(9)]);
    expect(await reader.blockAt(_channel, 99999), isNull);

    await store.appendBlock(
      channel: _channel,
      startTs: _t0.millisecondsSinceEpoch + 20000,
      endTs: _t0.millisecondsSinceEpoch + 21000,
      count: 2,
      data: Uint8List.fromList([1, 2, 3]),
      minutes: const {},
    );
    final all = await reader.blocksAround(_channel, _t0, before: 0, after: 10);
    expect(all.length, 3, reason: 'the damaged block is skipped');
    await store.close();
  });

  test('paging the archive both ways yields every row once, in order', () async {
    final store = await _open(_newPath());
    final writer = _writer(store, sealCount: 5);
    // Rows 10-12 share one millisecond and straddle a block seam; row 21
    // arrives late with an older timestamp, so two blocks overlap in time.
    int ts(int i) => _t0.millisecondsSinceEpoch + (i >= 10 && i <= 12 ? 10000 : (i == 21 ? 14500 : i * 1000));
    for (var i = 0; i < 23; i++) {
      writer.add(_channel, _msg(i, tsMs: ts(i)));
    }
    await writer.flush();
    // Rows 23-25 stay in the writer's tail, not yet in any block.
    for (var i = 23; i < 26; i++) {
      writer.add(_channel, _msg(i, tsMs: ts(i)));
    }
    await writer.settled();
    final source = ArchiveHistorySource(
      _channel,
      _reader(store, writer: writer),
      now: () => _t0.add(const Duration(hours: 1)),
    );
    final expected = [
      for (final i in [for (var i = 0; i < 26; i++) i]..sort((a, b) => ts(a).compareTo(ts(b)))) _id(i),
    ];
    // Rows sharing a millisecond may come in either order; the rest must
    // be in time order.
    List<int> times(HistoryWindow w) => [for (var p = w.first; p < w.end; p++) w[p].timestamp.millisecondsSinceEpoch];
    final sortedTimes = [for (var i = 0; i < 26; i++) ts(i)]..sort();

    final w = HistoryWindow(now: source.now)..reset(await source.newest());
    while (w.prepend(await source.older(w[w.first].timestamp)) > 0) {}
    expect(
      [for (var p = w.first; p < w.end; p++) w[p].messageId]..sort(),
      [...expected]..sort(),
      reason: 'walking older lost or repeated a row',
    );
    expect(times(w), sortedTimes, reason: 'walking older broke time order');

    w.reset(await source.around(_t0));
    while (w.append(await source.newer(w[w.end - 1].timestamp)) > 0) {}
    expect(
      [for (var p = w.first; p < w.end; p++) w[p].messageId]..sort(),
      [...expected]..sort(),
      reason: 'walking newer lost or repeated a row',
    );
    expect(times(w), sortedTimes, reason: 'walking newer broke time order');
    await store.close();
  });

  test('a stream keeps its VOD through polls, and the rail buckets', () async {
    final store = await _open(_newPath());
    final reader = _reader(store);
    final t0 = _t0.millisecondsSinceEpoch;
    await store.putStream(channel: _channel, id: 's1', startedTs: t0);
    await store.setVod('s1', 'v9');
    expect(
      await store.putStream(channel: _channel, id: 's1', startedTs: t0),
      isFalse,
      reason: 'a live poll changes nothing',
    );
    await store.endStream('s1', t0 + 3600000);
    final streams = await reader.streams(
      _channel,
      _t0.subtract(const Duration(days: 1)),
      _t0.add(const Duration(days: 1)),
    );
    expect(streams.single.vodId, 'v9', reason: 'the found VOD is remembered');

    final m0 = t0 ~/ 60000;
    await store.appendBlock(
      channel: _channel,
      startTs: t0,
      endTs: t0 + 8 * 60000,
      count: 9,
      data: ArchiveBlock.encode(const []),
      minutes: {m0: 3, m0 + 1: 2, m0 + 7: 4},
    );
    final rail = await ArchiveHistorySource(
      _channel,
      reader,
      now: () => _t0.add(const Duration(hours: 1)),
    ).rail(streams);
    expect(rail, isNotNull);
    const five = Duration(minutes: 5);
    expect(rail!.from, _t0);
    expect(
      [
        rail.countBetween(_t0, _t0.add(five)),
        rail.countBetween(_t0.add(five), _t0.add(five * 2)),
        rail.countBetween(_t0, rail.to),
      ],
      [5, 4, 9],
      reason: 'minutes land in their five minute buckets, none lost',
    );

    // A day kept past retention stays on the calendar.
    final old = t0 - 60 * Duration.millisecondsPerDay;
    await store.appendBlock(
      channel: _channel,
      startTs: old,
      endTs: old + 60000,
      count: 1,
      data: ArchiveBlock.encode(const []),
      minutes: {old ~/ 60000: 1},
    );
    await store.addPin(_channel, old, old + Duration.millisecondsPerDay - 1, ArchiveReader.dayPin);
    final kept = await ArchiveHistorySource(
      _channel,
      reader,
      now: () => _t0.add(const Duration(hours: 1)),
    ).rail(streams);
    expect(
      kept!.from.millisecondsSinceEpoch,
      old,
      reason: 'a kept day older than retention vanished from the calendar',
    );
    await store.close();
  });

  test('moderation after a seal shows on read, scoped to its rows', () async {
    final store = await _open(_newPath());
    final writer = _writer(store, sealCount: 4);
    for (var i = 0; i < 8; i++) {
      writer.add(_channel, _msg(i, login: i.isEven ? 'troll' : 'alice'));
    }
    await writer.flush();
    // A ban covering rows 0-5 and a single delete of alice's row 7.
    await store.addModeration(
      _channel,
      'troll',
      _t0.millisecondsSinceEpoch,
      _t0.add(const Duration(seconds: 5)).millisecondsSinceEpoch,
    );
    final deletedAt = _t0.add(const Duration(minutes: 3));
    await store.addModeration(
      _channel,
      'alice',
      _t0.add(const Duration(seconds: 7)).millisecondsSinceEpoch,
      _t0.add(const Duration(seconds: 7)).millisecondsSinceEpoch,
      atTs: deletedAt.millisecondsSinceEpoch,
    );
    final rows = await _reader(store).rowsNear(_channel, _t0, before: 0, after: 4);
    expect(
      [
        for (final m in rows)
          if (m.deleted) m.text.split(' ').last,
      ],
      ['0', '2', '4', '7'],
      reason: 'row 6 is after the ban; alice rows 1-5 were never deleted',
    );
    expect(
      [for (final m in rows) ?m.deletedAt?.millisecondsSinceEpoch],
      [
        for (var i = 0; i < 3; i++) _t0.add(const Duration(seconds: 5)).millisecondsSinceEpoch,
        deletedAt.millisecondsSinceEpoch,
      ],
      reason: 'a replay fades each row when its moderation happened',
    );
    await store.close();
  });

  test('set history records fetches, live changes and badges', () async {
    final store = await _open(_newPath());
    final archive = SetHistory(Future.value(store));
    Emote seven(String id, String code) => Emote(id: id, code: code, meta: const SevenTvMeta(), scales: const {});
    final a = seven('1', 'catJAM');
    final b = seven('2', 'PogU');
    final c = seven('3', 'Clap');
    DateTime at(int s) => _t0.add(Duration(seconds: s));
    Future<List<String>> codesAt(int s) async => [
      for (final k in (await archive.observedAt(SetHistory.emoteKind, 'chan', 'sevenTv', at(s))).keys) k.split(':')[2],
    ]..sort();
    Future<void> fetch(int s, List<Emote> set) => archive.observeEmotes('chan', EmoteType.sevenTv, set, at: at(s));

    await archive.observeSevenTvDelta('chan', added: [c], at: at(5));
    expect(await codesAt(6), isEmpty, reason: 'a delta needs a base set');
    await fetch(10, [a, b]);
    await fetch(15, []); // a broken or cleared fetch records nothing
    await archive.observeSevenTvDelta('chan', added: [c], removedIds: ['1'], renamed: {'2': 'PogChamp'}, at: at(20));
    await fetch(30, [a, seven('2', 'PogChamp'), c]);
    expect(await codesAt(12), ['PogU', 'catJAM']);
    expect(await codesAt(16), ['PogU', 'catJAM'], reason: 'empty fetch skipped');
    expect(await codesAt(25), ['Clap', 'PogChamp']);
    expect(await codesAt(35), ['Clap', 'PogChamp', 'catJAM']);

    // A fresh archive reads the log back and diffs against it.
    final again = SetHistory(Future.value(store));
    await again.observeEmotes('chan', EmoteType.sevenTv, [a, seven('2', 'PogChamp'), c], at: at(40));
    final rows = await store.observations(SetHistory.emoteKind, 'chan', 'sevenTv');
    expect(rows, hasLength(3), reason: 'an unchanged fetch adds no row');
    expect(rows.last.seenMs, at(40).millisecondsSinceEpoch);
    expect(rows.first.added, {
      for (final e in [a, b]) SetHistory.emoteKey(e): jsonEncode(e.toJson()),
    }, reason: 'a whole observation keeps every definition');
    expect(rows.first.full, isTrue);

    // An emote fetch stores only the definitions it adds.
    final d = seven('4', 'DinoDance');
    await fetch(45, [a, seven('2', 'PogChamp'), c, d]);
    final grown = await store.observations(SetHistory.emoteKind, 'chan', 'sevenTv');
    expect(grown.last.full, isFalse);
    expect(grown.last.added, {
      SetHistory.emoteKey(d): jsonEncode(d.toJson()),
    }, reason: 'a diff stores only what it adds');

    // A redrawn badge keeps its set and version but is a new key.
    BadgeSet sub(String url) => BadgeSet(versions: {'0': BadgeVersion(imageUrl: url)});
    await archive.observeBadges('chan', {'subscriber': sub('old')}, at: at(10));
    await archive.observeBadges('chan', {'subscriber': sub('new')}, at: at(20));
    final badges = await archive.observedAt(SetHistory.badgeKind, 'chan', 'twitch', at(15));
    expect(badges.keys, ['subscriber/0/old']);
    await store.close();
  });

  test('observation pruning keeps the newest full snapshot', () async {
    final store = await _open(_newPath(), now: () => _t0);
    Emote seven(String id, String code) => Emote(id: id, code: code, meta: const SevenTvMeta(), scales: const {});
    final cat = seven('1', 'catJAM');
    final pogs = seven('2', 'PogU');
    final clap = seven('3', 'Clap');
    final dino = seven('4', 'DinoDance');
    int at(int daysAgo) => _t0.subtract(Duration(days: daysAgo)).millisecondsSinceEpoch;
    Future<void> put(int daysAgo, {required bool full, List<Emote> added = const [], List<Emote> removed = const []}) =>
        store.addObservation(
          SetHistory.emoteKind,
          'chan',
          EmoteType.sevenTv.name,
          SetObservation(
            atMs: at(daysAgo),
            seenMs: at(daysAgo),
            full: full,
            added: {for (final e in added) SetHistory.emoteKey(e): jsonEncode(e.toJson())},
            removed: [for (final e in removed) SetHistory.emoteKey(e)],
            hash: 'h$daysAgo',
          ),
        );

    await put(60, full: true, added: [cat]);
    await put(50, full: false, added: [pogs]);
    await put(40, full: true, added: [cat, clap]);
    await put(35, full: false, added: [dino], removed: [clap]);

    expect(
      await store.observations(SetHistory.emoteKind, 'chan', EmoteType.sevenTv.name),
      hasLength(4),
      reason: 'opening the archive must not prune observations',
    );

    // Retention runs in upkeep, not at open.
    await _upkeep(store);
    final kept = await store.observations(SetHistory.emoteKind, 'chan', EmoteType.sevenTv.name);
    expect(
      [for (final row in kept) (row.atMs, row.full)],
      [(at(40), true), (at(35), false)],
      reason: 'a base older than retention stays with the rows after it',
    );
    expect(await store.pruneObservations(_t0), 0, reason: 'a second pass finds nothing');

    final sets = await SetHistory(Future.value(store)).load('chan');
    expect(
      sets!.emotesAt(at(45))!.keys,
      containsAll(['catJAM', 'Clap']),
      reason: 'a row older than the kept snapshot still renders',
    );
    expect(
      sets.emotesAt(at(20))!.keys,
      containsAll(['catJAM', 'DinoDance']),
      reason: 'the kept delta still applies to its base',
    );
    await store.close();
  });

  group('edits', () {
    test('upkeep bakes pending edits and clears the table', () async {
      final store = await _open(_newPath());
      final writer = _writer(store, sealCount: 4);
      for (var i = 0; i < 8; i++) {
        writer.add(_channel, _msg(i));
      }
      await writer.flush();
      await store.addEdits(_channel, [_id(1)], ArchiveEdit.remove);
      await store.addEdits(_channel, [_id(2)], ArchiveEdit.deleted);
      // An id no block holds must not keep the table alive.
      await store.addEdits(_channel, [_id(99)], ArchiveEdit.deleted);

      // A read applies the pending edits before any bake runs.
      final overlaid = await _reader(store).newestRows(_channel, 100);
      expect(
        [for (final m in overlaid) m.messageId],
        [
          for (final i in [0, 2, 3, 4, 5, 6, 7]) _id(i),
        ],
        reason: 'the removed row is gone',
      );
      expect(
        overlaid.firstWhere((m) => m.messageId == _id(2)).deleted,
        isTrue,
        reason: 'the deleted row keeps its place',
      );

      final counts = [for (final b in await store.newestBlocks(_channel, 100)) b.count].fold<int>(0, (a, b) => a + b);
      final minutes = await _reader(store).minuteCounts(_channel, _t0, _t0.add(const Duration(hours: 1)));
      final minutesBefore = minutes.fold<int>(0, (n, m) => n + m.count);
      expect(await store.bakeEdits(), 2, reason: 'two ids were in blocks');
      expect(await store.edits(_channel), isEmpty, reason: 'the table cleared');
      expect(
        [for (final b in await store.newestBlocks(_channel, 100)) b.count].fold<int>(0, (a, b) => a + b),
        counts - 1,
        reason: 'the removed row left the block count',
      );
      expect(
        (await _reader(
          store,
        ).minuteCounts(_channel, _t0, _t0.add(const Duration(hours: 1)))).fold<int>(0, (n, m) => n + m.count),
        minutesBefore - 1,
        reason: 'the removed row left its minute bucket',
      );
      // No pending edit remains, so a read shows the baked block itself.
      final rows = await _reader(store).newestRows(_channel, 100);
      expect(rows.any((m) => m.messageId == _id(1)), isFalse);
      expect(rows.firstWhere((m) => m.messageId == _id(2)).deleted, isTrue);
      expect(await store.bakeEdits(), 0, reason: 'nothing left to bake');

      await store.addEdits(_channel, [for (var i = 4; i < 8; i++) _id(i)], ArchiveEdit.remove);
      await store.bakeEdits();
      expect(await store.newestBlocks(_channel, 100), hasLength(1), reason: 'a block emptied by edits is deleted');
      await store.close();
    });

    test('a bake past its window keeps older edits pending', () async {
      final store = await _open(_newPath());
      final writer = _writer(store, sealCount: 1);
      for (var i = 0; i < ArchiveStore.bakeWindow + 2; i++) {
        writer.add(_channel, _msg(i));
      }
      await writer.flush();
      await store.addEdits(_channel, [_id(0)], ArchiveEdit.remove);

      expect(await store.bakeEdits(), 0, reason: 'the edit sits in a block past the window');
      expect(await store.edits(_channel), hasLength(1), reason: 'a bake dropped an edit it never read');
      expect(
        [for (final m in await _reader(store).newestRows(_channel, 1000)) ?m.messageId],
        isNot(contains(_id(0))),
        reason: 'a pending edit past the window still applies on read',
      );
      await store.close();
    });

    test('baking keeps an edit for an id the writer still holds', () async {
      final store = await _open(_newPath());
      final writer = _writer(store);
      writer.add(_channel, _msg(0));
      await writer.flush();
      await store.addEdits(_channel, [_id(99)], ArchiveEdit.deleted);
      expect(await store.bakeEdits(held: (_) => {_id(99)}), 0, reason: 'a held id was baked');
      expect(await store.edits(_channel), hasLength(1), reason: 'a sealing id was cleared');
      expect(await store.bakeEdits(held: (_) => const {}), 0);
      expect(await store.edits(_channel), isEmpty, reason: 'an unheld, absent id must clear');
      await store.close();
    });

    test('an id in a seal still writing is not cleared', () async {
      final store = await _open(_newPath());
      final gate = Completer<void>();
      final writer = ArchiveWriter(
        Future.value(store),
        sealCount: 2,
        encode: (rows) async {
          await gate.future;
          return ArchiveBlock.encode(rows);
        },
      );
      // Warm the tables, then a second row seals both into a block.
      writer.add(_channel, _msg(0));
      await writer.settled();
      writer.add(_channel, _msg(1));
      // Let the seal reach the encoder, so the rows live only in the seal.
      await Future<void>.delayed(Duration.zero);
      await writer.recordEdits(_channel, [_id(1)], ArchiveEdit.deleted);
      expect(await store.edits(_channel), hasLength(1), reason: 'a sealing row must take a store edit');
      await store.bakeEdits(held: writer.heldIds);
      expect(
        await store.edits(_channel),
        hasLength(1),
        reason: 'the edit for a sealing row was cleared before it committed',
      );
      gate.complete();
      await writer.settled();
      await store.close();
    });

    test('an edit on a row still in the tail changes it there', () async {
      final store = await _open(_newPath());
      final writer = _writer(store);
      for (var i = 0; i < 3; i++) {
        writer.add(_channel, _msg(i));
      }
      await writer.settled();
      await writer.recordEdits(_channel, [_id(1)], ArchiveEdit.remove);
      await writer.recordEdits(_channel, [_id(2)], ArchiveEdit.deleted);
      expect(
        [for (final m in writer.unsealed(_channel)) m.messageId],
        [_id(0), _id(2)],
        reason: 'the removed tail row left before any seal',
      );
      expect(writer.unsealed(_channel).last.deleted, isTrue);
      await writer.flush();
      expect(await store.edits(_channel), isEmpty, reason: 'a tail row needs no store edit');
      final rows = await _reader(store).newestRows(_channel, 10);
      expect([for (final m in rows) m.messageId], [_id(0), _id(2)]);
      expect(rows.last.deleted, isTrue);
      await store.close();
    });
  });

  test('user history pages by exact login and user id', () async {
    final store = await _open(_newPath());
    final writer = _writer(store, sealCount: 4);
    for (var i = 0; i < 6; i++) {
      writer.add(_channel, _msg(i * 2, login: 'alice'));
      writer.add(_channel, _msg(i * 2 + 1, login: 'bob'));
    }
    writer.add(_channel, _msg(40, login: 'renamed')..userId = '999');
    await writer.flush();
    final reader = _reader(store);

    final first = await reader.userRows(_channel, 'ALICE', limit: 2);
    expect(
      [for (final m in first) m.text],
      [_msg(10, login: 'alice').text, _msg(8, login: 'alice').text],
      reason: 'exact login, case-insensitive, newest first',
    );
    final older = await reader.userRows(
      _channel,
      'alice',
      limit: 2,
      before: first.last.timestamp.add(const Duration(milliseconds: 1)),
    );
    expect(
      [for (final m in older) m.text],
      [_msg(8, login: 'alice').text, _msg(6, login: 'alice').text],
      reason:
          'the page repeats its edge row so a reply at the same time is not '
          'lost; the card dedupes it',
    );
    expect(
      await reader.userRows(_channel, 'alice', limit: 50),
      hasLength(6),
      reason: 'other chatters and the renamed login stay out',
    );
    expect(
      [for (final m in await reader.userRows(_channel, 'alice', userId: '999', limit: 50)) m.login],
      contains('renamed'),
      reason: 'the stable user id reaches a renamed login',
    );
    await store.close();
  });

  group('thread index', () {
    test('a single reply thread still opens from the archive', () async {
      var now = _t0.add(const Duration(minutes: 1));
      final (store, _) = await _sealedReplies(_newPath(), count: 1, now: () => now);
      expect(await _recent(store), isEmpty, reason: 'the Active list hides one-reply roots');

      // The Active list never read that preview, so pruning it is safe.
      now = now.add(threadReplyWindow * 2);
      await store.pruneThreadRoots();
      expect(
        [for (final m in await _reader(store).threadRows(_channel, _id(0))) m.text],
        ['message number 1'],
        reason: 'the reply left the openable thread',
      );
      await store.close();
    });

    test('a thread preview comes from its first reply, then expires', () async {
      var now = _t0.add(const Duration(minutes: 1));
      final store = await _open(_newPath(), now: () => now);
      final writer = _writer(store, sealCount: 4);
      writer.add(
        _channel,
        _msg(1, replyToUser: 'rootuser', replyToText: 'root text')
          ..replyToParentId = _id(0)
          ..replyThreadRootId = _id(0),
      );
      // Replies to replies do not carry the root's own words.
      writer.add(
        _channel,
        _msg(2, replyToUser: 'someone', replyToText: 'not the root')
          ..replyToParentId = _id(1)
          ..replyThreadRootId = _id(0),
      );
      writer.add(
        _channel,
        _msg(3, replyToUser: 'someone', replyToText: 'not the root')
          ..replyToParentId = _id(2)
          ..replyThreadRootId = _id(0),
      );
      await writer.flush();

      var recent = await _recent(store);
      expect(recent.single.author, 'rootuser');
      expect(recent.single.preview, 'root text');

      now = now.add(threadReplyWindow * 2);
      await store.pruneThreadRoots();
      recent = await _recent(store);
      expect(recent.single.author, isEmpty, reason: 'a preview outside the window stayed');
      expect(await store.threadBlocks(_channel, _id(0)), hasLength(1), reason: 'the thread left the reply index');
      await store.close();
    });

    test('reply counts are exact and order the recent roots', () async {
      final (store, writer) = await _sealedReplies(_newPath());
      TwitchMessage to(String root, int i, int ts) =>
          _msg(i, tsMs: _t0.add(Duration(seconds: ts)).millisecondsSinceEpoch)
            ..replyToParentId = root
            ..replyThreadRootId = root;
      // The shorter thread is also the newer one, so counts must win.
      for (var i = 20; i < 23; i++) {
        writer.add(_channel, to(_id(9), i, 100 + i));
      }
      await writer.flush();

      expect(await store.threadBlocks(_channel, _id(0)), hasLength(2), reason: 'two blocks of four replies');
      final recent = await _recent(store);
      expect(
        [for (final r in recent) (r.rootId, r.replies)],
        [(_id(0), 8), (_id(9), 3)],
        reason: 'reply counts, longest first',
      );
      final limited = await _recent(store, 1);
      expect([for (final r in limited) r.rootId], [_id(0)]);
      await store.close();
    });

    test('a merge carries the thread refs to the new block', () async {
      final (store, _) = await _sealedReplies(_newPath(), now: () => _t0.add(const Duration(hours: 2)));
      expect(await store.threadBlocks(_channel, _id(0)), hasLength(2));

      expect(await store.compact(_t0.add(const Duration(hours: 2))), 1);
      final blocks = await store.threadBlocks(_channel, _id(0));
      expect(blocks, hasLength(1), reason: 'the merge dropped its refs');
      expect(await store.blockAt(_channel, blocks.single), isNotNull);
      final recent = await _recent(store);
      expect(recent.single.replies, 8, reason: 'a merge doubled the count');
      await store.close();
    });

    test('a merge rewrites recorded locations with the merged block', () async {
      final path = _newPath();
      final store = await _open(path, now: () => _t0.add(const Duration(hours: 2)));
      final writer = _writer(store, sealCount: 4);
      // Two small threaded blocks where each reply's parent sits in its own
      // block, so both blocks record locations.
      Future<void> thread(int base, String root) async {
        writer.add(_channel, _msg(base, tsMs: _t0.millisecondsSinceEpoch + base * 1000)..text = 'root $base');
        for (var i = 1; i <= 3; i++) {
          writer.add(
            _channel,
            _msg(
                base + i,
                tsMs: _t0.millisecondsSinceEpoch + (base + i) * 1000,
                replyToUser: 'rootuser',
                replyToText: 'root $base',
              )
              ..replyToParentId = _id(base)
              ..replyThreadRootId = root,
          );
        }
        await writer.flush();
      }

      await thread(10, _id(10));
      await thread(20, _id(20));
      for (final root in [_id(10), _id(20)]) {
        expect(await store.threadBlocks(_channel, root), hasLength(1));
      }
      expect(await store.compact(_t0.add(const Duration(hours: 2))), 1, reason: 'the two small blocks did not merge');
      final merged = await store.threadBlocks(_channel, _id(10));
      expect(merged, hasLength(1));
      expect(await store.threadBlocks(_channel, _id(20)), merged, reason: 'the merged block lost a thread');
      expect(await store.blockAt(_channel, merged.single), isNotNull);
      final recent = await store.recentThreads(_channel, _t0.subtract(const Duration(seconds: 1)));
      expect({for (final r in recent) r.rootId}, {_id(10), _id(20)});
      final check = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      final locs = await check.rawQuery('SELECT block_id, row_idx FROM ref_ids WHERE channel = ?', [_channel]);
      await check.close();
      expect(locs, hasLength(2), reason: 'the merge dropped recorded locations');
      expect(
        {for (final r in locs) r['block_id']},
        {merged.single},
        reason: 'recorded locations still name the merged-away blocks',
      );
      final kept = await databaseFactoryFfi.openDatabase(path);
      var hits = 0;
      for (final loc in locs) {
        final b = await kept.rawQuery('SELECT data FROM blocks WHERE id = ?', [loc['block_id']]);
        final rows = ArchiveBlock.decode(b.first['data']! as Uint8List);
        if (rows[loc['row_idx']! as int].messageId case final id? when id == _id(10) || id == _id(20)) hits++;
      }
      await kept.close();
      expect(hits, 2, reason: 'a rewritten location names the wrong row');
      expect(
        [for (final m in await _reader(store).threadRows(_channel, _id(10))) m.messageId],
        [_id(10), _id(11), _id(12), _id(13)],
        reason: 'the merged thread lost its root or replies',
      );
      await store.close();
    });

    test('a bake keeps its block indexed and drops a removed reply', () async {
      final (store, _) = await _sealedReplies(_newPath(), count: 4);
      expect(await store.threadBlocks(_channel, _id(0)), hasLength(1));

      await store.addEdits(_channel, [_id(3)], ArchiveEdit.remove);
      expect(await store.bakeEdits(), 1);
      expect((await _recent(store)).single.replies, 3, reason: 'a baked-away reply stayed counted');
      expect(await store.backfillWords(), 0, reason: 'a bake left its block unindexed');
      expect([for (final m in await _reader(store).search(_channel, 'number')) m.text]..sort(), [
        'message number 1',
        'message number 2',
        'message number 4',
      ]);
      await store.close();
    });

    test('a block emptied by edits drops its thread refs', () async {
      final path = _newPath();
      final (store, _) = await _sealedReplies(path, count: 4);
      expect(await store.threadBlocks(_channel, _id(0)), hasLength(1));

      await store.addEdits(_channel, [for (var i = 1; i <= 4; i++) _id(i)], ArchiveEdit.remove);
      expect(await store.bakeEdits(), 4);
      expect(await store.newestBlocks(_channel, 100), isEmpty, reason: 'a block emptied by edits is deleted');
      await store.close();

      expect(await _orphanThreadRefs(path), isEmpty, reason: 'an emptied block left its refs in the index');
    });

    test('a v16 archive gains the integer thread index on open', () async {
      final now = DateTime.now().toUtc();
      final path = _newPath();
      // Seal two blocks of a live thread plus one old block, then roll the
      // thread tables back to their v16 shapes with the same content a v16
      // build would have sealed: previewed roots, per-block ref rows and one
      // reply-parent row per referenced id.
      var store = await _open(path, now: () => now);
      var writer = _writer(store, sealCount: 4);
      final t0 = now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch;
      final oldTs = now.subtract(const Duration(days: 40)).millisecondsSinceEpoch;
      writer.add(_channel, _msg(0, tsMs: t0)..text = 'root text');
      for (var i = 1; i <= 3; i++) {
        writer.add(
          _channel,
          _msg(i, tsMs: t0 + i * 1000, replyToUser: 'rootuser', replyToText: 'root text')
            ..replyToParentId = _id(0)
            ..replyThreadRootId = _id(0),
        );
      }
      await writer.flush();
      for (var i = 4; i <= 7; i++) {
        writer.add(
          _channel,
          _msg(i, tsMs: t0 + 3600000 + i * 1000, replyToUser: 'rootuser', replyToText: 'root text')
            ..replyToParentId = _id(0)
            ..replyThreadRootId = _id(0),
        );
      }
      await writer.flush();
      writer.add(
        _channel,
        _msg(8, tsMs: oldTs, replyToUser: 'rootuser', replyToText: 'old root')
          ..replyToParentId = _id(9)
          ..replyThreadRootId = _id(9),
      );
      await writer.flush();
      await store.close();

      final db = await databaseFactoryFfi.openDatabase(path);
      final blocks = await db.rawQuery('SELECT id, channel, data FROM blocks ORDER BY id');
      await db.execute('DROP TABLE thread_refs');
      await db.execute('DROP TABLE thread_roots');
      await db.execute('DROP TABLE ref_ids');
      await db.execute(
        'CREATE TABLE thread_refs(channel TEXT NOT NULL, root_id TEXT NOT NULL, block_id INTEGER NOT NULL, '
        'ts INTEGER NOT NULL, count INTEGER NOT NULL, PRIMARY KEY(channel, root_id, block_id)) WITHOUT ROWID',
      );
      await db.execute(
        'CREATE TABLE thread_roots(channel TEXT NOT NULL, root_id TEXT NOT NULL, author TEXT NOT NULL, '
        'preview TEXT NOT NULL, PRIMARY KEY(channel, root_id)) WITHOUT ROWID',
      );
      await db.execute(
        'CREATE TABLE ref_ids(channel TEXT NOT NULL, message_id TEXT NOT NULL, ts INTEGER NOT NULL DEFAULT 0, '
        'PRIMARY KEY(channel, message_id)) WITHOUT ROWID',
      );
      final seen = <String>{};
      final maxTs = <String, int>{};
      for (final b in blocks) {
        for (final MapEntry(key: uuid, value: r) in replyRoots(ArchiveBlock.decode(b['data']! as Uint8List)).entries) {
          if ((r.author.isNotEmpty || r.preview.isNotEmpty) && seen.add('${b['channel']}$uuid')) {
            await db.rawInsert('INSERT INTO thread_roots(channel, root_id, author, preview) VALUES(?, ?, ?, ?)', [
              b['channel'],
              uuid,
              r.author,
              r.preview,
            ]);
          }
          await db.rawInsert('INSERT INTO thread_refs(channel, root_id, block_id, ts, count) VALUES(?, ?, ?, ?, ?)', [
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
        await db.rawInsert('INSERT INTO ref_ids(channel, message_id, ts) VALUES(?, ?, ?)', [_channel, uuid, ts]);
      }
      await db.execute("DELETE FROM meta WHERE key = 'last_prune'");
      await db.execute('PRAGMA user_version = 16');
      await db.close();

      store = await _open(path, now: () => now);
      final check = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      final version = (await check.rawQuery('PRAGMA user_version')).first.values.first;
      final names = [
        for (final r in await check.rawQuery("SELECT name FROM sqlite_master WHERE type = 'table'"))
          r['name']! as String,
      ];
      final refs = [for (final c in await check.rawQuery('PRAGMA table_info(thread_refs)')) c['name']];
      final roots = [for (final c in await check.rawQuery('PRAGMA table_info(thread_roots)')) c['name']];
      final rids = [for (final c in await check.rawQuery('PRAGMA table_info(ref_ids)')) c['name']];
      await check.close();
      expect(version, ArchiveStore.schemaVersion);
      expect(names, containsAll(['thread_roots', 'thread_refs', 'ref_ids']));
      expect(names, everyElement(isNot(endsWith('_new'))), reason: 'transient tables stayed behind');
      expect(refs, containsAll(['channel', 'thread_root', 'block_id', 'ts', 'count']));
      expect(roots, containsAll(['id', 'channel', 'root_uuid', 'author', 'preview']));
      expect(rids, containsAll(['channel', 'block_id', 'row_idx', 'ts']));
      // The live thread resolves identically; the old one pruned away.
      final live = await store.newestBlocks(_channel, 100);
      expect(await store.threadBlocks(_channel, _id(0)), [for (final b in live.reversed) b.key]);
      final recent = await store.recentThreads(_channel, now.subtract(const Duration(days: 1)));
      expect([(recent.single.rootId, recent.single.replies)], [(_id(0), 7)]);
      expect(recent.single.author, 'rootuser', reason: 'the preview did not survive the rekey');
      expect(await store.threadBlocks(_channel, _id(9)), isEmpty);
      expect(
        [for (final m in await _reader(store).threadRows(_channel, _id(0))) m.messageId],
        [for (var i = 0; i <= 7; i++) _id(i)],
        reason: 'the rekeyed thread keeps its root row and replies',
      );
      // Every recorded location names a referenced row.
      final kept = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      final locs = await kept.rawQuery('SELECT block_id, row_idx FROM ref_ids WHERE channel = ?', [_channel]);
      await kept.close();
      expect(locs, isNotEmpty, reason: 'the migration indexed no locations');
      final decoded = await databaseFactoryFfi.openDatabase(path);
      final valid = {
        for (final r in await decoded.rawQuery(
          "SELECT DISTINCT t.thread_root AS id FROM thread_refs t JOIN thread_roots r ON r.id = t.thread_root",
        ))
          r['id'],
      };
      var hits = 0;
      for (final loc in locs) {
        final b = await decoded.rawQuery('SELECT data FROM blocks WHERE id = ?', [loc['block_id']]);
        final rows = ArchiveBlock.decode(b.first['data']! as Uint8List);
        final row = rows[loc['row_idx']! as int];
        final root = await decoded.rawQuery('SELECT id FROM thread_roots WHERE channel = ? AND root_uuid = ?', [
          _channel,
          row.messageId,
        ]);
        if (root.isNotEmpty && valid.contains(root.first['id'])) hits++;
      }
      await decoded.close();
      expect(hits, locs.length, reason: 'a recorded location names the wrong row');
      await store.close();
    });

    test('pruning drops thread refs whose block is already gone', () async {
      final path = _newPath();
      final now = DateTime.utc(2026, 10, 1);
      final store = await _open(path, now: () => now);
      final writer = _writer(store, sealCount: 4);
      // One old block, pruned below, and one live thread.
      for (var i = 0; i < 4; i++) {
        writer.add(_channel, _msg(i, tsMs: DateTime.utc(2026, 8, 1).millisecondsSinceEpoch + i * 1000));
      }
      for (var i = 10; i < 14; i++) {
        writer.add(
          _channel,
          _msg(i, replyToUser: 'rootuser', replyToText: 'root text')
            ..replyToParentId = _id(9)
            ..replyThreadRootId = _id(9),
        );
      }
      await writer.flush();
      // A ref whose block is gone but whose reply is still new: retention
      // keeps it by time, so only the pruned-block sweep removes it.
      final db = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      await db.rawInsert('INSERT OR IGNORE INTO thread_roots(channel, root_uuid, author, preview) VALUES(?, ?, ?, ?)', [
        _channel,
        _id(8),
        '',
        '',
      ]);
      final orphanId =
          (await db.rawQuery('SELECT id FROM thread_roots WHERE channel = ? AND root_uuid = ?', [
                _channel,
                _id(8),
              ])).first['id']!
              as int;
      await db.rawInsert('INSERT INTO thread_refs(channel, thread_root, block_id, ts, count) VALUES(?, ?, ?, ?, ?)', [
        _channel,
        orphanId,
        999999,
        now.millisecondsSinceEpoch,
        3,
      ]);
      await db.close();
      expect(await store.prune(now), 1, reason: 'the old block stayed');
      expect(await store.threadBlocks(_channel, _id(8)), isEmpty, reason: 'a pruned block kept its thread ref');
      expect(
        [for (final r in await store.recentThreads(_channel, DateTime.utc(2026, 9, 30))) r.rootId],
        [_id(9)],
        reason: 'a pruned block kept its thread in the Active list',
      );
      await store.close();
    });

    /// Seeds two single-block threads: B past the reply window but kept, C
    /// live, plus a moderation range over B. The clock starts early enough
    /// that the open prunes nothing, so the test drives the prune itself.
    Future<ArchiveStore> seedWindowThreads(String path, DateTime now) async {
      final store = await _open(path, now: () => now.subtract(const Duration(days: 9, hours: 23)));
      final writer = _writer(store, sealCount: 4);
      var n = 0;
      Future<void> thread(String root, Duration age) async {
        final ts = now.subtract(age).millisecondsSinceEpoch;
        for (var i = 0; i < 4; i++, n++) {
          writer.add(
            _channel,
            _msg(n, tsMs: ts + i * 1000, replyToUser: 'rootuser', replyToText: 'root text')
              ..replyToParentId = root
              ..replyThreadRootId = root,
          );
        }
        await writer.flush();
      }

      await thread(_id(10), const Duration(days: 10));
      await thread(_id(11), const Duration(hours: 1));
      final bTs = now.subtract(const Duration(days: 10)).millisecondsSinceEpoch;
      await store.addModeration(_channel, 'troll', bTs, bTs + 1000);
      return store;
    }

    test('prune drops thread data past the reply window, keeps the rest', () async {
      final now = _t0;
      final path = _newPath();
      final store = await seedWindowThreads(path, now);
      final bTs = now.subtract(const Duration(days: 10)).millisecondsSinceEpoch;
      // The setup really indexed both threads before the prune runs.
      expect(await store.threadBlocks(_channel, _id(10)), hasLength(1));
      expect(await store.prune(now), 0, reason: 'no block is past retention');
      // Blocks, minutes and moderation keep full retention.
      expect(
        [for (final b in await store.blocksAround(_channel, bTs, 0, 0)) b.count],
        [4],
        reason: 'the kept thread lost its block',
      );
      final minutes = await store.minuteCounts(_channel, bTs ~/ 60000 - 1, bTs ~/ 60000 + 1);
      expect(minutes.fold<int>(0, (n, m) => n + m.count), 4, reason: 'the kept thread lost its minutes');
      expect(
        await store.moderation(_channel, bTs - 1, bTs + 2000),
        hasLength(1),
        reason: 'the kept thread lost its moderation',
      );
      // Only the live thread lists and opens.
      expect(
        [for (final r in await store.recentThreads(_channel, now.subtract(const Duration(days: 11)))) r.rootId],
        [_id(11)],
        reason: 'a dead thread stayed in the Active list',
      );
      expect(await store.threadBlocks(_channel, _id(10)), isEmpty, reason: 'a dead thread kept its refs');
      expect(await store.threadBlocks(_channel, _id(11)), hasLength(1));
      final db = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      final kept = await db.rawQuery(
        'SELECT DISTINCT r.root_uuid AS uuid FROM thread_roots r WHERE r.channel = ? AND EXISTS ('
        'SELECT 1 FROM thread_refs t WHERE t.thread_root = r.id)',
        [_channel],
      );
      await db.close();
      expect([for (final r in kept) r['uuid']], [_id(11)], reason: 'a dead thread stayed referenced');
      await store.close();
    });

    test('backfill skips threads past the reply window', () async {
      final now = _t0;
      final path = _newPath();
      final store = await seedWindowThreads(path, now);
      await store.close();
      // Flag every block unindexed with its index rows still in place, as an
      // upgrade that predates the window rule would find them.
      final db = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      await db.rawUpdate('UPDATE blocks SET threads = 0');
      await db.rawDelete("DELETE FROM meta WHERE key = 'indexed_version'");
      await db.rawDelete('DELETE FROM thread_refs');
      await db.rawDelete('DELETE FROM thread_roots');
      await db.close();

      final again = await _open(path, now: () => now);
      // The open pruned the dead thread first, and the backfill must not
      // remake it: only the live thread comes back.
      expect(await again.backfillThreads(), 0, reason: 'the backfill remade a pruned thread');
      expect(await again.threadBlocks(_channel, _id(10)), isEmpty, reason: 'the backfill remade a pruned thread');
      expect(await again.threadBlocks(_channel, _id(11)), hasLength(1));
      expect(
        [for (final r in await again.recentThreads(_channel, now.subtract(const Duration(days: 11)))) r.rootId],
        [_id(11)],
      );
      await again.close();
    });

    test('a saved old thread survives the thread prune', () async {
      final now = _t0;
      final path = _newPath();
      final store = await seedWindowThreads(path, now);
      final reader = _reader(store);
      final before = [for (final m in await reader.threadRows(_channel, _id(11))) m.text];
      final oldTs = now.subtract(const Duration(days: 40)).millisecondsSinceEpoch;
      await store.putThread(
        StoredThread(
          channel: _channel,
          rootId: _id(99),
          login: 'alice',
          author: 'rootuser',
          preview: 'root text',
          savedAtMs: oldTs,
        ),
        [
          StoredThreadMessage(
            channel: _channel,
            rootId: _id(99),
            messageId: _id(200),
            ts: oldTs,
            data: ArchiveBlock.encode([ArchiveRow(timestampMs: oldTs, text: 'saved old', messageId: _id(200))]),
          ),
        ],
      );
      expect(await store.prune(now), 0, reason: 'no block is past retention');
      expect(
        [for (final m in await reader.threadRows(_channel, _id(11))) m.text],
        before,
        reason: 'the window thread changed across the prune',
      );
      expect(await store.threadBlocks(_channel, _id(11)), hasLength(1));
      expect([for (final t in await store.savedThreads()) t.rootId], [_id(99)], reason: 'the saved thread pruned away');
      expect([for (final m in await store.threadMessages(_channel, _id(99))) m.messageId], [_id(200)]);
      await store.close();
    });

    test('a pre-index database gains the thread tables on open', () async {
      final path = _newPath();
      final store = await _open(path);
      await store.close();
      // Roll the schema back to 11 as an older build left it.
      final db = await databaseFactoryFfi.openDatabase(path);
      await db.execute('DROP INDEX thread_refs_by_ts');
      await db.execute('DROP TABLE thread_refs');
      await db.execute('DROP TABLE thread_roots');
      await db.execute('PRAGMA user_version = 11');
      await db.close();

      final again = await _open(path);
      final check = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      final refs = [for (final c in await check.rawQuery('PRAGMA table_info(thread_refs)')) c['name']];
      final roots = [for (final c in await check.rawQuery('PRAGMA table_info(thread_roots)')) c['name']];
      final blocks = [for (final c in await check.rawQuery('PRAGMA table_info(blocks)')) c['name']];
      await check.close();
      expect(refs, containsAll(['channel', 'thread_root', 'block_id', 'ts', 'count']));
      expect(roots, containsAll(['id', 'channel', 'root_uuid', 'author', 'preview']));
      expect(blocks, contains('threads'));
      await again.close();
    });

    test('old blocks gain their thread index through open or upkeep', () async {
      final path = _newPath();
      final (store, _) = await _sealedReplies(path, now: () => _t0);
      await store.close();

      Future<void> clearIndex({required bool forUpkeep}) async {
        final db = await databaseFactoryFfi.openDatabase(path);
        await db.rawUpdate('UPDATE blocks SET threads = 0');
        await db.rawDelete('DELETE FROM thread_refs');
        await db.rawDelete('DELETE FROM thread_roots');
        if (forUpkeep) {
          // The schema did not move, so open does not backfill. Upkeep does.
          await db.rawInsert(
            "INSERT OR REPLACE INTO meta(key, value) VALUES "
            "('upkeep_step', '3')",
          );
        } else {
          // A block sealed before the index existed backfills on open.
          await db.rawDelete("DELETE FROM meta WHERE key = 'indexed_version'");
        }
        await db.close();
      }

      Future<void> expectIndexed(String why) async {
        final check = await databaseFactoryFfi.openDatabase(path);
        final refs = await check.rawQuery(
          'SELECT r.root_uuid AS uuid, t.count AS count FROM thread_refs t '
          'JOIN thread_roots r ON r.id = t.thread_root ORDER BY t.block_id',
        );
        final flags = await check.rawQuery('SELECT threads FROM blocks');
        await check.close();
        expect([for (final r in refs) (r['uuid'], r['count'])], [(_id(0), 4), (_id(0), 4)], reason: why);
        expect(flags.every((f) => f['threads'] == 1), isTrue);
      }

      // Opening runs the pass that indexes them.
      await clearIndex(forUpkeep: false);
      final opened = await _open(path, now: () => _t0);
      await opened.close();
      await expectIndexed('each block contributes its four replies');

      // The same rebuild runs as an upkeep step when open skips it.
      await clearIndex(forUpkeep: true);
      final kept = await _open(path, now: () => _t0);
      await kept.upkeepIfDue();
      await kept.close();
      await expectIndexed('upkeep restored the replies of both blocks');
    });

    test('a reindex replaces stale roots instead of doubling them', () async {
      final path = _newPath();
      final (store, _) = await _sealedReplies(path, count: 4);
      await store.close();
      // A partial upgrade left every block flagged unindexed with its old
      // roots still in place and overstated.
      final db = await databaseFactoryFfi.openDatabase(path);
      await db.rawUpdate('UPDATE blocks SET threads = 0');
      await db.rawUpdate('UPDATE thread_refs SET count = count + 10');
      await db.close();

      final again = await _open(path, now: () => _t0);
      // The flags alone do not trigger a backfill on open, so run the pass.
      expect(await again.backfillThreads(), 1);
      final recent = await _recent(again);
      expect(recent.single.replies, 4, reason: 'stale counts survived the reindex');
      expect(await again.threadBlocks(_channel, _id(0)), hasLength(1), reason: 'stale roots doubled');
      await again.close();
    });

    test('a big backfill runs in the background and thread reads wait for it', () async {
      final path = _newPath();
      final (store, _) = await _sealedReplies(path, count: 200, sealCount: 4);
      await store.close();
      // Flag every block unindexed with its rows still in place.
      final db = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      await db.rawUpdate('UPDATE blocks SET words = NULL, senders = NULL, states = NULL, threads = 0');
      await db.rawDelete("DELETE FROM meta WHERE key = 'indexed_version'");
      await db.rawDelete('DELETE FROM thread_refs');
      await db.rawDelete('DELETE FROM thread_roots');
      await db.close();

      final oldLimit = ArchiveStore.backfillSyncLimit;
      ArchiveStore.backfillSyncLimit = 0;
      try {
        final again = await _open(path, now: () => _t0);
        var done = false;
        final waiting = again.backfillDone.then((_) => done = true);
        // The open returned while 100 unindexed blocks still wait.
        expect(done, isFalse, reason: 'a big backfill held the open');
        // Thread reads wait for the thread phase instead of missing rows,
        // and search matches unindexed blocks until their lists land.
        expect(await again.threadBlocks(_channel, _id(0)), hasLength(50));
        expect((await _recent(again)).single.replies, 200);
        expect(await _reader(again).search(_channel, 'number', limit: 500), hasLength(200));
        await again.backfillDone;
        expect(done, isTrue);
        await waiting;
        final check = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
        final version = await check.rawQuery("SELECT value FROM meta WHERE key = 'indexed_version'");
        await check.close();
        expect(version.single['value'], '${ArchiveStore.schemaVersion}');
        await again.close();
      } finally {
        ArchiveStore.backfillSyncLimit = oldLimit;
      }
    });

    test('open sweeps thread refs whose block is gone', () async {
      final path = _newPath();
      final now = _keptNow();
      final (first, _) = await _sealedReplies(path, count: 4, now: () => now);
      await first.close();

      // An older build deleted a block and left its ref behind.
      Future<void> seedOrphan(int blockId) async {
        final db = await databaseFactoryFfi.openDatabase(path);
        await db.rawInsert(
          'INSERT OR IGNORE INTO thread_roots(channel, root_uuid, author, preview) VALUES(?, ?, ?, ?)',
          [_channel, _id(9), '', ''],
        );
        final rootId =
            (await db.rawQuery('SELECT id FROM thread_roots WHERE channel = ? AND root_uuid = ?', [
                  _channel,
                  _id(9),
                ])).first['id']!
                as int;
        await db.rawInsert(
          'INSERT INTO thread_refs(channel, thread_root, block_id, ts, count) '
          'VALUES(?, ?, ?, ?, ?)',
          [_channel, rootId, blockId, _t0.millisecondsSinceEpoch, 1],
        );
        await db.close();
      }

      await seedOrphan(999999);
      final db = await databaseFactoryFfi.openDatabase(path);
      await db.rawDelete("DELETE FROM meta WHERE key = 'thread_refs_swept'");
      await db.close();

      final second = await _open(path, now: () => now);
      await second.close();
      final check = await databaseFactoryFfi.openDatabase(path);
      expect(
        [
          for (final r in await check.rawQuery(
            'SELECT r.root_uuid AS uuid FROM thread_refs t '
            'JOIN thread_roots r ON r.id = t.thread_root',
          ))
            r['uuid'],
        ],
        [_id(0)],
        reason: 'the orphan went and the live ref stayed',
      );
      await check.close();

      // The flag records the sweep, so a later open leaves a new orphan be.
      await seedOrphan(999998);
      final third = await _open(path, now: () => now);
      await third.close();
      final after = await databaseFactoryFfi.openDatabase(path);
      final roots = await after.rawQuery('SELECT thread_root FROM thread_refs');
      await after.close();
      expect(roots, hasLength(2), reason: 'a swept database scanned again');
    });

    test('a thread reads back its root and replies, oldest first', () async {
      final store = await _open(_newPath());
      final writer = _writer(store, sealCount: 4);
      writer.add(_channel, _msg(0, login: 'root'));
      for (var i = 1; i <= 8; i++) {
        writer.add(_channel, _reply(i));
      }
      writer.add(_channel, _msg(30, login: 'carol'));
      writer.add(
        _channel,
        _msg(31, login: 'dave')
          ..replyToParentId = _id(9)
          ..replyThreadRootId = _id(9),
      );
      await writer.flush();

      final rows = await _reader(store).threadRows(_channel, _id(0));
      expect(
        [for (final m in rows) m.messageId],
        [_id(0), for (var i = 1; i <= 8; i++) _id(i)],
        reason: 'the root row joins its replies, across blocks, oldest first',
      );
      expect(rows.first.color, '#FF4500', reason: 'the root keeps its sender color');
      await store.close();
    });

    test('a login color comes from its newest archived state', () async {
      final store = await _open(_newPath());
      final writer = _writer(store, sealCount: 4);
      writer.add(_channel, _msg(1, login: 'alice')..color = '#111111');
      writer.add(_channel, _msg(2, login: 'alice')..color = '#222222');
      writer.add(_channel, _msg(3, login: 'bob')..color = null);
      await writer.flush();

      expect(await store.colorForLogin(_channel, 'ALICE'), '#222222', reason: 'the newest state wins');
      expect(await store.colorForLogin(_channel, 'bob'), isNull, reason: 'a colorless state yields none');
      expect(await store.colorForLogin(_channel, 'carol'), isNull);
      expect(await store.colorForLogin('elsewhere', 'alice'), isNull);
      await store.close();
    });
  });

  test('observations store definitions compressed and read old text', () async {
    final path = _newPath();
    final store = await _open(path);
    await store.addObservation(
      'emote',
      's',
      'src',
      SetObservation(atMs: 1, seenMs: 1, full: true, added: {'k': '{"a":1}'}, removed: [], hash: 'h'),
    );
    expect((await store.observations('emote', 's', 'src')).single.added, {'k': '{"a":1}'});
    await store.close();

    // A row written by an older build is text; the next open compresses it.
    final db = await databaseFactoryFfi.openDatabase(path);
    expect((await db.rawQuery('SELECT typeof(added) AS t FROM observations')).single['t'], 'blob');
    await db.rawInsert(
      'INSERT INTO observations(kind, scope, source, at_ms, seen_ms, full, '
      'added, removed, hash) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        'emote',
        's',
        'src',
        2,
        2,
        1,
        jsonEncode({'old': '{"b":2}'}),
        '[]',
        'h2',
      ],
    );
    await db.rawDelete("DELETE FROM meta WHERE key = 'observations_packed'");
    await db.close();

    final again = await _open(path);
    final rows = await again.observations('emote', 's', 'src');
    expect(rows, hasLength(2));
    expect(rows.last.added, {'old': '{"b":2}'});
    await again.addObservation(
      'badge',
      'global',
      'twitch',
      SetObservation(atMs: 3, seenMs: 3, full: true, added: {'sub/0': '{"url":"badge"}'}, removed: [], hash: 'h3'),
    );
    final emote = (kind: 'emote', scope: 's', source: 'src');
    final badge = (kind: 'badge', scope: 'global', source: 'twitch');
    final missing = (kind: 'emote', scope: 'missing', source: 'src');
    final batch = await again.observationsFor([emote, badge, missing, emote]);
    expect([for (final row in batch[emote]!) row.atMs], [1, 2]);
    expect(batch[badge]!.single.added, {'sub/0': '{"url":"badge"}'});
    expect(batch[missing], isEmpty);
    expect(await again.observationsFor(const []), isEmpty);
    await again.close();
    final check = await databaseFactoryFfi.openDatabase(path);
    final types = await check.rawQuery('SELECT typeof(added) AS t FROM observations');
    expect(types.every((r) => r['t'] == 'blob'), isTrue);
    await check.close();
  });
}
