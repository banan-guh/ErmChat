import 'dart:async';
import 'dart:convert';

import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/client/session.dart';
import 'package:ermchat/l10n/app_localizations_en.dart';
import 'package:ermchat/services/chat_status_composer.dart';
import 'package:ermchat/services/twitch_api.dart';
import 'package:ermchat/services/twitch_auth.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Chat chat;
  late DateTime clockNow;
  late Map<String, dynamic>? stream;
  late List<Map<String, dynamic>> videos;
  late int status;
  late int videosStatus;
  late int viewers;
  late int streamPolls;
  late List<Completer<http.Response>>? streamRequests;
  late List<Completer<http.Response>>? videoRequests;
  late ChatStatusComposer composer;
  late bool fastAllowed;
  final archived = <String>[];

  ChatStatusComposer build() {
    final api = TwitchApi(
      client: MockClient((req) async {
        if (req.url.path.endsWith('/videos')) {
          if (videoRequests case final requests?) {
            final response = Completer<http.Response>();
            requests.add(response);
            return response.future;
          }
          return http.Response(jsonEncode({'data': videos}), videosStatus);
        }
        if (streamRequests case final requests?) {
          final response = Completer<http.Response>();
          requests.add(response);
          return response.future;
        }
        streamPolls++;
        return http.Response(
          jsonEncode({
            'data': [?stream],
          }),
          status,
        );
      }),
    );
    return ChatStatusComposer(
      twitchApi: api,
      twitchAuth: TwitchAuth()..accessToken = 'tok',
      chat: chat,
      session: Session(),
      strings: AppLocalizationsEn.new,
      getMaxMessages: () => 1000,
      now: () => clockNow,
      fastPollAllowed: () => fastAllowed,
      onStreamSeen: (channel, id, startedAt, title, game) =>
          archived.add('seen $channel $id ${startedAt.toUtc()} $title $game'),
      onStreamEnded: (id, endedAt) => archived.add('ended $id ${endedAt.toUtc()}'),
    )..startFor('test');
  }

  Map<String, dynamic> live(String id, String startedAt) => {
    'id': id,
    'user_id': '42',
    'type': 'live',
    'title': 'Speedrun',
    'game_name': 'Zelda',
    'started_at': startedAt,
    'viewer_count': viewers,
  };

  Future<void> poll([Duration after = const Duration(seconds: 30)]) async {
    clockNow = clockNow.add(after);
    await composer.fetchAllChatStatus();
    // Settle the fire-and-forget archive end lookup.
    await pumpEventQueue();
  }

  List<String> rows() =>
      chat.channelFor('test')!.messages.items.where((m) => m.isSystem).map((m) => '${m.messageId}|${m.text}').toList();

  void restart() {
    composer.dispose();
    chat.dispose();
    chat = Chat();
    chat.ensure('test').info.setBroadcasterId('42');
    composer = build();
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    chat = Chat();
    chat.ensure('test').info.setBroadcasterId('42');
    clockNow = DateTime.utc(2026, 10, 13, 12);
    stream = null;
    status = 200;
    videos = [];
    videosStatus = 200;
    viewers = 0;
    streamPolls = 0;
    streamRequests = null;
    videoRequests = null;
    fastAllowed = true;
    archived.clear();
    composer = build();
  });

  tearDown(() {
    composer.dispose();
    chat.dispose();
  });

  test('poll transitions write one start and one end per stream id', () async {
    await poll();
    expect(rows(), isEmpty, reason: 'offline with no history writes nothing');

    stream = live('s1', '2026-10-13T09:00:00Z');
    await poll();
    expect(rows(), ['sys_stream:s1:start|Stream: Speedrun - Zelda']);
    final start = chat.channelFor('test')!.messages.byId('sys_stream:s1:start')!;
    expect(start.timestamp.toUtc(), DateTime.utc(2026, 10, 13, 9));

    await poll();
    expect(rows(), hasLength(1), reason: 'same id never repeats the start');

    stream = null;
    await poll();
    expect(rows(), hasLength(1), reason: 'one empty poll may be a failure');
    await poll();
    expect(rows(), contains('sys_stream:s1:end|Stream ended - 3h1m'));
    await poll();
    expect(rows(), hasLength(2), reason: 'end writes once');

    stream = live('s2', '2026-10-13T13:00:00Z');
    await poll();
    expect(rows(), hasLength(3));
    expect(rows().first, startsWith('sys_stream:s2:start'));
    expect(archived.toSet(), {
      'seen test s1 2026-10-13 09:00:00.000Z Speedrun Zelda',
      'ended s1 2026-10-13 12:01:30.000Z',
      'seen test s2 2026-10-13 13:00:00.000Z Speedrun Zelda',
    }, reason: 'the archive must get each stream and its end');
  });

  test('a targeted refresh updates one channel without waiting for the poll', () async {
    await pumpEventQueue();
    final pollsAfterJoin = streamPolls;
    stream = live('s1', '2026-10-13T09:00:00Z');
    await composer.refreshChannel('test');
    await pumpEventQueue();
    expect(streamPolls, pollsAfterJoin + 1, reason: 'the event drove one targeted request');
    expect(rows(), ['sys_stream:s1:start|Stream: Speedrun - Zelda']);
    expect(chat.channelFor('test')!.info.isLive, isTrue);
  });

  test('refreshChannel ignores untracked channels', () async {
    await pumpEventQueue();
    final pollsAfterJoin = streamPolls;
    stream = live('s1', '2026-10-13T09:00:00Z');
    await composer.refreshChannel('other');
    await pumpEventQueue();
    expect(streamPolls, pollsAfterJoin, reason: 'an untracked channel makes no request');
    expect(rows(), isEmpty);
  });

  test('the focused channel refreshes every 10s while offline and allowed', () {
    fakeAsync((async) {
      // Built inside the fake zone so the join fetch and the timers share it.
      restart();
      async.flushMicrotasks();
      final base = streamPolls;
      composer.setFocusedChannel('test');
      async.flushMicrotasks();
      expect(streamPolls, base + 1, reason: 'focusing refreshes at once');

      async.elapse(const Duration(seconds: 10));
      async.flushMicrotasks();
      expect(streamPolls, base + 2, reason: 'an offline focused channel polls every 10s');
      async.elapse(const Duration(seconds: 10));
      async.flushMicrotasks();
      expect(streamPolls, base + 3);
    });
  });

  test('the focused refresh waits for an unmetered foreground app', () {
    fakeAsync((async) {
      fastAllowed = false;
      restart();
      async.flushMicrotasks();
      final base = streamPolls;
      composer.setFocusedChannel('test');
      async.flushMicrotasks();
      expect(streamPolls, base, reason: 'a metered or backgrounded app spends nothing');
      async.elapse(const Duration(seconds: 10));
      async.flushMicrotasks();
      expect(streamPolls, base);

      fastAllowed = true;
      async.elapse(const Duration(seconds: 10));
      async.flushMicrotasks();
      expect(streamPolls, base + 1, reason: 'the next tick spends a request once allowed');
    });
  });

  test('a live focused channel stays on the 30s batch', () {
    fakeAsync((async) {
      stream = live('s1', '2026-10-13T09:00:00Z');
      restart();
      async.flushMicrotasks();
      final base = streamPolls;
      composer.setFocusedChannel('test');
      async.flushMicrotasks();
      expect(streamPolls, base, reason: 'the start marker is already in');
      async.elapse(const Duration(seconds: 10));
      async.flushMicrotasks();
      expect(streamPolls, base, reason: 'a live channel waits for the batch');
    });
  });

  test('moving focus away stops the 10s refresh', () {
    fakeAsync((async) {
      restart();
      async.flushMicrotasks();
      composer.setFocusedChannel('test');
      async.flushMicrotasks();
      final afterFocus = streamPolls;
      composer.setFocusedChannel(null);
      async.elapse(const Duration(seconds: 10));
      async.flushMicrotasks();
      expect(streamPolls, afterFocus, reason: 'an unfocused composer spends nothing');
    });
  });

  test('the splash refreshes viewers and elapsed time every 30s', () {
    fakeAsync((async) {
      viewers = 10;
      stream = live('s1', '2026-10-13T10:59:30Z');
      clockNow = DateTime.utc(2026, 10, 13, 12);
      restart();
      async.flushMicrotasks();

      final info = chat.channelFor('test')!.info;
      expect(streamPolls, 1);
      expect(info.stream, allOf(contains('10 viewers'), contains('1h 0m')));

      viewers = 12;
      stream = live('s1', '2026-10-13T10:59:30Z');
      clockNow = clockNow.add(const Duration(seconds: 30));
      async.elapse(const Duration(seconds: 30));
      async.flushMicrotasks();

      expect(streamPolls, 2);
      expect(info.stream, allOf(contains('12 viewers'), contains('1h 1m')));
    });
  });

  test('an older offline poll cannot undo a newer live poll', () async {
    stream = live('s1', '2026-10-13T09:00:00Z');
    await poll();
    final requests = <Completer<http.Response>>[];
    streamRequests = requests;

    final older = composer.fetchAllChatStatus();
    final newer = composer.fetchAllChatStatus();
    await pumpEventQueue();
    expect(requests, hasLength(2));

    requests[1].complete(
      http.Response(
        jsonEncode({
          'data': [live('s1', '2026-10-13T09:00:00Z')],
        }),
        200,
      ),
    );
    await newer;
    requests[0].complete(
      http.Response(
        jsonEncode({
          'data': [null],
        }),
        200,
      ),
    );
    await older;
    await pumpEventQueue();

    final info = chat.channelFor('test')!.info;
    expect(info.isLive, isTrue);
    expect(info.stream, isNotEmpty);
    expect(rows(), hasLength(1), reason: 'the stale offline poll wrote no end');

    streamRequests = null;
    stream = null;
    await poll();
    expect(rows(), hasLength(1), reason: 'the stale offline poll did not count toward an end');
    await poll();
    expect(rows(), contains(startsWith('sys_stream:s1:end')));
  });

  test('a new id while live closes the old stream first', () async {
    stream = live('s1', '2026-10-13T11:00:00Z');
    await poll();
    stream = live('s2', '2026-10-13T12:20:00Z');
    await poll();
    expect(rows().where((r) => r.startsWith('sys_stream:s1:end')), hasLength(1));
    expect(rows().where((r) => r.startsWith('sys_stream:s2:start|')), hasLength(1));
  });

  test('an ended id seen live again takes back its end', () async {
    stream = live('s1', '2026-10-13T09:00:00Z');
    await poll();
    stream = null;
    await poll();
    await poll();
    expect(rows(), contains(startsWith('sys_stream:s1:end')));
    stream = live('s1', '2026-10-13T09:00:00Z');
    await poll();
    expect(rows(), [
      'sys_stream:s1:start|Stream: Speedrun - Zelda',
    ], reason: 'Helix listed it live, so it never ended or restarted');
  });

  test('restart mid-stream does not repeat the start', () async {
    stream = live('s1', '2026-10-13T09:00:00Z');
    await poll();
    restart();

    // Helix fails while the token is unavailable after the restart.
    status = 401;
    await composer.fetchAllChatStatus();
    await poll();
    await poll();
    expect(rows(), isEmpty, reason: 'failed polls are not offline polls');
    status = 200;
    await poll();
    expect(rows(), isEmpty, reason: 'persisted id marks the start as written');
  });

  test('app opened after the stream ended writes the end once', () async {
    stream = live('s1', '2026-10-13T09:00:00Z');
    await poll();
    final lastSeen = clockNow;
    stream = null;
    restart();

    await poll(const Duration(hours: 5));
    await poll();
    expect(rows(), ['sys_stream:s1:end|Stream ended - 3h0m']);
    expect(
      chat.channelFor('test')!.messages.items.single.timestamp.toUtc(),
      lastSeen.toUtc(),
      reason: 'the end sits at the last poll that saw it live',
    );
    await poll();
    expect(rows(), hasLength(1));
  });

  Map<String, dynamic> video(String streamId, String duration) => {
    'id': '7001',
    'stream_id': streamId,
    'created_at': '2026-10-13T09:00:00Z',
    'duration': duration,
  };

  DateTime? endRowTime() => chat.channelFor('test')!.messages.byId('sys_stream:s1:end')?.timestamp.toUtc();

  test('the archive end moves the end row to the real end', () async {
    stream = live('s1', '2026-10-13T09:00:00Z');
    await poll();
    stream = null;
    videos = [video('s1', '3h5m20s')];
    await poll();
    await poll();

    expect(rows(), ['sys_stream:s1:end|Stream ended - 3h5m', 'sys_stream:s1:start|Stream: Speedrun - Zelda']);
    expect(endRowTime(), DateTime.utc(2026, 10, 13, 12, 5, 20));
    expect(
      archived.last,
      'ended s1 2026-10-13 12:05:20.000Z',
      reason: 'the archive end overwrites the last-poll estimate',
    );
  });

  test('a delayed archive lookup does not re-end a reopened stream', () async {
    stream = live('s1', '2026-10-13T09:00:00Z');
    await poll();
    stream = null;
    videos = [video('s1', '3h5m20s')];
    final requests = <Completer<http.Response>>[];
    videoRequests = requests;
    await poll();
    await poll();
    expect(requests, hasLength(1));
    expect(rows(), contains(startsWith('sys_stream:s1:end')));

    stream = live('s1', '2026-10-13T09:00:00Z');
    await poll();
    expect(rows(), ['sys_stream:s1:start|Stream: Speedrun - Zelda'], reason: 'the same stream is live again');

    requests.single.complete(http.Response(jsonEncode({'data': videos}), 200));
    await pumpEventQueue();
    expect(rows(), [
      'sys_stream:s1:start|Stream: Speedrun - Zelda',
    ], reason: 'the delayed lookup must not restore the removed end');
    expect(endRowTime(), isNull);
    expect(
      archived.where((entry) => entry.startsWith('ended s1 ')),
      hasLength(1),
      reason: 'the archive keeps only the original last-poll end',
    );
  });
}
