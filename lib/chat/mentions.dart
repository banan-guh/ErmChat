import 'package:flutter/foundation.dart';

import '../models/twitch_message.dart';
import 'channel/messages.dart';

/// The @mentions pseudo buffer. Cross-channel mirroring stays in the caller;
/// this owns buffer laws only.
class Mentions {
  Mentions({required String channel, DateTime Function()? now})
    : messages = Messages(channel: channel, now: now);

  final Messages messages;

  ValueNotifier<int> get version => messages.version;

  bool get isEmpty => messages.isEmpty;

  List<TwitchMessage> get items => messages.items;

  void add(List<TwitchMessage> msgs, {required int maxMessages}) {
    messages.mergeMentions(msgs, maxMessages: maxMessages);
  }

  /// Removes every mirrored row matching [test]. Returns the number removed.
  int removeWhere(bool Function(TwitchMessage) test) =>
      messages.removeWhere(test);

  /// An in-place edit of a shared row: the channel buffer already bumped its
  /// own version and emitted its mutation, so the mirror drops its cached
  /// tile too. Skipped when [id] is not mirrored here.
  void touchRow(String? id) {
    if (id == null) {
      touchAll();
      return;
    }
    if (!messages.containsId(id)) return;
    messages.version.value++;
    messages.mutations.emit(id);
  }

  /// A mass in-place edit of shared rows: the mirror drops every cached tile.
  /// Skipped when the mirror is empty.
  void touchAll() {
    if (messages.isEmpty) return;
    messages.version.value++;
    messages.mutations.emitAll();
  }

  /// Drops tokens for emotes 7TV confirmed gone. See [Messages.dropEmotes].
  int dropEmotes(Set<String> ids) => messages.dropEmotes(ids);

  void clear() {
    if (messages.isEmpty) return;
    messages.removeWhere((_) => true);
  }

  void clearForAccountSwitch() => clear();

  void dispose() {
    messages.dispose();
  }
}
