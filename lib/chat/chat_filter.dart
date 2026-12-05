import '../models/twitch_message.dart';
import '../util/signal.dart';

/// What chat hides without deleting. Hidden rows stay in the buffer and the
/// archive, count for nothing (unread, mentions), and draw as nothing, so a
/// rule change shows them again. System rows always show.
class ChatFilter {
  bool Function(TwitchMessage msg) _rule = _none;
  int _version = 0;

  static bool _none(TwitchMessage _) => false;

  /// Each row's answer, the rule version, and the text it was taken under.
  /// Text rides along because keyword rewrites and moderation edits mutate
  /// rows in place without replacing the rule.
  final _answers = Expando<(int, String, bool)>();

  /// Fires after the rule or what it reads changes.
  final changed = ChatVoidSignal();

  set rule(bool Function(TwitchMessage msg) rule) {
    _rule = rule;
    invalidate();
  }

  bool hides(TwitchMessage msg) {
    if (msg.isSystem) return false;
    final answer = _answers[msg];
    if (answer != null && answer.$1 == _version && answer.$2 == msg.text) {
      return answer.$3;
    }
    final hidden = _rule(msg);
    _answers[msg] = (_version, msg.text, hidden);
    return hidden;
  }

  /// Drops remembered answers after something the rule reads changes.
  void invalidate() {
    _version++;
    changed.emit();
  }
}
