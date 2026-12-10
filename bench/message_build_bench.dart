// Group: text build.
//
// Run: flutter test bench/message_build_bench.dart
//
// Builds body InlineSpans for 600 messages with a fresh MessageBuilder per
// pass, so every row is a cold build rather than a cache hit. The mix is
// bench/corpus.dart: plain chat, Twitch emotes, 7TV emotes resolved against
// a seeded catalog, links, mentions, actions and unicode. Reports ms per
// row and rows per second.
//
// Only span construction is timed. Text layout, shaping, painting, badge
// spans and image decode are not. This is the desktop JIT VM, so the figure
// cannot be read as phone milliseconds. The catalog and corpus are
// generated, since the tree has no captured chat log.
import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/models/twitch_badge.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/services/emote_cache_manager.dart';
import 'package:ermchat/services/emote_images.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/services/third_party_badge_service.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/widgets/message_builder.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'corpus.dart';
import 'stats.dart';

const _channel = 'bench';
const _count = 600;
const _passes = 5;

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
  test('message build bench', () async {
    // The bench runs under flutter test without a platform prefs store.
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({});
    printGroupHeader('text build', 'flutter test bench/message_build_bench.dart');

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

    final corpus = buildCorpus(count: _count, seed: 21);
    final messages = <TwitchMessage>[];
    for (var i = 0; i < corpus.length; i++) {
      final m = corpus[i];
      final msg = TwitchMessage(
        login: m.login,
        displayName: m.displayName,
        userId: m.userId,
        text: m.text,
        color: m.color.isEmpty ? null : m.color,
        messageId: benchMessageId(i),
        channel: _channel,
        isSystem: m.isSystem,
        isAction: m.isAction,
        isFirstMessage: m.isFirst,
        msgId: m.msgId,
        badges: _badges(m.badges),
        emotePositions: [
          for (final e in m.twitch)
            EmotePosition(emoteId: e.id, startIndex: e.start, endIndex: e.end, emoteCode: e.code),
        ],
      );
      // Tokens are stamped at ingest in the app. Stamp them here too, so the
      // bench measures the render path and not a one-off parse.
      msg.emoteTokens = m.isSystem ? null : emotes.parseMessageEmotes(msg, lookupChannel: _channel);
      messages.add(msg);
    }

    final stats = Stats();
    var spans = 0;
    for (var pass = 0; pass < _passes; pass++) {
      final builder = MessageBuilder(
        emoteSource: emotes,
        badgeService: TwitchBadgeService(),
        thirdPartyBadgeService: ThirdPartyBadgeService(),
        onShowEmoteSheet: (_) {},
      );
      for (final msg in messages) {
        final sw = Stopwatch()..start();
        final built = builder.buildMessageSpans(msg, _channel, Colors.black);
        sw.stop();
        spans += built.length;
        stats.addMicros(sw.elapsedMicroseconds);
      }
    }

    stats.printLine('text build', 'buildMessageSpans', extra: 'messages=$_count passes=$_passes spans=$spans');
    // ignore: avoid_print
    print(
      'text build throughput rowsPerSecond=${(1e6 / stats.meanUs).toStringAsFixed(0)} '
      'msPerRow=${(stats.meanUs / 1000).toStringAsFixed(4)}',
    );
  });
}
