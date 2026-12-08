import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/models/highlight_state.dart';
import 'package:ermchat/models/moderation_entries.dart';
import 'package:ermchat/models/point_rewards.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:flutter_test/flutter_test.dart';

TwitchMessage _live(String id, {String login = 'alice', String channel = 'test', HighlightState? highlight}) =>
    TwitchMessage(login: login, text: 'hello $id', messageId: id, channel: channel, highlight: highlight);

TwitchMessage _reply(String id, String rootId) => TwitchMessage(
  login: 'bob',
  text: 'reply $id',
  messageId: id,
  channel: 'test',
  replyToParentId: rootId,
  replyThreadRootId: rootId,
);

const _mention = HighlightState(types: {HighlightType.username});

Chat _chat({DateTime Function()? now}) {
  final chat = Chat(now: now);
  addTearDown(chat.dispose);
  return chat;
}

void main() {
  group('Chat', () {
    test('clearAccountScopedState keeps rows and threads', () {
      final chat = _chat();
      final channel = chat.ensure('test');
      for (final msg in [_live('m1', login: 'me'), _live('m2'), _live('r1', login: 'alice'), _reply('c1', 'r1')]) {
        channel.receive(msg, maxMessages: 100, isSelected: true, ownLogin: 'me');
      }
      channel.threads.syncSavedKeys('test', {'test:r1'});
      final mentionMsg = _live('m3', highlight: _mention);
      channel.receive(mentionMsg, maxMessages: 100, isSelected: false, ownLogin: 'me');
      chat.noteMention();
      chat.mentions.add([mentionMsg], maxMessages: 100);
      channel.moderation.addHeld(
        const HeldMessage(messageId: 'h1', channel: 'test', userLogin: 'spammer', text: 'buy now', category: 'spam'),
      );
      final at = DateTime(2026, 1, 1);
      channel.moderation.addWarning(WarnEntry(at: at, channel: 'test', target: 'spammer', moderator: 'mod'));
      channel.moderation.putBan(BanEntry(at: at, channel: 'test', login: 'spammer', moderator: 'mod'));
      channel.moderation.noteSuspicious(SuspiciousInfo(at: at, channel: 'test', login: 'spammer', status: 'monitored'));
      channel.points.setRewards(const [
        PointReward(id: 'r1', title: 'Hydrate', cost: 100, isEnabled: true, isPaused: false),
      ]);
      channel.points.upsertRedemption(
        const PointRedemption(
          id: 'x1',
          userLogin: 'alice',
          rewardId: 'r1',
          rewardTitle: 'Hydrate',
          cost: 100,
          userInput: '',
          status: 'UNFULFILLED',
          redeemedAt: '2026-01-01T00:00:00Z',
        ),
      );

      chat.clearAccountScopedState();

      expect(channel.messages.length, 5);
      expect(channel.threads.threadFor('r1'), hasLength(2));
      expect(channel.unread.mentionCount, 0);
      expect(chat.unreadMentions, 0);
      expect(chat.mentions.isEmpty, isTrue);
      expect(channel.moderation.held, isEmpty);
      expect(channel.moderation.warnings, isEmpty);
      expect(channel.moderation.banFor('spammer'), isNull);
      expect(channel.moderation.suspiciousFor('spammer'), isNull);
      expect(channel.points.rewards, isEmpty);
      expect(channel.points.redemptions, isEmpty);
    });

    test('remove drops per-channel state and rebuilds aggregates', () {
      final chat = _chat();
      for (final name in ['a', 'b']) {
        chat.ensure(name);
        chat.receive(
          name,
          _live('m-$name', channel: name, highlight: _mention),
          maxMessages: 100,
          isSelected: false,
          ownLogin: null,
        );
      }
      expect(chat.unreadMentions, 2);
      chat.recordLoadFailure('a', 'emotes');
      expect(chat.loadFailedChannels.value, {'a'});
      final before = chat.mentions.version.value;

      chat.remove('a');

      expect(chat.names, ['b']);
      expect(chat.channelFor('a'), isNull);
      expect(chat.unreadMentions, 1);
      expect(chat.loadFailedChannels.value, isEmpty);
      expect(chat.mentions.items.map((m) => m.channel), ['b']);
      expect(chat.mentions.version.value, greaterThan(before));
      chat.remove('missing');
    });

    test('filtered rows are kept but never counted', () {
      final chat = _chat();
      var blocked = <String>{'spammer'};
      chat.filter.rule = (m) => blocked.contains(m.login);
      chat.ensure('test');
      void receive(TwitchMessage m) => chat.receive('test', m, maxMessages: 100, isSelected: false, ownLogin: null);
      receive(_live('m1', login: 'spammer', highlight: _mention));
      expect(chat.channelFor('test')!.messages.items, hasLength(1));
      expect(chat.unreadMentions, 0, reason: 'a hidden mention counted');
      expect(chat.mentions.items, isEmpty);

      blocked = {};
      chat.filter.invalidate();
      receive(_live('m2', login: 'bob', highlight: _mention));
      expect(chat.unreadMentions, 1);
      expect(
        chat.filter.hides(chat.channelFor('test')!.messages.items.last),
        isFalse,
        reason: 'a rule change shows the kept row again',
      );

      blocked = {'bob', 'spammer'};
      chat.filter.invalidate();
      expect(chat.unreadMentions, 0, reason: 'hiding a mention drops its count');
      expect(chat.channelFor('test')!.unread.hasMention, isFalse);
    });

    test('live message for a removed channel does not recreate it', () {
      final chat = _chat();
      chat.ensure('a');
      chat.remove('a');

      final result = chat.receive('a', _live('m1', channel: 'a'), maxMessages: 100, isSelected: false, ownLogin: null);

      expect(result.inserted, isFalse);
      expect(chat.contains('a'), isFalse, reason: 'zombie channel');
    });

    test('clearUnread returns cleared mentions and resets dots', () {
      final chat = _chat();
      final channel = chat.ensure('test');
      final msg = _live('m1', highlight: _mention);
      final result = channel.receive(msg, maxMessages: 100, isSelected: false, ownLogin: null);
      if (result.countMention) chat.noteMention();
      expect(chat.unreadMentions, 1);
      expect(channel.unread.mentionCount, 1);
      expect(chat.clearUnread('test'), 1);
      expect(chat.unreadMentions, 0);
      expect(channel.unread.hasUnread, isFalse);
      expect(channel.unread.hasMention, isFalse);
      expect(chat.clearUnread('test'), 0);
      expect(chat.clearUnread('missing'), 0);
    });

    test('receiveAll mirrors and counts a burst with one bell bump', () {
      final at = DateTime(2026, 1, 1);
      final chat = _chat(now: () => at);
      final channel = chat.ensure('test');
      final bump = chat.mentionsBump.value;
      final unread = chat.unreadVersion.value;
      final mirrored = chat.mentions.version.value;
      final buffered = channel.messages.version.value;
      final indexed = channel.threads.version.value;
      final batch = [for (var i = 0; i < 3; i++) _live('m$i', channel: 'test', highlight: _mention)];

      final result = chat.receiveAll('test', batch, maxMessages: 100, isSelected: false, ownLogin: null);

      expect(result.inserted.map((m) => m.messageId), ['m0', 'm1', 'm2']);
      expect(result.mentioned.map((m) => m.messageId), ['m0', 'm1', 'm2']);
      expect(result.counted, 3);
      expect(chat.unreadMentions, 3);
      expect(chat.mentions.items.map((m) => m.messageId), ['m2', 'm1', 'm0']);
      expect(chat.mentionsBump.value, bump + 1, reason: 'one bell bump per burst, not one per row');
      expect(chat.unreadVersion.value, unread + 1, reason: 'one tab rebuild per burst, not one per row');
      expect(chat.mentions.version.value, mirrored + 1, reason: 'one inbox mirror per burst, not one per row');
      expect(channel.messages.version.value, buffered + 1, reason: 'one row-list bump per burst, not one per row');
      expect(channel.threads.version.value, indexed, reason: 'no thread rows in the burst, no index bump');
    });

    test('receiveAll on a missing channel or empty batch inserts nothing', () {
      final chat = _chat(now: () => DateTime(2026, 1, 1));
      final empty = (inserted: const <TwitchMessage>[], mentioned: const <TwitchMessage>[], counted: 0);
      expect(chat.receiveAll('missing', [_live('m1')], maxMessages: 100, isSelected: false, ownLogin: null), empty);
      chat.ensure('test');
      final bump = chat.mentionsBump.value;
      final buffered = chat.channelFor('test')!.messages.version.value;
      expect(chat.receiveAll('test', const [], maxMessages: 100, isSelected: false, ownLogin: null), empty);
      expect(chat.mentionsBump.value, bump);
      expect(
        chat.channelFor('test')!.messages.version.value,
        buffered,
        reason: 'an empty batch never bumps the row list',
      );
    });

    test('a channel delete or edit touches the mirrored mention row', () {
      final chat = _chat(now: () => DateTime(2026, 1, 1));
      chat.ensure('test');
      void receive(String id) => chat.receive(
        'test',
        _live(id, channel: 'test', highlight: _mention),
        maxMessages: 100,
        isSelected: false,
        ownLogin: null,
      );
      receive('m1');
      final emitted = <String?>[];
      chat.mentions.messages.mutations.addListener(emitted.add);
      var before = chat.mentions.version.value;

      expect(chat.markDeleted('test', 'm1'), isTrue);

      expect(chat.mentions.version.value, before + 1, reason: 'the inbox tile rebuilds on a channel delete');
      expect(emitted, ['m1']);
      expect(chat.channelFor('test')!.messages.byId('m1')!.deleted, isTrue);

      // An id the inbox never mirrored touches nothing.
      chat.touchMentionRow('missing');
      expect(chat.mentions.version.value, before + 1);

      receive('m2');
      before = chat.mentions.version.value;
      expect(chat.channelFor('test')!.messages.updateText('m2', 'edited'), isTrue);
      chat.touchMentionRow('m2');

      expect(chat.mentions.version.value, before + 1, reason: 'the inbox tile rebuilds on a channel edit');
      expect(emitted, ['m1', 'm2']);
      expect(chat.mentions.items.singleWhere((m) => m.messageId == 'm2').text, 'edited');
    });

    test('receiveAll matches per-row receive exactly', () {
      final base = DateTime(2026, 1, 1);
      TwitchMessage row(int i, String id, {String login = 'alice', HighlightState? highlight, String? replyTo}) =>
          TwitchMessage(
            login: login,
            text: 'hello $id',
            messageId: id,
            channel: 'test',
            timestamp: base.add(Duration(milliseconds: i)),
            highlight: highlight,
            replyToParentId: replyTo,
            replyThreadRootId: replyTo,
          );
      List<TwitchMessage> traffic() => [
        row(0, 'k0'),
        row(1, 'k8', login: 'bob', highlight: _mention, replyTo: 'k0'),
        row(2, 'k1'),
        row(3, 'k2'),
        row(4, 'k2', login: 'bob'),
        row(5, 'k3', highlight: _mention),
        row(6, 'k4', login: 'spammer'),
        row(7, 'k5', login: 'me'),
        row(8, 'k6', highlight: _mention),
        row(9, 'k9', login: 'bob', highlight: _mention, replyTo: 'k1'),
        row(10, 'k10', login: 'bob', replyTo: 'k9'),
        row(11, 'k7', highlight: _mention),
        for (var i = 11; i < 24; i++) row(12 + i, 'k$i', login: 'user$i'),
      ];

      ({List<String?> ids, int unread, int mentions, List<String?> mirror, List<String?> thread, int msgVer}) run(
        bool batched,
      ) {
        final chat = _chat(now: () => DateTime(2026, 1, 1));
        final channel = chat.ensure('test');
        var blocked = {'spammer'};
        chat.filter.rule = (m) => blocked.contains(m.login);
        channel.threads.syncSavedKeys('test', {'test:k0'});
        channel.threads.pin('k9');
        const max = 12;
        if (batched) {
          chat.receiveAll('test', traffic(), maxMessages: max, isSelected: false, ownLogin: 'me');
        } else {
          for (final msg in traffic()) {
            chat.receive('test', msg, maxMessages: max, isSelected: false, ownLogin: 'me');
          }
        }
        // A deleted mention re-added stays dropped, with the same totals.
        // k8 is exempt, so it survives the trim in both modes.
        expect(chat.markDeleted('test', 'k8'), isTrue);
        final relive = _live('k8', highlight: _mention);
        if (batched) {
          final again = chat.receiveAll('test', [relive], maxMessages: max, isSelected: false, ownLogin: 'me');
          expect(again.inserted, isEmpty, reason: 'a deleted row never reinserts');
        } else {
          expect(chat.receive('test', relive, maxMessages: max, isSelected: false, ownLogin: 'me').inserted, isFalse);
        }
        blocked = {};
        chat.filter.invalidate();
        return (
          ids: [for (final m in channel.messages.items) m.messageId],
          unread: chat.unreadMentions,
          mentions: channel.unread.mentionCount,
          mirror: [for (final m in chat.mentions.items) m.messageId],
          thread: [for (final m in channel.threads.threadFor('k1') ?? const <TwitchMessage>[]) m.messageId],
          msgVer: channel.messages.version.value,
        );
      }

      final single = run(false);
      final burst = run(true);

      expect(burst.ids, single.ids, reason: 'same buffer order under batching');
      expect(burst.unread, single.unread, reason: 'same root total under batching');
      expect(burst.mentions, single.mentions, reason: 'same channel count under batching');
      expect(burst.mirror, single.mirror, reason: 'same mention mirror under batching');
      expect(burst.thread, single.thread, reason: 'same thread index under batching');
      expect(burst.ids, contains('k0'), reason: 'saved root survives the trim either way');
      expect(burst.ids, contains('k9'), reason: 'pinned reply survives the trim either way');
      expect(
        burst.unread,
        greaterThanOrEqualTo(1),
        reason: 'the exempt surviving mention still counts after the delete',
      );
      expect(burst.msgVer, lessThan(single.msgVer), reason: 'one row-list bump per burst, not one per row');
    });

    test('a bell clear consumes stale whisper counts without eating mentions', () {
      final chat = _chat(now: () => DateTime(2026, 1, 1));
      chat.noteWhisper();
      chat.noteWhisper();
      expect(chat.whisperUnread, 2);

      chat.clearAllUnread();

      expect(chat.whisperUnread, 0);
      chat.markWhispersSeen(2);
      expect(chat.unreadMentions, 0, reason: 'a stale tab count never drives the bell negative');

      chat.ensure('test');
      chat.receive(
        'test',
        _live('m1', channel: 'test', highlight: _mention),
        maxMessages: 100,
        isSelected: false,
        ownLogin: null,
      );
      chat.markWhispersSeen(5);
      expect(chat.unreadMentions, 1, reason: 'whisper marks never eat mention counts');
      expect(chat.whisperUnread, 0);
    });
  });
}
