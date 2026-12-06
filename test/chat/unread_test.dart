import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/models/highlight_state.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:flutter_test/flutter_test.dart';

TwitchMessage _live(
  String id, {
  String login = 'alice',
  bool history = false,
  HighlightType type = HighlightType.username,
}) => TwitchMessage(
  login: login,
  text: 'hello',
  messageId: id,
  channel: 'test',
  isHistory: history,
)..highlight = HighlightState(types: {type});

Chat _chat() {
  final chat = Chat();
  addTearDown(chat.dispose);
  return chat;
}

void main() {
  group('Chat.receive mention and unread counting', () {
    test(
      'mentions mirror always, count only when the channel is unselected',
      () {
        for (final (name, selected, type, counted) in [
          ('unselected channel', false, HighlightType.username, true),
          ('selected channel', true, HighlightType.reply, false),
        ]) {
          final chat = _chat();
          chat.ensure('test');
          final result = chat.receive(
            'test',
            _live('m1', type: type),
            maxMessages: 10,
            isSelected: selected,
            ownLogin: null,
          );
          expect(result.inserted, isTrue);
          expect(result.mentioned, isTrue);
          expect(result.countMention, counted);
          expect(chat.unreadMentions, counted ? 1 : 0);
          expect(chat.mentionsBump.value, counted ? 1 : 0);
          expect(chat.mentions.items.single.messageId, 'm1', reason: name);
        }
      },
    );

    test('own, history and system rows never count', () {
      for (final (name, msg, ownLogin) in <(String, TwitchMessage, String?)>[
        ('own messages', _live('m1', login: 'me'), 'me'),
        ('history rows', _live('m1', history: true), null),
        (
          'system rows',
          TwitchMessage(
            login: '',
            text: 'slow mode on',
            isSystem: true,
            channel: 'test',
          ),
          null,
        ),
      ]) {
        final chat = _chat();
        chat.ensure('test');
        final result = chat.receive(
          'test',
          msg,
          maxMessages: 10,
          isSelected: false,
          ownLogin: ownLogin,
        );
        expect(result.inserted, isTrue);
        expect(result.countMention, isFalse);
        expect(chat.unreadMentions, 0);
        final unread = chat.channelFor('test')!.unread;
        expect(unread.mentionCount, 0);
        expect(unread.hasUnread, isFalse, reason: name);
      }
    });
  });

  group('Chat.receiveHistory mention mirror', () {
    test('mirrors others mention rows without counting; skips own', () {
      final chat = _chat();
      final history = [
        _live('m1', history: true),
        _live('m2', login: 'me', history: true),
      ];
      chat.receiveHistory(
        'test',
        history,
        rawHistory: history,
        maxMessages: 10,
        ownLogin: 'me',
      );
      expect(chat.mentions.items.map((m) => m.messageId), ['m1']);
      expect(chat.unreadMentions, 0);
      expect(chat.channelFor('test')!.unread.mentionCount, 0);
    });
  });

  group('evicted and deleted mentions drop the counts', () {
    TwitchMessage plain(String id) => TwitchMessage(
      login: 'bob',
      text: 'plain',
      messageId: id,
      channel: 'test',
    );

    void receive(Chat chat, TwitchMessage msg, {int maxMessages = 100}) {
      chat.receive(
        'test',
        msg,
        maxMessages: maxMessages,
        isSelected: false,
        ownLogin: null,
      );
    }

    Chat seeded(
      List<String> logins, {
      int maxMessages = 100,
      List<String> fillerIds = const [],
    }) {
      final chat = _chat();
      chat.ensure('test');
      var i = 0;
      for (final login in logins) {
        receive(chat, _live('m${i++}', login: login), maxMessages: maxMessages);
      }
      expect(chat.unreadMentions, logins.length);
      for (final id in fillerIds) {
        receive(chat, plain(id), maxMessages: maxMessages);
      }
      return chat;
    }

    test('every drop path removes counted mentions from both totals', () {
      final cases = <(String, Chat Function(), void Function(Chat), int)>[
        (
          'live trim',
          () => seeded(['alice'], maxMessages: 1),
          (chat) {
            // The trim keeps slack: the third row pushes the first two out.
            for (final id in ['m1', 'm2']) {
              receive(chat, plain(id), maxMessages: 1);
            }
          },
          0,
        ),
        (
          'truncate',
          () => seeded(['alice', 'alice']),
          (chat) => chat.truncateChannel('test', 1),
          1,
        ),
        (
          'delete',
          () => seeded(['alice', 'alice']),
          (chat) => expect(chat.markDeleted('test', 'm0'), isTrue),
          1,
        ),
        (
          'clear user',
          () => seeded(['alice', 'alice', 'bob']),
          (chat) => expect(chat.markUserDeleted('test', 'alice'), isTrue),
          1,
        ),
        (
          'clear channel',
          () => seeded(['alice', 'alice']),
          (chat) => chat.markAllDeleted('test'),
          0,
        ),
        (
          'system line',
          () => seeded(['alice'], maxMessages: 2, fillerIds: ['m1']),
          (chat) => chat.addSystemMessage('test', 'status', maxMessages: 2),
          0,
        ),
        (
          'redemption header',
          () =>
              seeded(['alice'], maxMessages: 3, fillerIds: ['m1', 'm2', 'm3']),
          (chat) {
            final header = TwitchMessage(
              login: 'x',
              text: 'header',
              messageId: 'h',
              channel: 'test',
              isSystem: true,
            );
            expect(
              chat.insertHeaderAbove('test', 'm2', header, maxMessages: 3),
              isTrue,
            );
          },
          0,
        ),
      ];
      for (final (label, seed, mutate, expected) in cases) {
        final chat = seed();
        mutate(chat);
        final unread = chat.channelFor('test')!.unread;
        expect(unread.mentionCount, expected, reason: label);
        expect(unread.hasMention, expected > 0, reason: label);
        expect(chat.unreadMentions, expected, reason: label);
      }

      final misses = seeded(['alice']);
      expect(misses.markDeleted('test', 'm0'), isTrue);
      expect(misses.markDeleted('test', 'm0'), isFalse);
      expect(misses.markDeleted('missing', 'm0'), isFalse);
    });
  });

  group('Chat mention trim accounting', () {
    TwitchMessage plain(String id) => TwitchMessage(
      login: 'alice',
      text: 'hi',
      messageId: id,
      channel: 'test',
    );

    test('an own highlighted row does not keep the mention alive', () {
      final chat = _chat();
      chat.ensure('test');
      const max = 3;
      for (final (id, login, type) in [
        ('mention', 'alice', HighlightType.username),
        ('filler', 'alice', null),
        ('own', 'me', HighlightType.custom),
        ('plain1', 'alice', null),
        ('plain2', 'alice', null),
      ]) {
        chat.receive(
          'test',
          type == null ? plain(id) : _live(id, login: login, type: type),
          maxMessages: max,
          isSelected: false,
          ownLogin: 'me',
        );
      }

      final channel = chat.channelFor('test')!;
      expect(
        channel.messages.items.any((m) => m.messageId == 'mention'),
        isFalse,
        reason: 'the counted mention aged out of the buffer',
      );
      expect(channel.unread.mentionCount, 0);
      expect(chat.unreadMentions, 0);
    });
  });
}
