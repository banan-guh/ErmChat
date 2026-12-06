import 'package:ermchat/emotes/emote.dart';

/// Twitch render status from the API tier/emote_type pair, mirroring the
/// provider mapping.
TwitchEmoteKind _twitchKindOf(String? tier, String? emoteType) {
  final value = tier?.trim();
  final hasTier = value != null && value.isNotEmpty;
  if (emoteType == 'follower') return TwitchEmoteKind.follower;
  if (emoteType == 'bitstier') return TwitchEmoteKind.bits;
  if (hasTier || emoteType == 'subscriptions') return TwitchEmoteKind.sub;
  return TwitchEmoteKind.standard;
}

Emote makeTestEmote({
  required String id,
  required String code,
  EmoteType type = EmoteType.bttv,
  bool isZeroWidth = false,
  bool isUnlisted = false,
  EmoteScope scope = EmoteScope.global,
  String? ownerChannel,
  String? ownerId,
  String? tier,
  String? emoteType,
  String? baseName,
  double relativeScale = 1.0,
}) => Emote(
  id: id,
  code: code,
  meta: switch (type) {
    EmoteType.twitch => TwitchMeta(
      kind: _twitchKindOf(tier, emoteType),
      subTier:
          _twitchKindOf(tier, emoteType) == TwitchEmoteKind.sub &&
              (tier?.trim().isNotEmpty ?? false)
          ? int.tryParse(tier!.trim())
          : null,
      ownerChannel: ownerChannel,
      ownerId: ownerId,
    ),
    EmoteType.bttv => const BttvMeta(),
    EmoteType.ffz => FfzMeta(ownerChannel: ownerChannel),
    EmoteType.sevenTv => SevenTvMeta(
      creator: ownerChannel,
      baseName: baseName,
      unlisted: isUnlisted,
      relativeScale: relativeScale,
    ),
  },
  scales: {
    EmoteScale.small: 'https://example.com/$id.png',
    EmoteScale.medium: 'https://example.com/$id.png',
    EmoteScale.large: 'https://example.com/$id.png',
  },
  isZeroWidth: isZeroWidth,
  scope: scope,
);
