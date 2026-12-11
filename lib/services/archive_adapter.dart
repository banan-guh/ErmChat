import 'dart:convert';

import '../archive/archive_row.dart';
import '../archive/archive_users.dart';
import '../color_utils.dart';
import '../models/twitch_badge.dart';
import '../emotes/emote.dart';
import '../models/twitch_message.dart';
import 'emote_store.dart';
import 'set_history.dart';

/// Maps [TwitchMessage] to the codec's [ArchiveRow] and back. The codec cannot
/// import models, so this lives in the pipeline layer. Identity and look go
/// through the channel's interned [UserTables].
///
/// Fields without a codec column ride in `extraTags` under `x-` keys:
/// reply body, system accent, redemption image and points, and gifs.
/// Third-party emotes are drawn on read from the channel's emote sets at
/// the row's time ([ChannelSets]). Only what those cannot tell is stored:
/// the sender's personal 7TV emotes, and every emote of a shared-chat row,
/// whose sets belong to another channel. Each stored emote's definition is
/// kept once per channel (`emote_defs`). Highlights are session state.
class ArchiveAdapter {
  ArchiveAdapter(this.users);

  final UserTables users;
  final Map<int, ({Who who, Look look, String login, String displayName})> _resolved = {};
  final Map<String, List<MessageBadge>> _badgeCache = {};
  final Map<String, List<(String, String, String)>> _badgeParts = {};

  static const _replyBody = ArchiveRow.replyBodyTag;
  static const _accent = 'x-accent';
  static const _redeemImage = 'x-redeem-image';
  static const _redeemPoints = 'x-redeem-points';
  static const _gifs = 'x-gifs';
  static const _sharedChannel = 'x-shared-channel';
  static const _automod = 'x-automod';

  // Stands in for a user a damaged row points past.
  static final _unknown = Who(userId: '', login: '');

  /// The emotes of [m] the sets cannot tell (see [ArchiveAdapter]), or null
  /// when there are none to store yet. A shared-chat row stores all its
  /// third-party emotes once they are final.
  static List<EmoteToken>? storedTokens(TwitchMessage m) {
    final tokens = m.emoteTokens;
    if (m.isSystem || tokens == null) return null;
    final shared = m.sourceBroadcasterId != null;
    if (shared && m.emotesPartial) return null;
    return [
      for (final t in tokens)
        if (t.emote case final e? when e.type != EmoteType.twitch && (shared || e.scope == EmoteScope.personal)) t,
    ];
  }

  ArchiveRow toRow(TwitchMessage m) {
    final who = users.internWho(
      Who(userId: m.userId ?? '', login: m.login, displayName: m.displayName == m.login ? null : m.displayName),
    );
    final look = users.internLook(
      Look(
        color: m.color,
        badges: [for (final b in m.badges ?? const <MessageBadge>[]) '${b.setId}/${b.versionId}'].join(','),
      ),
    );
    final sent = m.sent;
    final gifs = sent == null ? m.gifAttachments : sent.gifs;
    final accent = m.systemAccent;
    final replyBody = m.replyToText;
    final tokens = storedTokens(m);
    return ArchiveRow(
      timestampMs: m.timestamp.millisecondsSinceEpoch,
      text: sent?.text ?? m.text,
      user: users.internState(who, look),
      isSystem: m.isSystem,
      isAction: m.isAction,
      isBanNotice: m.isBanNotice,
      deleted: m.deleted,
      isFirstMessage: m.isFirstMessage,
      isBackfill: m.isBackfill,
      isHistory: m.isHistory,
      messageId: m.messageId,
      replyParentId: m.replyToParentId,
      threadRootId: m.replyThreadRootId,
      replyToUser: m.replyToUser,
      msgId: m.msgId,
      customRewardId: m.customRewardId,
      bitsAmount: m.bitsAmount,
      pinnedPaidAmount: m.pinnedPaidAmount,
      sourceBroadcasterId: m.sourceBroadcasterId,
      sourceMessageId: m.sourceMessageId,
      emotes: [
        for (final e in (sent == null ? m.emotePositions : sent.positions) ?? const <EmotePosition>[])
          ArchiveEmote(e.emoteId, e.startIndex, e.endIndex),
      ],
      tokensStored: tokens != null && m.sourceBroadcasterId != null,
      tokens: [
        for (final t in tokens ?? const <EmoteToken>[]) ArchiveToken(SetHistory.emoteKey(t.emote!), t.start, t.end),
      ],
      extraTags: [
        if (replyBody != null) (_replyBody, replyBody),
        if (accent != null) (_accent, '${accent.toARGB32()}'),
        if (m.redemptionImageUrl != null) (_redeemImage, m.redemptionImageUrl!),
        if (m.redemptionPoints != null) (_redeemPoints, '${m.redemptionPoints}'),
        if (gifs != null && gifs.isNotEmpty) (_gifs, jsonEncode([for (final g in gifs) g.toJson()])),
        // A foreign message already stores its origin; this keeps the origin
        // of a shared-chat message from the room being read.
        if (m.sharedChatChannelId != null && m.sourceBroadcasterId == null) (_sharedChannel, m.sharedChatChannelId!),
        if (m.automodApproved) (_automod, '1'),
      ],
    );
  }

  /// Rebuilds a message for [channel]. [asHistory] marks restored rows so
  /// they never count unread, mentions, or TTS. [defs] holds the stored
  /// emote definitions by key, and [sets] the channel's emote and badge
  /// sets; without either the row parses against today's sets on render.
  /// [rewrite] applies today's keyword rules to the text as sent.
  TwitchMessage fromRow(
    ArchiveRow r,
    String channel, {
    bool asHistory = false,
    Map<String, Emote> defs = const {},
    ChannelSets? sets,
    void Function(TwitchMessage msg)? rewrite,
  }) {
    final u = _resolved.putIfAbsent(r.user, () {
      final state = users.states[r.user];
      final who = users.whos[state?.who] ?? _unknown;
      final look = users.looks[state?.look] ?? const Look();
      final login = who.login;
      return (who: who, look: look, login: login, displayName: who.displayName ?? login);
    });
    final look = u.look;
    final who = u.who;
    // Most rows carry no extra tags, so scan the list once into locals
    // instead of indexing a map: no map alloc and no hashing per tag.
    String? replyBody;
    String? gifsJson;
    String? accentStr;
    String? redeemImage;
    String? pointsStr;
    String? sharedChannel;
    var automod = false;
    for (final (key, value) in r.extraTags) {
      switch (key) {
        case _replyBody:
          replyBody = value;
        case _gifs:
          gifsJson = value;
        case _accent:
          accentStr = value;
        case _redeemImage:
          redeemImage = value;
        case _redeemPoints:
          pointsStr = value;
        case _sharedChannel:
          sharedChannel = value;
        case _automod:
          automod = true;
      }
    }
    final accent = accentStr == null ? null : int.tryParse(accentStr);
    final positions = r.emotes.isEmpty ? null : _positions(r);
    final m = TwitchMessage(
      login: u.login,
      displayName: u.displayName,
      userId: who.userId.isEmpty ? null : who.userId,
      text: r.text,
      color: look.color,
      timestamp: DateTime.fromMillisecondsSinceEpoch(r.timestampMs, isUtc: true),
      isSystem: r.isSystem,
      systemAccent: accent == null ? null : Color(accent),
      isAction: r.isAction,
      isBanNotice: r.isBanNotice,
      messageId: r.messageId,
      channel: channel,
      deleted: r.deleted,
      isHistory: asHistory || r.isHistory,
      isBackfill: r.isBackfill,
      replyToParentId: r.replyParentId,
      replyToUser: r.replyToUser,
      replyToText: replyBody,
      replyThreadRootId: r.threadRootId,
      isFirstMessage: r.isFirstMessage,
      msgId: r.msgId,
      automodApproved: automod,
      customRewardId: r.customRewardId,
      redemptionImageUrl: redeemImage,
      redemptionPoints: pointsStr == null ? null : int.tryParse(pointsStr),
      pinnedPaidAmount: r.pinnedPaidAmount,
      bitsAmount: r.bitsAmount,
      emotePositions: positions,
      gifAttachments: gifsJson == null
          ? null
          : [for (final g in jsonDecode(gifsJson) as List) GifAttachment.fromJson(g as Map<String, dynamic>)],
      badges: look.badges.isEmpty ? null : _badges(look.badges, sets?.badgesAt(r.timestampMs)),
      sourceBroadcasterId: r.sourceBroadcasterId,
      sharedChatChannelId: sharedChannel ?? r.sourceBroadcasterId,
      sourceMessageId: r.sourceMessageId,
    );
    rewrite?.call(m);
    final tokens = _tokens(r, m, defs, sets);
    m.emoteTokens = tokens;
    m.emotesFromArchive = tokens != null;
    return m;
  }

  /// The row's emotes: the stored ones over the sets at the row's time,
  /// through the live tokenizer, or only the stored ones for a row that
  /// stored them all. Null sends the row through a parse on render.
  /// Early outs run before the stored-defs loop, so a row with no sets to
  /// draw from never touches [defs]; with neither stored emotes nor Twitch
  /// positions there is nothing to match and the scan is skipped.
  static List<EmoteToken>? _tokens(ArchiveRow r, TwitchMessage m, Map<String, Emote> defs, ChannelSets? sets) {
    if (r.isSystem) return null;
    Map<String, Emote>? byCode;
    var twitch = m.emotePositions;
    if (r.tokensStored) {
      if (r.tokens.isNotEmpty) {
        byCode = <String, Emote>{};
        for (final t in r.tokens) {
          final emote = defs[t.key];
          if (emote == null) return null;
          byCode[emote.code] = emote;
        }
      }
    } else {
      if (r.sourceBroadcasterId != null) return null;
      final at = sets?.emotesAt(r.timestampMs);
      if (at == null) return null;
      if (r.tokens.isNotEmpty) {
        byCode = <String, Emote>{};
        for (final t in r.tokens) {
          final emote = defs[t.key];
          if (emote == null) continue;
          byCode[emote.code] = emote;
        }
        // Personal emotes sit under the channel's, as in the live lookup.
        byCode.addAll(at);
      } else {
        byCode = at;
      }
      if (!sets!.twitchOn) twitch = null;
    }
    if ((byCode == null || byCode.isEmpty) && (twitch == null || twitch.isEmpty)) return [];
    return [
      for (final token in EmoteStore.tokenize(
        text: m.text,
        positions: twitch,
        byCode: byCode ?? const <String, Emote>{},
        emotesOnly: true,
      ))
        if (token.isEmote) token,
    ];
  }

  /// The emote code is the text slice, so it is not stored.
  static List<EmotePosition> _positions(ArchiveRow r) => [
    for (final e in r.emotes)
      EmotePosition(
        emoteId: e.id,
        startIndex: e.start,
        endIndex: e.end,
        emoteCode: e.start >= 0 && e.start <= e.end && e.end <= r.text.length ? r.text.substring(e.start, e.end) : '',
      ),
  ];

  /// Badges of [combo], drawn as [versions] held them when given; a badge
  /// they miss draws as today. The combo parses once per adapter; a
  /// versioned read only pays the map lookups after that.
  List<MessageBadge> _badges(String combo, Map<String, BadgeVersion>? versions) {
    if (versions == null || versions.isEmpty) {
      return _badgeCache.putIfAbsent(combo, () => _splitBadges(combo, null));
    }
    return [
      for (final (setId, versionId, key) in _partsOf(combo))
        MessageBadge(
          setId: BadgeStringIntern.internSet(setId),
          versionId: BadgeStringIntern.internVersion(versionId),
          drawn: versions[key],
        ),
    ];
  }

  List<(String, String, String)> _partsOf(String combo) {
    final cached = _badgeParts[combo];
    if (cached != null) return cached;
    final out = <(String, String, String)>[];
    for (final part in combo.split(',')) {
      final slash = part.indexOf('/');
      if (slash >= 0) {
        out.add((
          BadgeStringIntern.internSet(part.substring(0, slash)),
          BadgeStringIntern.internVersion(part.substring(slash + 1)),
          part,
        ));
      }
    }
    return _badgeParts[combo] = out;
  }

  static List<MessageBadge> _splitBadges(String combo, Map<String, BadgeVersion>? versions) {
    // Most rows carry one badge; skip the split list then.
    if (!combo.contains(',')) {
      final slash = combo.indexOf('/');
      if (slash < 0) return const [];
      return [
        MessageBadge(
          setId: BadgeStringIntern.internSet(combo.substring(0, slash)),
          versionId: BadgeStringIntern.internVersion(combo.substring(slash + 1)),
          drawn: versions?[combo],
        ),
      ];
    }
    final out = <MessageBadge>[];
    for (final part in combo.split(',')) {
      final slash = part.indexOf('/');
      if (slash < 0) continue;
      out.add(
        MessageBadge(
          setId: BadgeStringIntern.internSet(part.substring(0, slash)),
          versionId: BadgeStringIntern.internVersion(part.substring(slash + 1)),
          drawn: versions?[part],
        ),
      );
    }
    return out;
  }
}
