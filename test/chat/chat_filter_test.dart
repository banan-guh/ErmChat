import 'package:ermchat/chat/chat_filter.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('hide answer refreshes after an in-place text edit', () {
    final filter = ChatFilter();
    filter.rule = (m) => m.text.contains('spoiler');
    final msg = TwitchMessage(
      login: 'alice',
      text: 'hello there',
      messageId: 'm1',
      channel: 'test',
    );
    expect(filter.hides(msg), isFalse);
    msg.text = 'a spoiler arrives';
    expect(
      filter.hides(msg),
      isTrue,
      reason:
          'keyword rewrites mutate rows in place without replacing the rule',
    );
  });
}
