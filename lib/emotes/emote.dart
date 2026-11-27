enum EmoteType { twitch, bttv, ffz, sevenTv }

enum EmoteScope { global, channel, personal }

/// How the emote picker orders its grids.
enum EmoteSortOrder { name, newest, oldest }

/// Quality role an emote image is fetched at. Providers map their native
/// scales onto these roles; [large] is the provider's maximum (7TV's 4x).
enum EmoteScale { small, medium, large }

/// First enum value matching [name], or [fallback] when absent/unknown.
T enumByName<T extends Enum>(List<T> values, Object? name, T fallback) {
  if (name is String) {
    for (final value in values) {
      if (value.name == name) return value;
    }
  }
  return fallback;
}

/// One token from [EmoteManager.tokenize]: either an emote or plain text.
class EmoteToken {
  final Emote? emote;
  final String text;
  final int start;
  final int end;

  const EmoteToken({
    this.emote,
    required this.text,
    required this.start,
    required this.end,
  });

  bool get isEmote => emote != null;
}

/// [scales] holds the render URL per quality role. Providers fill every role
/// their API exposes, independent of the fetch tier; the render layer picks.
class Emote {
  final String id;
  final String code;
  final EmoteScope scope;

  /// Image URL per quality role. Only scales the provider has are present.
  final Map<EmoteScale, String> scales;
  final bool isAnimated;

  /// Overlay emote composited over the preceding base emote.
  final bool isZeroWidth;
  final EmoteMeta meta;

  /// When the provider says the emote was created or added to its set, in
  /// epoch milliseconds. Twitch sends none.
  final int? createdAtMs;

  const Emote({
    required this.id,
    required this.code,
    required this.meta,
    required this.scales,
    this.scope = EmoteScope.global,
    this.isAnimated = false,
    this.isZeroWidth = false,
    this.createdAtMs,
  });

  /// URL for [scale], or null when the provider lacks it.
  String? urlFor(EmoteScale scale) => scales[scale];

  EmoteType get type => meta.type;

  Emote copyWith({String? code, EmoteScope? scope}) => Emote(
    id: id,
    code: code ?? this.code,
    meta: meta,
    scales: scales,
    scope: scope ?? this.scope,
    isAnimated: isAnimated,
    isZeroWidth: isZeroWidth,
    createdAtMs: createdAtMs,
  );

  /// 7TV alias name, or null for every other provider.
  String? get baseName => switch (meta) {
    SevenTvMeta m => m.baseName,
    _ => null,
  };

  /// This emote with a new 7TV base name. Other providers return themselves.
  Emote withSevenTvBaseName(String? baseName) => switch (meta) {
    SevenTvMeta m => Emote(
      id: id,
      code: code,
      meta: SevenTvMeta(
        creator: m.creator,
        baseName: baseName,
        unlisted: m.unlisted,
        personalUse: m.personalUse,
        relativeScale: m.relativeScale,
        aspectRatio: m.aspectRatio,
      ),
      scales: scales,
      scope: scope,
      isAnimated: isAnimated,
      isZeroWidth: isZeroWidth,
      createdAtMs: createdAtMs,
    ),
    _ => this,
  };

  /// Provider-native height relative to its standard emote size, 1.0 when
  /// unknown.
  double get relativeScale => switch (meta) {
    BttvMeta m => m.relativeScale,
    FfzMeta m => m.relativeScale,
    SevenTvMeta m => m.relativeScale,
    _ => 1.0,
  };

  /// Provider-native width/height ratio, 1.0 when unknown.
  double get aspectRatio => switch (meta) {
    BttvMeta m => m.aspectRatio,
    FfzMeta m => m.aspectRatio,
    SevenTvMeta m => m.aspectRatio,
    _ => 1.0,
  };

  Map<String, dynamic> toJson() => {
    'id': id,
    'code': code,
    'scope': scope.name,
    'scales': {for (final entry in scales.entries) entry.key.name: entry.value},
    'isAnimated': isAnimated,
    'isZeroWidth': isZeroWidth,
    if (createdAtMs != null) 'createdAtMs': createdAtMs,
    'meta': meta.toJson(),
  };

  factory Emote.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final code = json['code'];
    if (id is! String || code is! String) {
      throw FormatException('Invalid emote json: $json');
    }
    final meta = json['meta'];
    return Emote(
      id: id,
      code: code,
      scales: _decodeScales(json['scales']),
      scope: enumByName(EmoteScope.values, json['scope'], EmoteScope.global),
      isAnimated: json['isAnimated'] as bool? ?? false,
      isZeroWidth: json['isZeroWidth'] as bool? ?? false,
      createdAtMs: (json['createdAtMs'] as num?)?.toInt(),
      meta: meta is Map<String, dynamic>
          ? EmoteMeta.fromJson(meta)
          : const BttvMeta(),
    );
  }

  static Map<EmoteScale, String> _decodeScales(Object? raw) {
    final out = <EmoteScale, String>{};
    if (raw is! Map) return out;
    for (final entry in raw.entries) {
      final value = entry.value;
      if (value is! String || value.isEmpty) continue;
      for (final scale in EmoteScale.values) {
        if (scale.name == entry.key) {
          out[scale] = value;
          break;
        }
      }
    }
    return out;
  }
}

/// [emotes] in [order], copied so cached lists stay untouched. Undated emotes
/// sort after dated ones, and ties fall back to the code.
List<Emote> sortedEmotes(List<Emote> emotes, EmoteSortOrder order) {
  final out = List.of(emotes);
  if (order == EmoteSortOrder.name) {
    return out..sort((a, b) => a.code.compareTo(b.code));
  }
  out.sort((a, b) {
    final at = a.createdAtMs;
    final bt = b.createdAtMs;
    if (at != null && bt != null) {
      final byDate = order == EmoteSortOrder.newest
          ? bt.compareTo(at)
          : at.compareTo(bt);
      if (byDate != 0) return byDate;
    } else if (at != bt) {
      return at == null ? 1 : -1;
    }
    return a.code.compareTo(b.code);
  });
  return out;
}

/// Twitch's status gate for an emote. Only [standard] emotes are word-matchable;
/// the rest render solely from the IRC `emotes` tag.
enum TwitchEmoteKind { standard, sub, follower, bits }

/// True subscription emotes, stored with the channel's Twitch list rather than
/// the channel's provider lists or disk. Shared by every sub filter so they
/// cannot drift.
bool isTwitchSub(Emote e) => switch (e.meta) {
  TwitchMeta(kind: TwitchEmoteKind.sub) => true,
  _ => false,
};

/// Follower emotes are usable only in their owning channel.
bool isTwitchFollower(Emote e) => switch (e.meta) {
  TwitchMeta(kind: TwitchEmoteKind.follower) => true,
  _ => false,
};

/// Provider-specific facts for an [Emote]. [type] identifies the provider;
/// [owner] is the display name of the creator when one is known.
sealed class EmoteMeta {
  const EmoteMeta();

  EmoteType get type;

  String? get owner;

  Map<String, dynamic> toJson();

  static EmoteMeta fromJson(Map<String, dynamic> json) {
    final type = enumByName(EmoteType.values, json['type'], EmoteType.twitch);
    return switch (type) {
      EmoteType.twitch => TwitchMeta(
        kind: enumByName(
          TwitchEmoteKind.values,
          json['kind'],
          TwitchEmoteKind.standard,
        ),
        subTier: (json['subTier'] as num?)?.toInt(),
        ownerChannel: json['ownerChannel'] as String?,
        ownerId: json['ownerId'] as String?,
        hypeTrain: json['hypeTrain'] == true,
      ),
      EmoteType.bttv => BttvMeta.fromJson(json),
      EmoteType.ffz => FfzMeta.fromJson(json),
      EmoteType.sevenTv => SevenTvMeta(
        creator: json['creator'] as String?,
        baseName: json['baseName'] as String?,
        unlisted: json['unlisted'] as bool? ?? false,
        personalUse: json['personalUse'] as bool? ?? true,
        relativeScale: (json['relativeScale'] as num?)?.toDouble() ?? 1.0,
        aspectRatio: (json['aspectRatio'] as num?)?.toDouble() ?? 1.0,
      ),
    };
  }
}

final class TwitchMeta extends EmoteMeta {
  const TwitchMeta({
    required this.kind,
    this.subTier,
    this.ownerChannel,
    this.ownerId,
    this.hypeTrain = false,
  });

  final TwitchEmoteKind kind;

  /// A Hype Train reward (`emote_type: hypetrain`); the picker gives these
  /// their own section.
  final bool hypeTrain;

  /// Parsed from the API `tier` string; null when absent or unparseable.
  final int? subTier;

  /// Channel display name for channel emotes.
  final String? ownerChannel;

  /// Broadcaster id for sub emotes, used for grouping until the login resolves.
  final String? ownerId;

  @override
  EmoteType get type => EmoteType.twitch;

  @override
  String? get owner => ownerChannel;

  @override
  Map<String, dynamic> toJson() => {
    'type': type.name,
    'kind': kind.name,
    'subTier': subTier,
    'ownerChannel': ownerChannel,
    'ownerId': ownerId,
    if (hypeTrain) 'hypeTrain': true,
  };
}

final class BttvMeta extends EmoteMeta {
  const BttvMeta({
    this.relativeScale = 1.0,
    this.aspectRatio = 1.0,
    this.sizeKnown = true,
  });

  factory BttvMeta.fromJson(Map<String, dynamic> json) {
    final relativeScale = (json['relativeScale'] as num?)?.toDouble();
    final aspectRatio = (json['aspectRatio'] as num?)?.toDouble();
    return BttvMeta(
      relativeScale: relativeScale ?? 1.0,
      aspectRatio: aspectRatio ?? 1.0,
      sizeKnown: relativeScale != null && aspectRatio != null,
    );
  }

  final double relativeScale;
  final double aspectRatio;

  /// Whether dimensions were stored. Older caches lack them and refetch once.
  final bool sizeKnown;

  @override
  EmoteType get type => EmoteType.bttv;

  @override
  String? get owner => null;

  @override
  Map<String, dynamic> toJson() => {
    'type': type.name,
    if (sizeKnown) 'relativeScale': relativeScale,
    if (sizeKnown) 'aspectRatio': aspectRatio,
  };
}

final class FfzMeta extends EmoteMeta {
  const FfzMeta({
    this.ownerChannel,
    this.effects,
    this.relativeScale = 1.0,
    this.aspectRatio = 1.0,
    this.sizeKnown = true,
  });

  factory FfzMeta.fromJson(Map<String, dynamic> json) {
    final relativeScale = (json['relativeScale'] as num?)?.toDouble();
    final aspectRatio = (json['aspectRatio'] as num?)?.toDouble();
    return FfzMeta(
      ownerChannel: json['ownerChannel'] as String?,
      effects: (json['effects'] as num?)?.toInt(),
      relativeScale: relativeScale ?? 1.0,
      aspectRatio: aspectRatio ?? 1.0,
      sizeKnown: relativeScale != null && aspectRatio != null,
    );
  }

  /// FFZ creator display name for channel emotes; null for globals.
  final String? ownerChannel;

  /// FFZ `modifier_flags` ([FfzEffect] bits) a modifier applies to the emote
  /// before it. 0 is a plain overlay; null is a cache written before flags
  /// were stored.
  final int? effects;

  final double relativeScale;
  final double aspectRatio;

  /// Whether dimensions were stored. Older caches lack them and refetch once.
  final bool sizeKnown;

  @override
  EmoteType get type => EmoteType.ffz;

  @override
  String? get owner => ownerChannel;

  @override
  Map<String, dynamic> toJson() => {
    'type': type.name,
    'ownerChannel': ownerChannel,
    'effects': effects,
    if (sizeKnown) 'relativeScale': relativeScale,
    if (sizeKnown) 'aspectRatio': aspectRatio,
  };
}

/// FFZ modifier effect bits (`modifier_flags`), in FFZ's order.
abstract final class FfzEffect {
  static const hidden = 1 << 0;
  static const flipX = 1 << 1;
  static const flipY = 1 << 2;
  static const growX = 1 << 3;
  static const slide = 1 << 4;
  static const appear = 1 << 5;
  static const leave = 1 << 6;
  static const rotate = 1 << 7;
  static const rainbow = 1 << 11;
  static const hyperRed = 1 << 12;
  static const shake = 1 << 13;
  static const cursed = 1 << 14;
  static const jam = 1 << 15;
  static const bounce = 1 << 16;

  /// Effects that move or recolor over time.
  static const animated =
      slide | appear | leave | rotate | rainbow | shake | jam | bounce;
}

/// BTTV prefix modifier effects (`w!`, `h!` ...), in bits above
/// [FfzEffect]'s so both fit one mask.
abstract final class BttvEffect {
  static const flipX = 1 << 20;
  static const flipY = 1 << 21;
  static const rotateLeft = 1 << 22;
  static const rotateRight = 1 << 23;
  static const wide = 1 << 24;
  static const zeroSpace = 1 << 25;
  static const cursed = 1 << 26;
  static const party = 1 << 27;
  static const shake = 1 << 28;

  static const animated = party | shake;

  static const _byCode = {
    'w!': wide,
    'h!': flipX,
    'v!': flipY,
    'z!': zeroSpace,
    'c!': cursed,
    'l!': rotateLeft,
    'r!': rotateRight,
    'p!': party,
    's!': shake,
  };
}

/// Effect bits of a BTTV global prefix modifier, 0 for anything else.
int bttvModifierEffects(Emote e) =>
    e.type == EmoteType.bttv && e.scope == EmoteScope.global
    ? BttvEffect._byCode[e.code] ?? 0
    : 0;

/// Effect bits of an FFZ modifier, 0 for anything else.
int ffzEffects(Emote e) => switch (e.meta) {
  FfzMeta(:final effects?) => effects,
  _ => 0,
};

final class SevenTvMeta extends EmoteMeta {
  const SevenTvMeta({
    this.creator,
    this.baseName,
    this.unlisted = false,
    this.personalUse = true,
    this.relativeScale = 1.0,
    this.aspectRatio = 1.0,
  });

  final String? creator;

  /// Original emote name when the top-level code is an alias.
  final String? baseName;

  /// Unlisted emotes stay cached; visibility is filtered at read time.
  final bool unlisted;

  /// Whether the emote may be used in a personal set. 7TV's state list marks
  /// approved emotes with PERSONAL; pending and rejected ones do not.
  final bool personalUse;
  final double relativeScale;
  final double aspectRatio;

  @override
  EmoteType get type => EmoteType.sevenTv;

  @override
  String? get owner => creator;

  @override
  Map<String, dynamic> toJson() => {
    'type': type.name,
    'creator': creator,
    'baseName': baseName,
    'unlisted': unlisted,
    'personalUse': personalUse,
    'relativeScale': relativeScale,
    'aspectRatio': aspectRatio,
  };
}
