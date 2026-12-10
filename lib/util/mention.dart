import '../models/twitch_message.dart';

final _wordSplitRe = RegExp(r'[\s,;:.!?()\[\]{}<>"/\\|#$%^&*+=~`]+');

/// Whole-word match of [name] in [text], optionally @-prefixed. Callers that
/// try several names on one message pass the lowered [lowerText] to reuse
/// it; callers with an already lowered name pass [lowerName] to skip it.
bool wordMatches(String text, String name, {String? lowerText, String? lowerName}) {
  if (name.isEmpty) return false;
  final lower = lowerName ?? name.toLowerCase();
  final atLower = '@$lower';
  lowerText ??= text.toLowerCase();
  if (!lowerText.contains(lower)) return false;
  for (final w in lowerText.split(_wordSplitRe)) {
    if (w == atLower || w == lower) return true;
  }
  return false;
}

/// [name] in the mention format pref ('@name', '@name,', 'name', 'name,')
/// with the trailing space an input insert wants.
String formatMention(String format, String name) => switch (format) {
  'name' => '$name ',
  'name,' => '$name, ',
  '@name,' => '@$name, ',
  _ => '@$name ',
};

/// How chat addresses [msg]'s sender: the display name when it is just the
/// login recased, else the login (localized display names do not ping).
String mentionName(TwitchMessage msg) =>
    msg.displayName.toLowerCase() == msg.login.toLowerCase() ? msg.displayName : msg.login;
