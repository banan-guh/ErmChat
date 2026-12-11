import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ermchat/archive/archive_block.dart';
import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/emotes/emote_canon.dart';
import 'package:ermchat/services/archive_reader.dart';
import 'package:ermchat/services/archive_store.dart';
import 'package:ermchat/services/archive_writer.dart';
import 'package:ermchat/services/emote_fetcher.dart';
import 'package:ermchat/services/emote_store.dart';
import 'package:ermchat/services/set_history.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Emote _sevenTv(String id, String code, {EmoteScope scope = EmoteScope.channel}) => Emote(
  id: id,
  code: code,
  meta: const SevenTvMeta(),
  mediumUrl: 'https://cdn.7tv.app/emote/$id/2x.webp',
  scope: scope,
);

Map<String, dynamic> _roundTrip(Emote e) => jsonDecode(jsonEncode(e.toJson())) as Map<String, dynamic>;

void _commitChannel(EmoteStore store, String channel, List<Emote> emotes) {
  store.commitChannel(channel, store.channelEpoch(channel), ChannelEmoteFetch(byProvider: {EmoteType.sevenTv: emotes}));
}

late Directory _dir;
int _dbCount = 0;

String _newPath() => '${_dir.path}/canon_${_dbCount++}.db';

Future<ArchiveStore> _open() => ArchiveStore.open(_newPath(), factory: databaseFactoryFfi);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    _dir = Directory.systemTemp.createTempSync('emote_canon_test_');
  });

  tearDownAll(() => _dir.deleteSync(recursive: true));

  setUp(EmoteCanon.clear);

  test('history parse reuses the live instance', () async {
    final store = await _open();
    addTearDown(store.close);
    final live = _sevenTv('canon-live-1', 'LiveOne');
    final catalog = EmoteStore();
    addTearDown(catalog.dispose);
    _commitChannel(catalog, 'chan', [live]);
    catalog.byCode('chan');

    final sets = SetHistory(Future.value(store));
    final at = DateTime.utc(2026, 10, 1, 12);
    await sets.observeEmotes('chan', EmoteType.sevenTv, [live], at: at);
    final read = await sets.load('chan');
    final found = read!.emotesAt(at.millisecondsSinceEpoch + 1000)!['LiveOne'];

    expect(identical(found, live), isTrue, reason: 'a history read of a live emote must serve the pooled definition');
    await store.close();
  });

  test('a collected canon entry does not block a fresh parse', () async {
    final live = _sevenTv('canon-gc-1', 'GcOne');
    EmoteCanon.intern(live);
    final probe = Emote.fromJson(_roundTrip(live));
    expect(EmoteCanon.find(probe), same(live), reason: 'the live entry answers first');

    // The VM collects on its own schedule, so the test drops the key to
    // stand in for the collected state and checks the observable outcome.
    EmoteCanon.evict(live);
    expect(EmoteCanon.find(probe), isNull, reason: 'a dead entry must miss');

    final fresh = Emote.fromJson(_roundTrip(live));
    expect(identical(EmoteCanon.intern(fresh), fresh), isTrue, reason: 'a fresh parse registers again');
  });

  test('archive defs reuse the same instance', () async {
    final store = await _open();
    addTearDown(store.close);
    final live = _sevenTv('canon-arch-1', 'ArchOne');
    EmoteCanon.intern(live);

    final writer = ArchiveWriter(
      Future.value(store),
      sealCount: 4,
      createTimer: (d, cb) => Timer(d, cb),
      encode: (rows) async => ArchiveBlock.encode(rows),
    );
    final at = DateTime.utc(2026, 10, 1, 12);
    writer.add(
      'chan',
      TwitchMessage(
        login: 'alice',
        text: 'ArchOne hi',
        messageId: 'm1',
        channel: 'chan',
        timestamp: at,
        sourceBroadcasterId: '9',
      )..emoteTokens = [EmoteToken(emote: live, text: 'ArchOne', start: 0, end: 7)],
    );
    await writer.flush();

    final reader = ArchiveReader(Future.value(store), decode: (blocks, keep) async => decodeBlocks(blocks, keep));
    final rows = await reader.newestRows('chan', 10);
    final token = rows.single.emoteTokens!.firstWhere((t) => t.isEmote);
    expect(
      identical(token.emote, live),
      isTrue,
      reason: 'an archive read of a live emote must serve the pooled definition',
    );
    await store.close();
  });

  test('token references keep an emote alive after the canon entry dies', () async {
    final e = _sevenTv('canon-tok-1', 'TokOne');
    EmoteCanon.intern(e);
    final token = EmoteToken(emote: e, text: e.code, start: 0, end: e.code.length);

    EmoteCanon.evict(e);
    expect(EmoteCanon.find(Emote.fromJson(_roundTrip(e))), isNull, reason: 'the entry is gone');
    expect(identical(token.emote, e), isTrue, reason: 'the row keeps its own reference');
    expect(
      token.emote!.urlFor(EmoteScale.medium),
      e.urlFor(EmoteScale.medium),
      reason: 'the held definition still renders',
    );
  });

  test('cache eviction does not alter emotesAt output', () async {
    final store = await _open();
    addTearDown(store.close);
    final sets = SetHistory(Future.value(store));
    final at = DateTime.utc(2026, 10, 1, 12);
    Map<String, String?> rendered(Map<String, Emote>? byCode) => {
      for (final e in byCode!.entries) e.key: e.value.urlFor(EmoteScale.medium),
    };

    await sets.observeEmotes('chan', EmoteType.sevenTv, [_sevenTv('canon-ev-1', 'EvOne')], at: at);
    final before = rendered((await sets.load('chan'))!.emotesAt(at.millisecondsSinceEpoch + 1000));

    // Push far past the eight kept scopes so the first channel falls out.
    for (var i = 0; i < 11; i++) {
      await sets.observeEmotes('other$i', EmoteType.sevenTv, [_sevenTv('canon-ev-x$i', 'Ex$i')], at: at);
    }
    final after = rendered((await sets.load('chan'))!.emotesAt(at.millisecondsSinceEpoch + 1000));

    expect(after, before, reason: 'evicting cached scopes must not change what a time reads');
    await store.close();
  });

  test('two channels holding the same id serve one instance', () {
    final store = EmoteStore();
    addTearDown(store.dispose);
    _commitChannel(store, 'a', [_sevenTv('canon-dup-1', 'Dup')]);
    _commitChannel(store, 'b', [_sevenTv('canon-dup-1', 'Dup')]);

    final fromA = store.byCode('a')!.byCode['Dup']!;
    final fromB = store.byCode('b')!.byCode['Dup']!;
    expect(identical(fromA, fromB), isTrue, reason: 'one id serves one object across channels');
  });

  test('a changed definition replaces the pooled instance', () {
    final store = EmoteStore();
    addTearDown(store.dispose);
    _commitChannel(store, 'ch', [_sevenTv('canon-ch-1', 'Alpha')]);
    store.byCode('ch');
    final before = store.emoteById('canon-ch-1')!;

    store.updateSevenTvEmotes(
      'ch',
      renamed: {'canon-ch-1': (newName: 'Beta', oldName: 'Alpha')},
      renamedBaseNames: {'canon-ch-1': 'Alpha'},
    );
    final after = store.emoteById('canon-ch-1')!;

    expect(identical(after, before), isFalse, reason: 'a rename must replace the pooled instance');
    expect(after.code, 'Beta', reason: 'the pool tracks the new name');
    expect(before.code, 'Alpha', reason: 'baked rows keep the old object');
  });

  test('a history parse of a live id returns the live instance', () async {
    final store = await _open();
    addTearDown(store.close);
    final catalog = EmoteStore();
    addTearDown(catalog.dispose);
    final live = _sevenTv('canon-live-2', 'LiveTwo');
    _commitChannel(catalog, 'chan', [live]);
    catalog.byCode('chan');
    final pooled = catalog.emoteById('canon-live-2')!;

    final sets = SetHistory(Future.value(store));
    final at = DateTime.utc(2026, 10, 1, 12);
    await sets.observeEmotes('chan', EmoteType.sevenTv, [live], at: at);
    final found = (await sets.load('chan'))!.emotesAt(at.millisecondsSinceEpoch + 1000)!['LiveTwo'];

    expect(identical(found, pooled), isTrue, reason: 'history must land on the live pooled object');
    await store.close();
  });

  test('pruning the pool keeps the canon correct', () {
    final store = EmoteStore();
    addTearDown(store.dispose);
    final e = _sevenTv('canon-prune-1', 'PruneOne');
    _commitChannel(store, 'ch', [e]);
    store.byCode('ch');

    store.evictChannel('ch');
    expect(store.emoteById('canon-prune-1'), isNull, reason: 'the prune drops the pooled id');

    final probe = Emote.fromJson(_roundTrip(e));
    expect(EmoteCanon.find(probe), same(e), reason: 'the canon still serves the held object');
    expect(identical(store.intern(probe), e), isTrue, reason: 'intern rejoins the live instance after a prune');

    EmoteCanon.evict(e);
    expect(EmoteCanon.find(probe), isNull, reason: 'a dead entry must miss');
    // The rejoin above re-pooled the id, so evict again before re-registering.
    store.evictChannel('ch');
    final fresh = Emote.fromJson(_roundTrip(e));
    expect(identical(store.intern(fresh), fresh), isTrue, reason: 'a fresh parse registers again');
  });
}
