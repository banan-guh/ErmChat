import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/models/highlight_state.dart';
import 'package:ermchat/models/moderation_entries.dart';
import 'package:ermchat/models/point_rewards.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:flutter_test/flutter_test.dart';

TwitchMessage _live(
  String id, {
  String login = 'alice',
  String channel = 'test',
  HighlightState? highlight,
}) => TwitchMessage(
  login: login,
  text: 'hello $id',
  messageId: id,
  channel: channel,
  highlight: highlight,
);

TwitchMessage _reply(String id, String rootId) => TwitchMessage(
  login: 'bob',
  text: 'reply $id',
  messageId: id,
  channel: 'test',
  replyToParentId: rootId,
  replyThreadRootId: rootId,
);

const _mention = HighlightState(types: {HighlightType.username});

void main() {
  group('Chat', () {
    test('clearAccountScopedState keeps rows and threads', () {
      final chat = Chat();
      addTearDown(chat.dispose);
      final channel = chat.ensure('test');
      channel.receive(
        _live('m1', login: 'me'),
        maxMessages: 100,
        isSelected: true,
        ownLogin: 'me',
      );
      channel.receive(
        _live('m2'),
        maxMessages: 100,
        isSelected: true,
        ownLogin: 'me',
      );
      channel.receive(
        _live('r1', login: 'alice'),
        maxMessages: 100,
        isSelected: true,
        ownLogin: 'me',
      );
      channel.receive(
        _reply('c1', 'r1'),
        maxMessages: 100,
        isSelected: true,
        ownLogin: 'me',
      );
      channel.threads.syncSavedKeys('test', {'test:r1'});
      final mentionMsg = _live('m3', highlight: _mention);
      channel.receive(
        mentionMsg,
        maxMessages: 100,
        isSelected: false,
        ownLogin: 'me',
      );
      chat.noteMention();
      chat.mentions.add([mentionMsg], maxMessages: 100);
      channel.moderation.addHeld(
        const HeldMessage(
          messageId: 'h1',
          channel: 'test',
          userLogin: 'spammer',
          text: 'buy now',
          category: 'spam',
        ),
      );
      final at = DateTime(2026, 1, 1);
      channel.moderation.addFeed(
        ModActivityEntry(
          at: at,
          channel: 'test',
          action: 'ban',
          moderator: 'mod',
          target: 'spammer',
        ),
      );
      channel.moderation.addWarning(
        WarnEntry(at: at, channel: 'test', target: 'spammer', moderator: 'mod'),
      );
      channel.moderation.putBan(
        BanEntry(at: at, channel: 'test', login: 'spammer', moderator: 'mod'),
      );
      channel.moderation.noteSuspicious(
        SuspiciousInfo(
          at: at,
          channel: 'test',
          login: 'spammer',
          status: 'monitored',
        ),
      );
      channel.points.setRewards(const [
        PointReward(
          id: 'r1',
          title: 'Hydrate',
          cost: 100,
          isEnabled: true,
          isPaused: false,
        ),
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
      expect(channel.moderation.feed, isEmpty);
      expect(channel.moderation.warnings, isEmpty);
      expect(channel.moderation.banFor('spammer'), isNull);
      expect(channel.moderation.suspiciousFor('spammer'), isNull);
      expect(channel.points.rewards, isEmpty);
      expect(channel.points.redemptions, isEmpty);
    });

    test('remove drops per-channel state and rebuilds aggregates', () {
      final chat = Chat();
      addTearDown(chat.dispose);
      final channel = chat.ensure('a');
      channel.receive(
        _live('m1', channel: 'a', highlight: _mention),
        maxMessages: 100,
        isSelected: false,
        ownLogin: 'me',
      );
      chat.noteMention();
      chat.recordLoadFailure('a', 'emotes');
      expect(chat.loadFailedChannels.value, {'a'});

      chat.remove('a');

      expect(chat.names, isEmpty);
      expect(chat.channelFor('a'), isNull);
      expect(chat.unreadMentions, 0);
      expect(chat.loadFailedChannels.value, isEmpty);
      chat.remove('missing');
    });

    test('remove drops the channel rows from the mentions mirror', () {
      final chat = Chat();
      addTearDown(chat.dispose);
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
      final before = chat.mentions.version.value;

      chat.remove('a');

      expect(chat.mentions.items.map((m) => m.channel), ['b']);
      expect(chat.mentions.version.value, greaterThan(before));
    });

    test('filtered rows are kept but never counted', () {
      final chat = Chat();
      addTearDown(chat.dispose);
      var blocked = <String>{'spammer'};
      chat.filter.rule = (m) => blocked.contains(m.login);
      chat.ensure('test');
      void receive(TwitchMessage m) => chat.receive(
        'test',
        m,
        maxMessages: 100,
        isSelected: false,
        ownLogin: null,
      );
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
      expect(
        chat.unreadMentions,
        0,
        reason: 'hiding a mention drops its count',
      );
      expect(chat.channelFor('test')!.unread.hasMention, isFalse);
    });

    test('live message for a removed channel does not recreate it', () {
      final chat = Chat();
      addTearDown(chat.dispose);
      chat.ensure('a');
      chat.remove('a');

      final result = chat.receive(
        'a',
        _live('m1', channel: 'a'),
        maxMessages: 100,
        isSelected: false,
        ownLogin: null,
      );

      expect(result.inserted, isFalse);
      expect(chat.contains('a'), isFalse, reason: 'zombie channel');
    });

    test('clearUnread returns cleared mentions and resets dots', () {
      final chat = Chat();
      addTearDown(chat.dispose);
      final channel = chat.ensure('test');
      final msg = _live('m1', highlight: _mention);
      final result = channel.receive(
        msg,
        maxMessages: 100,
        isSelected: false,
        ownLogin: null,
      );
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
      final chat = Chat(now: () => at);
      addTearDown(chat.dispose);
      chat.ensure('test');
      final bump = chat.mentionsBump.value;
      final unread = chat.unreadVersion.value;
      final mirrored = chat.mentions.version.value;
      final batch = [
        for (var i = 0; i < 3; i++)
          _live('m$i', channel: 'test', highlight: _mention),
      ];

      final result = chat.receiveAll(
        'test',
        batch,
        maxMessages: 100,
        isSelected: false,
        ownLogin: null,
      );

      expect(result.inserted, 3);
      expect(result.mentioned, 3);
      expect(result.counted, 3);
      expect(chat.unreadMentions, 3);
      expect(chat.mentions.items.map((m) => m.messageId), ['m2', 'm1', 'm0']);
      expect(
        chat.mentionsBump.value,
        bump + 1,
        reason: 'one bell bump per burst, not one per row',
      );
      expect(
        chat.unreadVersion.value,
        unread + 1,
        reason: 'one tab rebuild per burst, not one per row',
      );
      expect(
        chat.mentions.version.value,
        mirrored + 1,
        reason: 'one inbox mirror per burst, not one per row',
      );
    });

    test('receiveAll on a missing channel or empty batch inserts nothing', () {
      final chat = Chat(now: () => DateTime(2026, 1, 1));
      addTearDown(chat.dispose);
      const empty = (inserted: 0, mentioned: 0, counted: 0);
      expect(
        chat.receiveAll(
          'missing',
          [_live('m1')],
          maxMessages: 100,
          isSelected: false,
          ownLogin: null,
        ),
        empty,
      );
      chat.ensure('test');
      final bump = chat.mentionsBump.value;
      expect(
        chat.receiveAll(
          'test',
          const [],
          maxMessages: 100,
          isSelected: false,
          ownLogin: null,
        ),
        empty,
      );
      expect(chat.mentionsBump.value, bump);
    });

    test('a channel delete touches the mirrored mention row', () {
      final chat = Chat(now: () => DateTime(2026, 1, 1));
      addTearDown(chat.dispose);
      chat.ensure('test');
      chat.receive(
        'test',
        _live('m1', channel: 'test', highlight: _mention),
        maxMessages: 100,
        isSelected: false,
        ownLogin: null,
      );
      final before = chat.mentions.version.value;
      final emitted = <String?>[];
      chat.mentions.messages.mutations.addListener(emitted.add);

      expect(chat.markDeleted('test', 'm1'), isTrue);

      expect(
        chat.mentions.version.value,
        before + 1,
        reason: 'the inbox tile rebuilds on a channel delete',
      );
      expect(emitted, ['m1']);
      expect(chat.channelFor('test')!.messages.byId('m1')!.deleted, isTrue);

      // An id the inbox never mirrored touches nothing.
      chat.touchMentionRow('missing');
      expect(chat.mentions.version.value, before + 1);
    });

    test('a channel edit touches the mirrored mention row', () {
      final chat = Chat(now: () => DateTime(2026, 1, 1));
      addTearDown(chat.dispose);
      chat.ensure('test');
      chat.receive(
        'test',
        _live('m1', channel: 'test', highlight: _mention),
        maxMessages: 100,
        isSelected: false,
        ownLogin: null,
      );
      final emitted = <String?>[];
      chat.mentions.messages.mutations.addListener(emitted.add);
      final before = chat.mentions.version.value;

      expect(
        chat.channelFor('test')!.messages.updateText('m1', 'edited'),
        isTrue,
      );
      chat.touchMentionRow('m1');

      expect(
        chat.mentions.version.value,
        before + 1,
        reason: 'the inbox tile rebuilds on a channel edit',
      );
      expect(emitted, ['m1']);
      expect(chat.mentions.items.single.text, 'edited');
    });

    test(
      'a bell clear consumes stale whisper counts without eating mentions',
      () {
        final chat = Chat(now: () => DateTime(2026, 1, 1));
        addTearDown(chat.dispose);
        chat.noteWhisper();
        chat.noteWhisper();
        expect(chat.whisperUnread, 2);

        chat.clearAllUnread();

        expect(chat.whisperUnread, 0);
        chat.markWhispersSeen(2);
        expect(
          chat.unreadMentions,
          0,
          reason: 'a stale tab count never drives the bell negative',
        );

        chat.ensure('test');
        chat.receive(
          'test',
          _live('m1', channel: 'test', highlight: _mention),
          maxMessages: 100,
          isSelected: false,
          ownLogin: null,
        );
        chat.markWhispersSeen(5);
        expect(
          chat.unreadMentions,
          1,
          reason: 'whisper marks never eat mention counts',
        );
        expect(chat.whisperUnread, 0);
      },
    );
  });
}
