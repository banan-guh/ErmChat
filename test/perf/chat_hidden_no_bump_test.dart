import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/models/highlight_state.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('hidden mention-tier row is kept but moves no aggregates', () {
    final at = DateTime(2026, 6, 1);
    final chat = Chat(now: () => at);
    addTearDown(chat.dispose);
    final channel = chat.ensure('perf');
    chat.filter.rule = (m) => m.login == 'blocked';

    var rowBumps = 0;
    var unreadBumps = 0;
    var mentionBumps = 0;
    channel.messages.version.addListener(() => rowBumps++);
    chat.unreadVersion.addListener(() => unreadBumps++);
    chat.mentionsBump.addListener(() => mentionBumps++);

    chat.receive(
      'perf',
      TwitchMessage(
        login: 'blocked',
        text: 'hey me, look here',
        messageId: 'h1',
        channel: 'perf',
        highlight: const HighlightState(types: {HighlightType.username}),
      ),
      maxMessages: 100,
      isSelected: false,
      ownLogin: 'me',
    );

    expect(channel.messages.length, 1, reason: 'hidden rows stay buffered so a rule change can show them again');
    expect(channel.messages.version.value, 1, reason: 'one insert costs exactly one row version bump');
    expect(rowBumps, 1, reason: 'hidden rows must not trigger a second row rebuild');
    expect(chat.unreadVersion.value, 0, reason: 'hidden rows never flip the unread dot');
    expect(unreadBumps, 0, reason: 'hidden rows must not rebuild the unread tabs');
    expect(chat.mentionsBump.value, 0, reason: 'hidden mentions never reach the bell total');
    expect(mentionBumps, 0, reason: 'hidden mentions must not refresh the bell badge');
    expect(channel.unread.hasUnread, isFalse, reason: 'hidden rows leave the channel dot off');

    chat.receive(
      'perf',
      TwitchMessage(login: 'alice', text: 'hello', messageId: 'v1', channel: 'perf'),
      maxMessages: 100,
      isSelected: false,
      ownLogin: 'me',
    );

    expect(chat.unreadVersion.value, 1, reason: 'the first visible row still flips the unread dot');
    expect(unreadBumps, 1, reason: 'the first visible row rebuilds the unread tabs once');
  });
}
