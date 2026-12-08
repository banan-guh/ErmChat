// Account-switch cost bench: attributes the tap-to-settled sequence to named
// synchronous steps so fixes target measured cost, not guesses.
//
// Run: flutter test -r expanded tool/account_switch_bench_test.dart
//
// ignore_for_file: invalid_use_of_visible_for_testing_member
//
// Everything runs on fakes (mock secure storage, mock prefs, seeded chat) on
// the UI isolate, which is exactly the thread the freeze is on. Absolute ms
// are host-only; only deltas between runs on this host matter, and mock
// secure storage is faster than a real device keystore, so the storage rows
// are a floor, not a ceiling. No assertions on timing.
import 'dart:convert';
import 'dart:math';

import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/client/session.dart';
import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/emotes/emote_catalog.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/services/chat_history_controller.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/services/ignore_manager.dart';
import 'package:ermchat/services/message_policy.dart';
import 'package:ermchat/services/ping_manager.dart';
import 'package:ermchat/services/recent_messages.dart';
import 'package:ermchat/services/twitch_auth.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/services/user_store.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
  'omg',
  'bro',
  'what',
  'is',
  'this',
  'actually',
  'clip',
  'it',
  'nice',
  'hello',
  'from',
  'again',
  'so',
  'good',
  'wait',
  'really',
  'pog',
  'sadge',
  'copium',
  'yes',
  'W',
  'L',
  'monkaS',
];

String _text(Random r, String mention, int i) {
  final n = 4 + r.nextInt(12);
  final buf = <String>[];
  for (var k = 0; k < n; k++) {
    buf.add(_words[r.nextInt(_words.length)]);
  }
  if (i % 40 == 0) buf.insert(1 + r.nextInt(n), mention);
  return buf.join(' ');
}

TwitchMessage _row(Random r, String channel, String mention, int i) {
  return TwitchMessage(
    login: 'user${r.nextInt(300)}',
    displayName: 'User${r.nextInt(300)}',
    text: _text(r, mention, i),
    messageId: 'm$i',
    channel: channel,
    userId: '${100000 + r.nextInt(900000)}',
    timestamp: DateTime.utc(2026, 10, 15, 12).add(Duration(seconds: i)),
  );
}

Chat _fillChat(int channels, int perChannel, String mention) {
  final chat = Chat();
  final r = Random(7);
  for (var c = 0; c < channels; c++) {
    final name = 'ch$c';
    chat.ensure(name);
    for (var i = 0; i < perChannel; i++) {
      chat.receive(
        name,
        _row(r, name, mention, c * perChannel + i),
        maxMessages: 2000,
        isSelected: false,
        ownLogin: null,
      );
    }
  }
  return chat;
}

ChatHistoryController _controller(Chat chat, Session session, PingManager pings, EmoteManager emotes) {
  return ChatHistoryController(
    chat: chat,
    session: session,
    recentMessages: RecentMessagesService(),
    ignoreManager: IgnoreManager(),
    pingManager: pings,
    userStore: UserStore(),
    emoteManager: emotes,
    badgeService: TwitchBadgeService(),
    maxMessages: () => 500,
    recentMessagesLimit: () => 100,
  );
}

double _median(List<double> xs) {
  final s = List.of(xs)..sort();
  return s[s.length ~/ 2];
}

Future<double> _timeMs(int reps, Future<void> Function() fn) async {
  final out = <double>[];
  for (var i = 0; i < reps; i++) {
    final sw = Stopwatch()..start();
    await fn();
    sw.stop();
    out.add(sw.elapsedMicroseconds / 1000.0);
  }
  return _median(out);
}

double _timeMsSync(int reps, void Function() fn) {
  final out = <double>[];
  for (var i = 0; i < reps; i++) {
    final sw = Stopwatch()..start();
    fn();
    sw.stop();
    out.add(sw.elapsedMicroseconds / 1000.0);
  }
  return _median(out);
}

Emote _synEmote(String code, String id, EmoteType type, EmoteScope scope) => Emote(
  id: id,
  code: code,
  meta: switch (type) {
    EmoteType.sevenTv => const SevenTvMeta(),
    EmoteType.bttv => const BttvMeta(),
    EmoteType.ffz => const FfzMeta(),
    EmoteType.twitch => const TwitchMeta(kind: TwitchEmoteKind.standard),
  },
  scales: {EmoteScale.medium: 'https://example.com/$id.png'},
  scope: scope,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('account switch step timings', () async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final pings = PingManager();
    await pings.load();
    pings.setAccount('bob');

    // A. switchTo: sync notify latency vs full await (mock store: floor).
    final auth = TwitchAuth();
    auth.setCredentials(accessToken: 'token_a');
    auth.setUser('alice', '111');
    auth.setCredentials(accessToken: 'token_b');
    auth.setUser('bob', '222');
    await auth.switchTo('alice');
    var notifiedAt = 0;
    var callAt = 0;
    auth.addListener(() {
      notifiedAt = DateTime.now().microsecondsSinceEpoch;
    });
    const reps = 15;
    final notifyUs = <double>[];
    for (var i = 0; i < reps; i++) {
      final target = i.isEven ? 'bob' : 'alice';
      callAt = DateTime.now().microsecondsSinceEpoch;
      await auth.switchTo(target);
      notifyUs.add((notifiedAt - callAt).toDouble());
    }
    final fullMs = await _timeMs(10, () async {
      await auth.switchTo('bob');
      await auth.switchTo('alice');
    });

    // B. Registry serialization with web sessions (cookies dominate).
    String cookies(int bytes) => 'c=${'x' * bytes}';
    double encodeMs(int accounts, int cookieBytes) {
      final regs = [
        for (var i = 0; i < accounts; i++)
          TwitchAccount(login: 'user$i', userId: '$i', accessToken: 'tok$i', webCookies: cookies(cookieBytes)),
      ];
      return _timeMsSync(20, () {
        jsonEncode([for (final a in regs) a.toJson()]);
      });
    }

    // C. clearAccountScopedState scaling (sync fanout in _onAuthChanged).
    // Chats are built up front; only the clear is timed.
    double clearMs(int channels) {
      final chats = [for (var i = 0; i < 15; i++) _fillChat(channels, 500, 'bob')];
      final ms = _timeMsSync(15, () {
        chats.removeLast().clearAccountScopedState();
      });
      for (final c in chats) {
        c.dispose();
      }
      return ms;
    }

    // D. Retroactive mention scan scaling (sync on session.version).
    Future<double> scanMs(int channels, int perChannel, {bool prescan = false}) async {
      final chat = _fillChat(channels, perChannel, 'bob');
      final session = Session()..apply('bob', userId: '222');
      final emotes = EmoteManager();
      final controller = _controller(chat, session, pings, emotes);
      if (prescan) {
        // Highlights already set: exercises the highlight != null skip.
        final policy = ChatMessagePolicy(
          ignoreManager: null,
          pingManager: pings,
          userStore: UserStore(),
          session: session,
        );
        for (final name in chat.names) {
          for (final m in chat.channelFor(name)!.messages.items) {
            policy.applyPingHighlight(m, mentionOnly: true);
          }
        }
      }
      final ms = await _timeMs(5, () async {
        controller.scanForMentions();
      });
      // Re-scan needs fresh highlights to redo the work.
      controller.dispose();
      emotes.dispose();
      session.dispose();
      chat.dispose();
      return ms;
    }

    // E. Post-switch emote lookup rebuild + tokenize (first parse per channel).
    // Eight channels with distinct channel catalogs, 500 rows each.
    double emoteMs() {
      final emotes = EmoteManager();
      final r = Random(11);
      final global = EmoteCatalog(
        sevenTvGlobal: [for (var i = 0; i < 1500; i++) _synEmote('g$i', 'gid$i', EmoteType.sevenTv, EmoteScope.global)],
        bttvGlobal: [for (var i = 0; i < 500; i++) _synEmote('b$i', 'bid$i', EmoteType.bttv, EmoteScope.global)],
      );
      final channels = [for (var c = 0; c < 8; c++) 'ch$c'];
      final catalogs = {
        for (var c = 0; c < 8; c++)
          'ch$c': EmoteCatalog(
            sevenTvChannel: [
              for (var i = 0; i < 400; i++) _synEmote('c${c}_$i', 'cid${c}_$i', EmoteType.sevenTv, EmoteScope.channel),
            ],
          ),
      };
      emotes.store.seedGlobalFromCache(emotes.store.globalEpoch, global);
      for (final c in channels) {
        emotes.store.seedChannelFromCache(c, catalogs[c]!, const []);
      }
      final rows = {
        for (final c in channels) c: [for (var i = 0; i < 500; i++) _row(r, c, 'bob', i)],
      };
      return _timeMsSync(5, () {
        emotes.store.clearAccountScopedState();
        emotes.store.seedGlobalFromCache(emotes.store.globalEpoch, global);
        for (final c in channels) {
          emotes.store.seedChannelFromCache(c, catalogs[c]!, const []);
        }
        for (final c in channels) {
          for (final m in rows[c]!) {
            emotes.parseMessageEmotes(m, lookupChannel: c);
          }
        }
      });
    }

    // F. Reconnect page merge: _prepare (ping + learn + emote stamp) + merge.
    // Eight channels x 100 rows, as refetchAll fans out per channel.
    Future<double> mergeMs() async {
      final ms = <double>[];
      for (var rep = 0; rep < 5; rep++) {
        final chat = Chat();
        for (var c = 0; c < 8; c++) {
          chat.ensure('ch$c');
        }
        final session = Session()..apply('bob', userId: '222');
        final emotes = EmoteManager();
        final controller = _controller(chat, session, pings, emotes);
        final r = Random(13 + rep);
        final sw = Stopwatch()..start();
        for (var c = 0; c < 8; c++) {
          final rows = [for (var i = 0; i < 100; i++) _row(r, 'ch$c', 'bob', i)];
          controller.mergeHistory('ch$c', rows);
        }
        sw.stop();
        ms.add(sw.elapsedMicroseconds / 1000.0);
        controller.dispose();
        emotes.dispose();
        session.dispose();
        chat.dispose();
      }
      return _median(ms);
    }

    final scan1 = await scanMs(1, 500);
    final scan8 = await scanMs(8, 500);
    final scan8skip = await scanMs(8, 500, prescan: true);
    final merge = await mergeMs();

    // G. Refilter fanout (chatReady false/true + blockedLogins clear each
    // invalidate; the recount early-outs when no mentions are counted).
    double refilterMs() {
      final chat = _fillChat(8, 500, 'bob');
      final ms = _timeMsSync(15, () {
        chat.filter.invalidate();
      });
      chat.dispose();
      return ms;
    }

    // ignore: avoid_print
    print('''
account-switch bench (host-only ms, median of reps; mock store is a floor)
A switchTo notify latency us : ${(_median(notifyUs) / 1000).toStringAsFixed(3)}ms (sync apply+fanout)
A switchTo full await 2 flips: ${fullMs.toStringAsFixed(2)}ms (mock secure storage)
B jsonEncode 2 accounts 0B cookies: ${encodeMs(2, 0).toStringAsFixed(3)}ms
B jsonEncode 2 accounts 4KB cookies: ${encodeMs(2, 4096).toStringAsFixed(3)}ms
B jsonEncode 8 accounts 4KB cookies: ${encodeMs(8, 4096).toStringAsFixed(3)}ms
C clearAccountScopedState 2ch x500: ${clearMs(2).toStringAsFixed(2)}ms
C clearAccountScopedState 8ch x500: ${clearMs(8).toStringAsFixed(2)}ms
D scanForMentions 1ch x500 : ${scan1.toStringAsFixed(2)}ms
D scanForMentions 8ch x500 : ${scan8.toStringAsFixed(2)}ms
D scanForMentions 8ch x500 prescanned: ${scan8skip.toStringAsFixed(2)}ms
E emote clear+reseed+8x500 parses: ${emoteMs().toStringAsFixed(2)}ms
F mergeHistory 8x100-row pages: ${merge.toStringAsFixed(2)}ms
G filter.invalidate 8ch x500 : ${refilterMs().toStringAsFixed(3)}ms''');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
