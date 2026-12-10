// Group: ingest.
//
// Run: flutter test bench/ingest_bench.dart
//
// Feeds 600 realistic messages through ChatIngestion.onMessage at a fixed
// 500 messages per second, in bursts of 8 every 16 ms, with a live keyword
// rewrite rule, an ignore list, username and custom ping rules, a hide rule
// for blocked users, and a selected channel. Each burst is timed from the
// first onMessage through the microtask flush, so the figure covers keyword
// rewrite, ping evaluation, filter, emote stamping, user learning and the
// fold into Chat, including its notify and unread work.
//
// messagesPerSecond is the CPU ceiling: batch time divided into the batch.
// It cannot tell you what happens with a slower device, a larger channel
// history, the archive writer attached, or per-frame render cost. The
// corpus is generated, since the tree has no captured chat log, and this is
// the desktop JIT VM rather than a release build on a phone.

import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/client/session.dart';
import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/irc/decode/decoder.dart';
import 'package:ermchat/irc/transport/read.dart';
import 'package:ermchat/irc/transport/write.dart';
import 'package:ermchat/models/ping_rule.dart';
import 'package:ermchat/models/twitch_badge.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/services/chat_ingestion.dart';
import 'package:ermchat/services/chat_sender.dart';
import 'package:ermchat/services/emote_cache_manager.dart';
import 'package:ermchat/services/emote_images.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/services/ignore_manager.dart';
import 'package:ermchat/services/message_policy.dart';
import 'package:ermchat/services/moderation_hub.dart';
import 'package:ermchat/services/ping_manager.dart';
import 'package:ermchat/services/twitch_auth.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/services/user_store.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'corpus.dart';
import 'stats.dart';

const _channel = 'bench';
const _count = 600;
const _burst = 8;
const _cadence = Duration(milliseconds: 16);

Emote _sevenTvEmote(String code) => Emote(
  id: benchTokenId(code),
  code: code,
  meta: const SevenTvMeta(),
  scales: {EmoteScale.medium: 'https://cdn.7tv.app/emote/$code/2x.webp'},
  scope: EmoteScope.channel,
);

List<MessageBadge>? _badges(String raw) {
  if (raw.isEmpty) return null;
  return [
    for (final part in raw.split(','))
      MessageBadge(setId: part.substring(0, part.indexOf('/')), versionId: part.substring(part.indexOf('/') + 1)),
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('ingest bench', () async {
    // The bench runs under flutter test without a platform prefs store.
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({});
    printGroupHeader('ingest', 'flutter test bench/ingest_bench.dart');

    // No platform path provider here, so the emote cache stays in memory.
    // ignore: invalid_use_of_visible_for_testing_member
    final cache = EmoteCacheManager.forTesting(
      Config('bench', repo: NonStoringObjectProvider(), fileSystem: MemoryCacheSystem()),
    );
    final emotes = EmoteManager(
      fetchStagger: Duration.zero,
      images: EmoteImages(cacheManager: cache),
    );
    emotes.updateSevenTvEmotes(_channel, added: [for (final code in benchEmoteCodes) _sevenTvEmote(code)]);

    final ignore = IgnoreManager();
    await ignore.load();
    ignore
      ..upsertKeyword(const IgnoreEntry(id: 'kw1', pattern: 'lol', replacement: 'LULW'))
      ..upsertKeyword(const IgnoreEntry(id: 'kw2', pattern: 'catJAM', replacement: 'catJAM catJAM'))
      ..upsertUser(const IgnoreEntry(id: 'u1', pattern: 'blockeduser'));

    final ping = PingManager();
    await ping.load();
    ping
      ..setAccount('viewer')
      ..upsertRule(const PingRule(id: 'r1', kind: PingRuleKind.message, type: 'username'))
      ..upsertRule(const PingRule(id: 'r2', kind: PingRuleKind.message, type: 'custom', pattern: 'erm'))
      ..upsertRule(const PingRule(id: 'r3', kind: PingRuleKind.user, pattern: 'chatter7'));

    final chat = Chat();
    chat.ensure(_channel);
    final hide = ChatHideRule(
      isReady: () => true,
      isBlocked: (login) => login == 'blockeduser',
      ignoreManager: ignore,
      sharedChatMode: () => 'show',
    );
    chat.filter.rule = hide.call;

    final session = Session()..seed('viewer', userId: 'viewer-id');
    final irc = IrcService();
    final ircRead = IrcReadService();
    final auth = TwitchAuth();
    var archived = 0;
    var shown = 0;
    var mentioned = 0;
    final ingestion = ChatIngestion(
      irc: irc,
      ircRead: ircRead,
      readDecoder: IrcChatDecoder(ircRead.onIrcMessage),
      writeDecoder: IrcChatDecoder(irc.onIrcMessage),
      chat: chat,
      session: session,
      userStore: UserStore(),
      emoteManager: emotes,
      badgeService: TwitchBadgeService(),
      twitchAuth: auth,
      sender: ChatSender(
        irc: irc,
        session: session,
        twitchAuth: auth,
        onCommand: (_, _, _) {},
        getReplyToMsg: () => null,
        setReplyToMsg: (_) {},
        onSystemMessage: (_, _) {},
        slowModeSeconds: (_) => 0,
        selfBadges: (_) => const {},
      ),
      moderation: ModerationHub(
        chat: chat,
        session: session,
        isModerationActive: (_) => false,
        onSystemMessage: (_, _) {},
        onSelfTimeoutArmed: (_, _) {},
        onSelfTimeoutCleared: (_) {},
      ),
      ignoreManager: ignore,
      pingManager: ping,
      mentionsChannel: '@mentions',
      getMaxMessagesPerChannel: () => 500,
      getSelectedChannel: () => _channel,
      isBlocked: (login) => login == 'blockeduser',
      isModerationActive: (_) => false,
      isJoinFailureNotified: (_) => false,
      onSystemMessage: (_, _, {accent, messageId}) {},
      onArchiveMessage: (_, _) => archived++,
      onChatMessage: (_, _) => shown++,
      onMention: (_, _) => mentioned++,
    );

    final t0 = DateTime.utc(2026, 9, 1, 12);
    final corpus = buildCorpus(count: _count, seed: 11);
    final messages = [
      for (var i = 0; i < corpus.length; i++)
        TwitchMessage(
          login: corpus[i].login,
          displayName: corpus[i].displayName,
          userId: corpus[i].userId,
          text: corpus[i].text,
          color: corpus[i].color.isEmpty ? null : corpus[i].color,
          timestamp: t0.add(Duration(milliseconds: i * 2)),
          messageId: benchMessageId(i),
          channel: _channel,
          isSystem: corpus[i].isSystem,
          isAction: corpus[i].isAction,
          isFirstMessage: corpus[i].isFirst,
          msgId: corpus[i].msgId,
          badges: _badges(corpus[i].badges),
          emotePositions: [
            for (final e in corpus[i].twitch)
              EmotePosition(emoteId: e.id, startIndex: e.start, endIndex: e.end, emoteCode: e.code),
          ],
          replyToParentId: corpus[i].isReply && i > 0 ? benchMessageId(i - 1) : null,
          replyThreadRootId: corpus[i].isReply && i > 0 ? benchMessageId(i - 1) : null,
          replyToUser: corpus[i].isReply && i > 0 ? corpus[i - 1].login : null,
          replyToText: corpus[i].isReply && i > 0 ? corpus[i - 1].text : null,
        ),
    ];

    final stats = Stats();
    final wall = Stopwatch()..start();
    for (var i = 0; i < messages.length; i += _burst) {
      final tick = Stopwatch()..start();
      final end = (i + _burst).clamp(0, messages.length);
      for (var j = i; j < end; j++) {
        ingestion.onMessage(messages[j]);
      }
      await Future<void>.delayed(Duration.zero);
      tick.stop();
      stats.addMicros(tick.elapsedMicroseconds ~/ (end - i));
      final remaining = _cadence - tick.elapsed;
      if (remaining > Duration.zero) await Future<void>.delayed(remaining);
    }
    wall.stop();

    ingestion.dispose();
    chat.dispose();

    stats.printLine('ingest', 'onMessage', extra: 'burst=$_burst cadenceMs=${_cadence.inMilliseconds}');
    // ignore: avoid_print
    print(
      'ingest throughput messages=$_count messagesPerSecond=${(1e6 / stats.meanUs).toStringAsFixed(0)} '
      'drivenPerSecond=${(messages.length / wall.elapsedMicroseconds * 1e6).toStringAsFixed(0)} '
      'archived=$archived shown=$shown mentions=$mentioned',
    );
  });
}
