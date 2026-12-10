/// Seeded chat corpus shared by the benches.
///
/// The vocabulary and shapes mirror the app's own fake chat feed, which is
/// the load generator shipped for battery tuning. Archive benches map it to
/// [ArchiveRow] values, the UI benches map it to [TwitchMessage] values.
/// There is no captured archive database or chat log in the tree, so this is
/// the closest thing to a real corpus that exists here.
library;

import 'dart:math';

import 'package:ermchat/archive/archive_row.dart';

/// Chat vocabulary, same list the in-app fake feed draws from.
const benchWords = [
  'lol',
  'the',
  'is',
  'that',
  'what',
  'no',
  'yes',
  'chat',
  'clip',
  'it',
  'bro',
  'actually',
  'insane',
  'wait',
  'true',
  'real',
  'gg',
  'nice',
  'huh',
  'streamer',
  'again',
  'so',
  'good',
  'this',
  'why',
  'LMAO',
  'W',
  'L',
];

/// Third-party emote codes a channel has enabled.
const benchEmoteCodes = [
  'catJAM',
  'KEKW',
  'PauseChamp',
  'monkaS',
  'Sadge',
  'COPIUM',
  'pepeD',
  'LULW',
  'widepeepoHappy',
  'catKISS',
  'EZ',
  'Clap',
  'peepoLeave',
  'forsenE',
  'xqcL',
];

/// Twitch emotes with their real ids, as the IRC `emotes` tag carries them.
const benchTwitchEmotes = [
  (id: '25', code: 'Kappa'),
  (id: '305954156', code: 'PogChamp'),
  (id: '1902', code: 'Keepo'),
  (id: '88', code: 'Pog'),
  (id: '86', code: 'BibleThump'),
];

const benchColors = ['#FF4500', '#1E90FF', '#9ACD32', '#DAA520', ''];
const benchBadges = ['', 'subscriber/12', 'subscriber/3,vip/1', 'moderator/1', 'broadcaster/1'];

/// One emote occurrence. End is exclusive, matching EmotePosition.
class BenchEmote {
  const BenchEmote(this.id, this.code, this.start, this.end);

  final String id;
  final String code;
  final int start;
  final int end;

  /// Stored key an archive token uses for a third-party emote.
  String get tokenKey => 'sevenTv:$id:$code';
}

/// One message, before either bench turns it into its own row type.
class BenchMessage {
  const BenchMessage({
    required this.text,
    required this.login,
    required this.displayName,
    required this.userId,
    required this.color,
    required this.badges,
    required this.isAction,
    required this.isFirst,
    required this.isReply,
    required this.isSystem,
    required this.twitch,
    required this.thirdParty,
    this.msgId,
  });

  final String text;
  final String login;
  final String displayName;
  final String userId;
  final String color;
  final String badges;
  final bool isAction;
  final bool isFirst;
  final bool isReply;
  final bool isSystem;

  /// A Twitch msg-id tag such as `highlighted-message`.
  final String? msgId;

  final List<BenchEmote> twitch;
  final List<BenchEmote> thirdParty;
}

const _rareWord = 'zephyr';
const _link = 'https://clips.twitch.tv/FancyClipSlug';

/// A thread root no row carries, so replies span blocks the way a long
/// archived thread does after its root block pruned.
const benchThreadRootId = '00000000-0000-4000-9000-000000000001';

/// Builds [count] messages. One corpus feeds every bench, so the same row
/// mix reaches the codec, the store and the span builder.
List<BenchMessage> buildCorpus({int count = 600, int seed = 7}) {
  final r = Random(seed);
  final out = <BenchMessage>[];
  for (var i = 0; i < count; i++) {
    final user = r.nextInt(400);
    final login = i % 97 == 0
        ? 'blockeduser'
        : i % 61 == 0
        ? 'viewer'
        : 'chatter$user';
    final text = StringBuffer();
    final twitch = <BenchEmote>[];
    final thirdParty = <BenchEmote>[];
    final parts = 1 + r.nextInt(r.nextInt(10) == 0 ? 20 : 7);
    for (var p = 0; p < parts; p++) {
      if (p > 0) text.write(' ');
      final roll = r.nextInt(100);
      if (roll < 12) {
        final e = benchTwitchEmotes[r.nextInt(benchTwitchEmotes.length)];
        final start = text.length;
        text.write(e.code);
        twitch.add(BenchEmote(e.id, e.code, start, text.length));
      } else if (roll < 44) {
        final code = benchEmoteCodes[r.nextInt(benchEmoteCodes.length)];
        final start = text.length;
        text.write(code);
        thirdParty.add(BenchEmote('e${benchEmoteCodes.indexOf(code)}', code, start, text.length));
      } else {
        text.write(benchWords[r.nextInt(benchWords.length)]);
      }
    }
    if (i % 173 == 0) text.write(' $_rareWord');
    if (r.nextInt(100) < 4) text.write(' @viewer');
    if (r.nextInt(100) < 3) text.write(' $_link');
    if (r.nextInt(100) < 2) text.write(' \u{1F44B}\u{1F3FD}');
    out.add(
      BenchMessage(
        text: text.toString(),
        login: login,
        displayName: login == 'chatter$user' ? 'Chatter$user' : login,
        userId: login == 'viewer' ? 'viewer-id' : '${900000 + user}',
        color: benchColors[r.nextInt(benchColors.length)],
        badges: benchBadges[r.nextInt(benchBadges.length)],
        isAction: r.nextInt(40) == 0,
        isFirst: r.nextInt(80) == 0,
        isReply: r.nextInt(12) == 0,
        isSystem: r.nextInt(100) == 0,
        msgId: r.nextInt(30) == 0 ? 'highlighted-message' : null,
        twitch: twitch,
        thirdParty: thirdParty,
      ),
    );
  }
  return out;
}

/// A stable UUID-shaped id for row [i].
String benchMessageId(int i) {
  final hex = i.toRadixString(16).padLeft(12, '0');
  return '00000000-0000-4000-8000-$hex';
}

/// Stable 7TV-shaped id for a third-party emote code.
String benchTokenId(String code) => 'e${benchEmoteCodes.indexOf(code)}';

/// One encoded-shape block of archive rows, [block] blocks into the corpus.
/// Reply refs point at earlier rows of the same block, as a seal sees them.
List<ArchiveRow> benchRowsForBlock(int block, {int rowsPerBlock = 256}) {
  final base = block * rowsPerBlock;
  final corpus = buildCorpus(count: rowsPerBlock, seed: 500 + block);
  final rows = <ArchiveRow>[];
  for (var i = 0; i < corpus.length; i++) {
    final m = corpus[i];
    // One long thread answers the same root from the first 64 blocks, so a
    // thread read spans blocks rather than a single seal.
    final longThread = block < 64 && i > 0 && i % 16 == 0 && !m.isSystem;
    final reply = longThread || (m.isReply && i > 0);
    final parentIndex = m.isReply && i > 0 ? (i * 37 + block) % i : null;
    final root = longThread ? benchThreadRootId : (parentIndex == null ? null : benchMessageId(base + parentIndex));
    final id = m.isSystem ? null : benchMessageId(base + i);
    rows.add(
      ArchiveRow(
        timestampMs: 1760000000000 + base * 400 + i * 400,
        text: block == 3 && i == 5 ? '${m.text} quokka' : m.text,
        user: (base + i) % 400,
        isSystem: m.isSystem,
        isAction: m.isAction,
        isFirstMessage: m.isFirst,
        messageId: id,
        replyParentId: reply ? root : null,
        threadRootId: reply ? root : null,
        replyToUser: reply ? (longThread ? 'rooter' : corpus[parentIndex!].login) : null,
        msgId: m.msgId,
        emotes: [for (final e in m.twitch) ArchiveEmote(e.id, e.start, e.end)],
        tokens: [for (final e in m.thirdParty) ArchiveToken(e.tokenKey, e.start, e.end)],
        tokensStored: m.thirdParty.isNotEmpty,
        extraTags: reply ? const [(ArchiveRow.replyBodyTag, 'parent text')] : const [],
      ),
    );
  }
  return rows;
}
