// Guards the unread dot's notifier: a channel that stays unselected flips the
// dot once, and later rows only move the version for real mention accounting.
import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/models/highlight_state.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:flutter_test/flutter_test.dart';

final _now = DateTime(2026, 1, 1, 12);

Chat _chat() {
  final chat = Chat(now: () => _now);
  addTearDown(chat.dispose);
  return chat;
}

TwitchMessage _row(String id, {HighlightState? highlight}) => TwitchMessage(
  login: 'alice',
  text: 'line $id',
  messageId: id,
  channel: 'perf',
  timestamp: _now,
  highlight: highlight,
);

void main() {
  test('plain rows flip the unread dot once', () {
    final chat = _chat();
    final channel = chat.ensure('perf');
    var versions = 0;
    chat.unreadVersion.addListener(() => versions++);

    for (var i = 0; i < 5; i++) {
      final result = chat.receive('perf', _row('p$i'), maxMessages: 200, isSelected: false, ownLogin: 'me');
      expect(result.inserted, isTrue, reason: 'distinct message p$i must insert');
    }

    expect(channel.unread.hasUnread, isTrue, reason: 'the first plain row turns the dot on');
    expect(versions, 1, reason: 'later plain rows keep the dot on and must not notify again');
    expect(chat.unreadMentions, 0, reason: 'plain rows carry no mention');

    chat.receive(
      'perf',
      _row('m0', highlight: const HighlightState(types: {HighlightType.username})),
      maxMessages: 200,
      isSelected: false,
      ownLogin: 'me',
    );

    expect(chat.unreadMentions, 1, reason: 'the mention is the first counted row');
    expect(chat.mentionsBump.value, 1, reason: 'one counted mention moves the bell once');
    expect(versions, 2, reason: 'the mention adds one version for its count, not one for the already-on dot');
  });

  test('five mention rows count once each without extra dot churn', () {
    final chat = _chat();
    final channel = chat.ensure('perf');
    var versions = 0;
    chat.unreadVersion.addListener(() => versions++);
    const mention = HighlightState(types: {HighlightType.username});

    for (var i = 0; i < 5; i++) {
      chat.receive('perf', _row('m$i', highlight: mention), maxMessages: 200, isSelected: false, ownLogin: 'me');
    }

    expect(channel.unread.hasUnread, isTrue, reason: 'mention rows also turn the dot on');
    expect(channel.unread.mentionCount, 5, reason: 'each unselected mention from another user counts');
    expect(chat.unreadMentions, 5, reason: 'the root total follows the channel count');
    expect(chat.mentionsBump.value, 5, reason: 'each counted mention moves the bell once');
    expect(
      versions,
      5,
      reason: 'the first mention owns the dot flip, so five rows move the version exactly five times',
    );
  });
}
