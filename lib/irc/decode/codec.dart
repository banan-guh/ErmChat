import '../../color_utils.dart';
import '../../models/twitch_badge.dart';
import '../../models/twitch_message.dart';
import '../message.dart';

final _replyPrefixRe = RegExp(r'^\s*@\S+\s+');

// One `gifs` tag entry. A regex scan, not a comma split: URLs may hold commas.
final _gifEntryRe = RegExp(r'(\d+)-(\d+)\|([^|]+)\|(.+?)(?=,\d+-\d+\||$)');

/// Parses IRC `emotes` tag into [EmotePosition]s. Positions are relative to
/// [originalText]; [prefixLen] adjusts for reply prefix. [cpToUtf16] is an
/// optional precomputed table for the base text, shared with the gif parser.
List<EmotePosition>? parseIrcEmotePositions(
  String? emotesTag, {
  required String originalText,
  required String strippedText,
  int prefixLen = 0,
  List<int>? cpToUtf16,
}) {
  if (emotesTag == null || emotesTag.isEmpty) return null;
  // ACTION wrapper: Twitch sends emote positions relative to the message
  // body (after "\x01ACTION "), so use the body as the position base.
  final baseText = _actionBody(originalText);
  final raw = <({String id, int startCp, int endCp})>[];
  for (final emoteEntry in emotesTag.split('/')) {
    final colonIdx = emoteEntry.indexOf(':');
    if (colonIdx == -1) continue;
    final emoteId = emoteEntry.substring(0, colonIdx);
    final positionsStr = emoteEntry.substring(colonIdx + 1);
    for (final posStr in positionsStr.split(',')) {
      final dashIdx = posStr.indexOf('-');
      if (dashIdx == -1) continue;
      final start = int.tryParse(posStr.substring(0, dashIdx));
      final end = int.tryParse(posStr.substring(dashIdx + 1));
      if (start == null || end == null) continue;
      raw.add((id: emoteId, startCp: start, endCp: end + 1));
    }
  }
  if (raw.isEmpty) return null;
  final conv = cpToUtf16 ?? _cpToUtf16Table(baseText);
  int lookup(int cp) =>
      conv.isEmpty ? (cp >= 0 && cp <= baseText.length ? cp : -1) : (cp >= 0 && cp < conv.length ? conv[cp] : -1);
  final positions = <EmotePosition>[];
  for (final entry in raw) {
    final utf16Start = lookup(entry.startCp);
    final utf16End = lookup(entry.endCp);
    if (utf16Start < 0 || utf16End < utf16Start || utf16End > baseText.length) {
      continue;
    }
    final emoteCode = baseText.substring(utf16Start, utf16End);
    final adjStart = utf16Start - prefixLen;
    final adjEnd = utf16End - prefixLen;
    if (adjStart < 0 || adjEnd > strippedText.length) continue;
    positions.add(EmotePosition(emoteId: entry.id, startIndex: adjStart, endIndex: adjEnd, emoteCode: emoteCode));
  }
  if (positions.length > 1) {
    positions.sort((a, b) => a.startIndex.compareTo(b.startIndex));
  }
  return positions.isEmpty ? null : positions;
}

/// Parses IRC `gifs` tag into [GifAttachment]s. Format per entry:
/// `<start>-<end>|<gifId>|<url>`, entries comma-separated. Positions are
/// relative to [originalText]; [prefixLen] adjusts for reply prefix.
/// URLs are used verbatim and never modified. [cpToUtf16] is an optional
/// precomputed table for the base text, shared with the emote parser.
List<GifAttachment>? parseIrcGifPositions(
  String? gifsTag, {
  required String originalText,
  required String strippedText,
  int prefixLen = 0,
  List<int>? cpToUtf16,
}) {
  if (gifsTag == null || gifsTag.isEmpty) return null;
  // Matches stream lazily: no intermediate list, no codepoint table, and
  // no output list until the first syntactically valid entry lands.
  String? baseText;
  List<int>? conv;
  int lookup(int cp) {
    final text = baseText ??= _actionBody(originalText);
    final table = conv ??= cpToUtf16 ?? _cpToUtf16Table(text);
    if (table.isEmpty) return (cp >= 0 && cp <= text.length) ? cp : -1;
    return (cp >= 0 && cp < table.length) ? table[cp] : -1;
  }

  List<GifAttachment>? attachments;
  for (final m in _gifEntryRe.allMatches(gifsTag)) {
    final gifId = m.group(3)!;
    final url = m.group(4)!;
    if (gifId.isEmpty || url.isEmpty || !url.startsWith('https://')) {
      continue;
    }
    final start = int.tryParse(m.group(1)!);
    final end = int.tryParse(m.group(2)!);
    if (start == null || end == null) continue;
    final utf16Start = lookup(start);
    final utf16End = lookup(end + 1);
    if (utf16Start < 0 || utf16End < utf16Start || utf16End > baseText!.length) {
      continue;
    }
    final adjStart = utf16Start - prefixLen;
    final adjEnd = utf16End - prefixLen;
    if (adjStart < 0 || adjEnd > strippedText.length) continue;
    (attachments ??= <GifAttachment>[]).add(
      GifAttachment(gifId: gifId, url: url, startIndex: adjStart, endIndex: adjEnd),
    );
  }
  if (attachments == null) return null;
  if (attachments.length > 1) {
    attachments.sort((a, b) => a.startIndex.compareTo(b.startIndex));
  }
  return attachments;
}

/// ACTION body when [text] is `\x01ACTION ...\x01`, else [text] unchanged.
String _actionBody(String text) => text.startsWith('\x01ACTION ') && text.endsWith('\x01') ? text.substring(8) : text;

/// One-pass table of UTF-16 indices by codepoint offset. Index `cp` holds
/// the UTF-16 index after `cp` code points, so `table[0] == 0` and lookups
/// past the end are out of bounds. Empty when [text] holds no surrogate, where
/// both indices are equal: most emote messages then skip the allocation.
List<int> _cpToUtf16Table(String text) {
  var hasSurrogate = false;
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit >= 0xD800 && unit <= 0xDBFF) {
      hasSurrogate = true;
      break;
    }
  }
  if (!hasSurrogate) return const <int>[];
  final table = <int>[0];
  var i = 0;
  while (i < text.length) {
    final unit = text.codeUnitAt(i);
    i++;
    // High surrogate: this supplementary character occupies two UTF-16 units.
    if (unit >= 0xD800 && unit <= 0xDBFF && i < text.length) i++;
    table.add(i);
  }
  return table;
}

/// Parses the IRC `badges` tag into [MessageBadge]s. [infoTag] is the
/// `badge-info` tag, whose subscriber entry carries the month count.
List<MessageBadge>? parseIrcBadges(String? badgesTag, {String? infoTag}) {
  if (badgesTag == null || badgesTag.isEmpty) return null;
  final info = <String, int>{};
  if (infoTag != null && infoTag.isNotEmpty) {
    for (final entry in infoTag.split(',')) {
      final slashIdx = entry.indexOf('/');
      if (slashIdx == -1) continue;
      final months = int.tryParse(entry.substring(slashIdx + 1));
      if (months != null) info[entry.substring(0, slashIdx)] = months;
    }
  }
  final badges = <MessageBadge>[];
  for (final entry in badgesTag.split(',')) {
    final slashIdx = entry.indexOf('/');
    if (slashIdx == -1) continue;
    final setId = BadgeStringIntern.internSet(entry.substring(0, slashIdx));
    final versionId = BadgeStringIntern.internVersion(entry.substring(slashIdx + 1));
    if (setId.isNotEmpty && versionId.isNotEmpty) {
      badges.add(MessageBadge(setId: setId, versionId: versionId, months: info[setId]));
    }
  }
  return badges.isEmpty ? null : badges;
}

/// Parses an IRC PRIVMSG into a [TwitchMessage]. Defaults fill in for own
/// echoes; timestamp/isHistory override for history.
TwitchMessage parseIrcChatMessage(
  IrcMessage ircMsg, {
  required String? channel,
  String? defaultLogin,
  String? defaultDisplayName,
  String? defaultUserId,
  DateTime? timestamp,
  bool isHistory = false,
}) {
  final tags = ircMsg.tags;
  final displayName = tags['display-name']?.trim() ?? defaultDisplayName ?? '';
  final ircPrefLogin = ircMsg.prefix != null && ircMsg.prefix!.contains('!')
      ? ircMsg.prefix!.substring(0, ircMsg.prefix!.indexOf('!'))
      : null;
  final user = TwitchMessage.resolveUser(
    login: ircPrefLogin ?? defaultLogin ?? displayName,
    displayName: displayName.isNotEmpty ? displayName : null,
  );

  final messageId = tags['id'] ?? tags['message-id'];
  // Text is in trailing; no-colon messages use param[1].
  final text = ircMsg.trailing ?? (ircMsg.params.length > 1 ? ircMsg.params[1] : '');
  final ircReplyParentId = tags['reply-parent-msg-id'];
  final ircReplyThreadRootId = tags['reply-thread-parent-msg-id'] ?? ircReplyParentId;

  // IRC ACTION messages (/me) are wrapped in \x01ACTION ... \x01.
  var isAction = false;
  String strippedText = text;
  var prefixLen = 0;
  if (strippedText.startsWith('\x01ACTION ') && strippedText.endsWith('\x01')) {
    isAction = true;
    strippedText = strippedText.substring(8, strippedText.length - 1);
    // Emote positions are relative to the ACTION body, not the wrapper.
  }

  // Strip "@username " prefix from reply echoes; adjust emote positions by
  // prefixLen.
  if (ircReplyParentId != null) {
    final prefixMatch = _replyPrefixRe.firstMatch(strippedText);
    if (prefixMatch != null) {
      prefixLen += prefixMatch.end;
      strippedText = strippedText.substring(prefixMatch.end);
    }
  }
  final ircReplyUser = tags['reply-parent-display-name'];
  final ircReplyText = tags['reply-parent-msg-body'];

  final tsMs = tags['tmi-sent-ts'];
  final effectiveTimestamp =
      timestamp ??
      (tsMs != null
          ? DateTime.fromMillisecondsSinceEpoch(
              int.tryParse(tsMs) ?? DateTime.now().toUtc().millisecondsSinceEpoch,
              isUtc: true,
            )
          : DateTime.now().toUtc());

  final userId = tags['user-id'] ?? defaultUserId;
  final color = tags['color'] != null && tags['color']!.isNotEmpty ? tags['color']! : pickColor(user.login);

  // source-room-id names the origin channel in a shared chat session, even
  // when it is the room being read. Only a different id is a mirrored
  // (foreign) message.
  final sourceRoomId = tags['source-room-id'];
  final sharedChatChannelId = (sourceRoomId != null && sourceRoomId.isNotEmpty) ? sourceRoomId : null;
  final sourceBroadcasterId = sharedChatChannelId != null && sharedChatChannelId != tags['room-id']
      ? sharedChatChannelId
      : null;
  // source-id: stable across mirrored copies; `id` is room-local.
  final sourceMessageId = tags['source-id'];

  // Bits tag highlights like sub notices.
  final bitsAmount = int.tryParse(tags['bits'] ?? '');

  // Tags for ping evaluation: msg-id, custom-reward-id,
  // pinned-chat-paid-amount.
  final msgId = tags['msg-id'];
  final customRewardId = tags['custom-reward-id'];
  final pinnedPaidAmount = tags['pinned-chat-paid-amount'];
  // Twitch adds an empty `custom-reward-id` when it releases an AutoMod-held
  // message. Only live lines are trusted; history restores the mark from the
  // archive instead of guessing from tags.
  final automodApproved = !isHistory && customRewardId == '';

  // Emote and gif positions share one codepoint table for the same base text.
  final emotesTag = tags['emotes'];
  final gifsTag = tags['gifs'];
  final hasPositions = (emotesTag != null && emotesTag.isNotEmpty) || (gifsTag != null && gifsTag.isNotEmpty);
  final cpToUtf16 = hasPositions ? _cpToUtf16Table(_actionBody(text)) : null;

  return TwitchMessage(
    login: user.login,
    displayName: user.displayName,
    text: strippedText,
    channel: channel,
    messageId: messageId,
    timestamp: effectiveTimestamp,
    userId: userId,
    color: color,
    isAction: isAction,
    replyToParentId: ircReplyParentId,
    replyToUser: ircReplyUser,
    replyToText: ircReplyText,
    replyThreadRootId: ircReplyThreadRootId,
    emotePositions: parseIrcEmotePositions(
      emotesTag,
      originalText: text,
      strippedText: strippedText,
      prefixLen: prefixLen,
      cpToUtf16: cpToUtf16,
    ),
    gifAttachments: parseIrcGifPositions(
      gifsTag,
      originalText: text,
      strippedText: strippedText,
      prefixLen: prefixLen,
      cpToUtf16: cpToUtf16,
    ),
    badges: parseIrcBadges(tags['badges'], infoTag: tags['badge-info']),
    sourceBroadcasterId: sourceBroadcasterId,
    sharedChatChannelId: sharedChatChannelId,
    sourceMessageId: (sourceBroadcasterId != null && sourceMessageId != null && sourceMessageId.isNotEmpty)
        ? sourceMessageId
        : null,
    isFirstMessage: tags['first-msg'] == '1',
    msgId: msgId,
    automodApproved: automodApproved,
    customRewardId: customRewardId,
    pinnedPaidAmount: pinnedPaidAmount,
    bitsAmount: bitsAmount,
    systemAccent: bitsAmount != null ? announcementColors['PRIMARY'] : null,
    isHistory: isHistory,
  );
}
