// One live row rebuilds the channel list once and leaves the root totals alone.
import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('one live message bumps the channel version once', () {
    final chat = Chat(now: () => DateTime.utc(2026, 1, 1));
    addTearDown(chat.dispose);
    final channel = chat.ensure('perf');

    var versionBumps = 0;
    var unreadBumps = 0;
    var mentionBumps = 0;
    channel.messages.version.addListener(() => versionBumps++);
    chat.unreadVersion.addListener(() => unreadBumps++);
    chat.mentionsBump.addListener(() => mentionBumps++);

    final msg = TwitchMessage(login: 'alice', text: 'hi', channel: 'perf', messageId: 'm1');
    chat.receive('perf', msg, maxMessages: 200, isSelected: true, ownLogin: 'me');

    expect(versionBumps, 1, reason: 'one live message bumps the channel list version exactly once');
    expect(unreadBumps, 0, reason: 'a selected channel turns no unread dot on, so the tab version stays put');
    expect(mentionBumps, 0, reason: 'a plain row carries no mention, so the bell version stays put');
    expect(channel.messages.length, 1, reason: 'the live row lands in the channel buffer');

    chat.receive('perf', msg, maxMessages: 200, isSelected: true, ownLogin: 'me');

    expect(versionBumps, 1, reason: 'a duplicate id dedups and costs no list rebuild');
  });
}
