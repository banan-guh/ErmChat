import 'dart:ui' show Color;

import '../emotes/emote.dart';
import 'highlight_state.dart';
import 'twitch_badge.dart';

class EmotePosition {
  final String emoteId;
  final int startIndex;
  final int endIndex;
  final String emoteCode;

  const EmotePosition({
    required this.emoteId,
    required this.startIndex,
    required this.endIndex,
    required this.emoteCode,
  });

  Map<String, dynamic> toJson() => {
    'emoteId': emoteId,
    'startIndex': startIndex,
    'endIndex': endIndex,
    'emoteCode': emoteCode,
  };

  factory EmotePosition.fromJson(Map<String, dynamic> json) => EmotePosition(
    emoteId: json['emoteId'] as String? ?? '',
    startIndex: (json['startIndex'] as num?)?.toInt() ?? 0,
    endIndex: (json['endIndex'] as num?)?.toInt() ?? 0,
    emoteCode: json['emoteCode'] as String? ?? '',
  );
}

class GifAttachment {
  final String gifId;
  final String url;
  final int startIndex;
  final int endIndex;

  const GifAttachment({required this.gifId, required this.url, required this.startIndex, required this.endIndex});

  Map<String, dynamic> toJson() => {'gifId': gifId, 'url': url, 'startIndex': startIndex, 'endIndex': endIndex};

  factory GifAttachment.fromJson(Map<String, dynamic> json) => GifAttachment(
    gifId: json['gifId'] as String? ?? '',
    url: json['url'] as String? ?? '',
    startIndex: (json['startIndex'] as num?)?.toInt() ?? 0,
    endIndex: (json['endIndex'] as num?)?.toInt() ?? 0,
  );
}

class TwitchMessage {
  final DateTime timestamp;
  final String login;
  final String displayName;
  String text;
  String? color;
  final bool isSystem;
  final Color? systemAccent;
  final bool isAction;

  /// True for CLEARCHAT ban/timeout messages, so history sweep distinguishes them from announcements.
  final bool isBanNotice;
  String? messageId;
  final String? channel;
  bool deleted;

  /// When moderation deleted this row, so a VOD replay fades it on time.
  DateTime? deletedAt;
  final bool isHistory;

  /// Backfilled from history after a reconnect gap. Persisted with the row and
  /// skipped by TTS.
  bool isBackfill;
  String? replyToParentId;
  final String? replyToUser;
  final String? replyToText;
  String? replyThreadRootId;

  /// Set by the ping engine when rules matched; null = unhighlighted.
  HighlightState? highlight;

  bool get isHighlighted => highlight != null;

  String? userId;
  final bool isFirstMessage;

  /// PRIVMSG `msg-id` tag (e.g. `highlighted-message`); null on most messages.
  final String? msgId;

  /// Twitch's "Gigantify an Emote" channel points reward message.
  bool get isGigantifiedEmote => msgId == 'gigantified-emote-message';

  /// Whether Twitch released this message from the AutoMod queue. Set only
  /// while parsing a live line, from the empty `custom-reward-id` tag Twitch
  /// adds on release. Archived rows restore this field instead of re-deriving
  /// it, so history never guesses.
  final bool automodApproved;

  bool get isAutomodApproved => automodApproved;

  /// True for an AutoMod-held message shown inline while a mod reviews it.
  /// Held rows are live-only: they are not archived, counted, or searched.
  bool isHeld = false;

  /// AutoMod category for [isHeld]; null on every other row.
  String? heldCategory;

  /// Channel point redemption id (`custom-reward-id`), if any.
  final String? customRewardId;

  /// Reward image for PubSub redemption header rows. Null on every other row.
  final String? redemptionImageUrl;

  /// Channel points cost on redemption header rows, drawn after a points icon.
  final int? redemptionPoints;

  /// `pinned-chat-paid-amount` value on elevated (Hype Chat) messages.
  final String? pinnedPaidAmount;

  /// Bits cheered (PRIVMSG bits tag), or null for non-cheers.
  final int? bitsAmount;
  final List<EmotePosition>? emotePositions;

  /// Emote tokens parsed once at ingest and frozen: the row keeps the emote
  /// state it arrived with. Only a [emotesPartial] row gains emotes later.
  /// Null until first parse; restored threads re-parse once on first render.
  /// Not persisted.
  List<EmoteToken>? emoteTokens;

  /// True when [emoteTokens] were baked before the global and channel
  /// catalogs both landed, so later full commits may add the emotes it
  /// missed. Not persisted.
  bool emotesPartial = false;

  /// True when [emoteTokens] came from the archive's set history, so a live
  /// catalog change never restamps them: history keeps the emote of its time.
  /// Not persisted.
  bool emotesFromArchive = false;
  final List<GifAttachment>? gifAttachments;

  /// The text, Twitch emote positions and gifs as sent, when keyword rules
  /// rewrote them. The archive keeps these, so a rule never edits history.
  ({String text, List<EmotePosition>? positions, List<GifAttachment>? gifs})? sent;
  final List<MessageBadge>? badges;
  final String? sourceBroadcasterId;

  /// Origin channel id of a shared-chat message, including one from the room
  /// being read. Null outside a shared-chat session.
  final String? sharedChatChannelId;

  /// Source-channel message id (source-id tag). Stable across mirrored copies, unlike [messageId].
  final String? sourceMessageId;
  late final String formattedUsername = _joinName(login, displayName);

  /// The display name alone when it differs from the login only by case.
  /// ASCII names compare in place, so the common row spends no lowercased
  /// string copies; other names fall back to the exact case-fold comparison.
  static String _joinName(String login, String displayName) {
    if (login.length == displayName.length) {
      var i = 0;
      for (; i < login.length; i++) {
        final a = login.codeUnitAt(i);
        final b = displayName.codeUnitAt(i);
        if (a > 0x7F || b > 0x7F) break;
        final fa = a >= 0x41 && a <= 0x5A ? a + 0x20 : a;
        final fb = b >= 0x41 && b <= 0x5A ? b + 0x20 : b;
        if (fa != fb) break;
      }
      if (i == login.length) return displayName;
    }
    return login.toLowerCase() == displayName.toLowerCase() ? displayName : '$login($displayName)';
  }

  static ({String login, String displayName}) resolveUser({required String login, String? displayName}) {
    final lowerLogin = _lowerLogin(login);
    final display = (displayName != null && displayName.isNotEmpty) ? displayName : lowerLogin;
    return (login: lowerLogin, displayName: display);
  }

  /// Lowercases ASCII-only logins in place: IRC logins already arrive lower,
  /// so the common row spends no string copy. Any uppercase or non-ASCII
  /// unit falls back to the exact case fold.
  static String _lowerLogin(String login) {
    for (var i = 0; i < login.length; i++) {
      final c = login.codeUnitAt(i);
      if ((c >= 0x41 && c <= 0x5A) || c > 0x7F) return login.toLowerCase();
    }
    return login;
  }

  TwitchMessage({
    required this.login,
    required this.text,
    String? displayName,
    this.color,
    DateTime? timestamp,
    this.isSystem = false,
    this.systemAccent,
    this.isAction = false,
    this.isBanNotice = false,
    this.messageId,
    this.channel,
    this.deleted = false,
    this.deletedAt,
    this.isHistory = false,
    this.isBackfill = false,
    this.replyToParentId,
    this.replyToUser,
    this.replyToText,
    this.replyThreadRootId,
    this.highlight,
    this.isFirstMessage = false,
    this.msgId,
    this.automodApproved = false,
    this.customRewardId,
    this.redemptionImageUrl,
    this.redemptionPoints,
    this.pinnedPaidAmount,
    this.bitsAmount,
    this.userId,
    this.emotePositions,
    this.gifAttachments,
    this.badges,
    this.sourceBroadcasterId,
    this.sharedChatChannelId,
    this.sourceMessageId,
  }) : timestamp = timestamp ?? DateTime.now(),
       displayName = displayName ?? login;

  // Full-log persistence for saved threads. Highlight and emote tokens are
  // session state: highlights re-evaluate on load, tokens re-parse once on
  // first render, spans rebuild from the tokens.
  Map<String, dynamic> toJson() => {
    'login': login,
    'displayName': displayName,
    'text': text,
    'color': color,
    'timestamp': timestamp.toUtc().toIso8601String(),
    'isSystem': isSystem,
    'systemAccent': systemAccent?.toARGB32(),
    'isAction': isAction,
    'isBanNotice': isBanNotice,
    'messageId': messageId,
    'channel': channel,
    'deleted': deleted,
    if (deletedAt != null) 'deletedAt': deletedAt!.toUtc().toIso8601String(),
    'isHistory': isHistory,
    'isBackfill': isBackfill,
    'replyToParentId': replyToParentId,
    'replyToUser': replyToUser,
    'replyToText': replyToText,
    'replyThreadRootId': replyThreadRootId,
    'userId': userId,
    'isFirstMessage': isFirstMessage,
    'msgId': msgId,
    'automodApproved': automodApproved,
    'customRewardId': customRewardId,
    'redemptionImageUrl': redemptionImageUrl,
    'redemptionPoints': redemptionPoints,
    'pinnedPaidAmount': pinnedPaidAmount,
    'bitsAmount': bitsAmount,
    'emotePositions': emotePositions?.map((e) => e.toJson()).toList(),
    'gifAttachments': gifAttachments?.map((g) => g.toJson()).toList(),
    'badges': badges
        ?.map(
          (b) => {
            'setId': b.setId,
            'versionId': b.versionId,
            if (b.months != null) 'months': b.months,
            if (b.drawn != null) 'drawn': b.drawn!.toJson(),
          },
        )
        .toList(),
    'sourceBroadcasterId': sourceBroadcasterId,
    'sharedChatChannelId': sharedChatChannelId,
    'sourceMessageId': sourceMessageId,
  };

  factory TwitchMessage.fromJson(Map<String, dynamic> json) => TwitchMessage(
    login: json['login'] as String? ?? '',
    displayName: json['displayName'] as String?,
    text: json['text'] as String? ?? '',
    color: json['color'] as String?,
    timestamp: DateTime.tryParse(json['timestamp'] as String? ?? '')?.toLocal(),
    isSystem: json['isSystem'] as bool? ?? false,
    systemAccent: (json['systemAccent'] as num?) != null ? Color((json['systemAccent'] as num).toInt()) : null,
    isAction: json['isAction'] as bool? ?? false,
    isBanNotice: json['isBanNotice'] as bool? ?? false,
    messageId: json['messageId'] as String?,
    channel: json['channel'] as String?,
    deleted: json['deleted'] as bool? ?? false,
    deletedAt: DateTime.tryParse(json['deletedAt'] as String? ?? '')?.toLocal(),
    isHistory: json['isHistory'] as bool? ?? false,
    isBackfill: json['isBackfill'] as bool? ?? false,
    replyToParentId: json['replyToParentId'] as String?,
    replyToUser: json['replyToUser'] as String?,
    replyToText: json['replyToText'] as String?,
    replyThreadRootId: json['replyThreadRootId'] as String?,
    userId: json['userId'] as String?,
    isFirstMessage: json['isFirstMessage'] as bool? ?? false,
    msgId: json['msgId'] as String?,
    automodApproved: json['automodApproved'] as bool? ?? false,
    customRewardId: json['customRewardId'] as String?,
    redemptionImageUrl: json['redemptionImageUrl'] as String?,
    redemptionPoints: (json['redemptionPoints'] as num?)?.toInt(),
    pinnedPaidAmount: json['pinnedPaidAmount'] as String?,
    bitsAmount: (json['bitsAmount'] as num?)?.toInt(),
    emotePositions: (json['emotePositions'] as List?)
        ?.whereType<Map>()
        .map((e) => EmotePosition.fromJson(Map<String, dynamic>.from(e)))
        .toList(),
    gifAttachments: (json['gifAttachments'] as List?)
        ?.whereType<Map>()
        .map((e) => GifAttachment.fromJson(Map<String, dynamic>.from(e)))
        .toList(),
    badges: (json['badges'] as List?)
        ?.whereType<Map>()
        .map(
          (e) => MessageBadge(
            setId: BadgeStringIntern.internSet(e['setId'] as String? ?? ''),
            versionId: BadgeStringIntern.internVersion(e['versionId'] as String? ?? ''),
            months: (e['months'] as num?)?.toInt(),
            drawn: e['drawn'] is Map ? BadgeVersion.fromJson(Map<String, dynamic>.from(e['drawn'] as Map)) : null,
          ),
        )
        .toList(),
    sourceBroadcasterId: json['sourceBroadcasterId'] as String?,
    sharedChatChannelId: json['sharedChatChannelId'] as String?,
    sourceMessageId: json['sourceMessageId'] as String?,
  );
}
