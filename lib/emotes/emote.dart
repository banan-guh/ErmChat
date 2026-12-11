import 'dart:collection';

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

/// Render URL for [scale] derived from a stored [anchor] URL of [type] by
/// rewriting only its scale token. Null when the anchor matches no known
/// CDN shape for its provider, so unknown shapes keep today's fallbacks.
String? emoteDerivedUrl(EmoteType type, String anchor, EmoteScale scale) {
  switch (type) {
    case EmoteType.twitch:
      return _rewriteScaleToken(anchor, 'https://static-cdn.jtvnw.net/emoticons/v2/', const {
        EmoteScale.small: '1.0',
        EmoteScale.medium: '2.0',
        EmoteScale.large: '3.0',
      }, scale);
    case EmoteType.bttv:
      return _rewriteScaleToken(anchor, 'https://cdn.betterttv.net/emote/', const {
        EmoteScale.small: '1x',
        EmoteScale.medium: '2x',
        EmoteScale.large: '3x',
      }, scale);
    case EmoteType.ffz:
      return _rewriteScaleToken(anchor, 'https://cdn.frankerfacez.com/emote/', const {
        EmoteScale.small: '1',
        EmoteScale.medium: '2',
        EmoteScale.large: '4',
      }, scale);
    case EmoteType.sevenTv:
      return _rewriteScaleToken(anchor, 'https://cdn.7tv.app/emote/', const {
        EmoteScale.small: '1x.webp',
        EmoteScale.medium: '2x.webp',
        EmoteScale.large: '4x.webp',
      }, scale);
  }
}

/// [anchor] with its trailing scale token replaced by [scale]'s token.
/// Null unless [anchor] starts with [prefix] and ends with a known token.
String? _rewriteScaleToken(String anchor, String prefix, Map<EmoteScale, String> tokens, EmoteScale scale) {
  if (!anchor.startsWith(prefix)) return null;
  for (final token in tokens.values) {
    if (anchor.endsWith('/$token')) {
      final want = tokens[scale]!;
      if (token == want) return anchor;
      return '${anchor.substring(0, anchor.length - token.length)}$want';
    }
  }
  return null;
}

/// One token from `EmoteStore.tokenize`: either an emote or plain text.
class EmoteToken {
  final Emote? emote;
  final String text;
  final int start;
  final int end;

  const EmoteToken({this.emote, required this.text, required this.start, required this.end});

  bool get isEmote => emote != null;
}

/// [smallUrl], [mediumUrl] and [largeUrl] hold the render URL per quality
/// role. Providers fill every role their API exposes, independent of the
/// fetch tier and the render layer picks. Plain fields keep the 60k live
/// emotes free of per-emote maps and entries.
class Emote {
  final String id;
  final String code;
  final EmoteScope scope;

  /// Image URL per quality role. Null when the provider lacks the role.
  final String? smallUrl;
  final String? mediumUrl;
  final String? largeUrl;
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
    this.smallUrl,
    this.mediumUrl,
    this.largeUrl,
    this.scope = EmoteScope.global,
    this.isAnimated = false,
    this.isZeroWidth = false,
    this.createdAtMs,
  });

  /// URL for [scale]: the stored URL when the provider sent that scale,
  /// else the anchor rewritten to that scale. Unknown shapes stay null
  /// and keep today's fallback chain.
  String? urlFor(EmoteScale scale) {
    final stored = switch (scale) {
      EmoteScale.small => smallUrl,
      EmoteScale.medium => mediumUrl,
      EmoteScale.large => largeUrl,
    };
    if (stored != null) return stored;
    final anchor = mediumUrl ?? smallUrl ?? largeUrl;
    if (anchor == null) return null;
    return emoteDerivedUrl(type, anchor, scale);
  }

  /// Every URL this emote holds, smallest first. Built on demand for
  /// eviction paths only.
  List<String> get scaleUrls {
    final out = <String>[];
    if (urlFor(EmoteScale.small) case final small?) out.add(small);
    if (urlFor(EmoteScale.medium) case final medium?) out.add(medium);
    if (urlFor(EmoteScale.large) case final large?) out.add(large);
    return out;
  }

  EmoteType get type => meta.type;

  Emote copyWith({String? code, EmoteScope? scope}) => Emote(
    id: id,
    code: code ?? this.code,
    meta: meta,
    smallUrl: smallUrl,
    mediumUrl: mediumUrl,
    largeUrl: largeUrl,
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
      smallUrl: smallUrl,
      mediumUrl: mediumUrl,
      largeUrl: largeUrl,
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
    if (smallUrl != null) 'smallUrl': smallUrl,
    if (mediumUrl != null) 'mediumUrl': mediumUrl,
    if (largeUrl != null) 'largeUrl': largeUrl,
    'isAnimated': isAnimated,
    'isZeroWidth': isZeroWidth,
    if (createdAtMs != null) 'createdAtMs': createdAtMs,
    'meta': meta.toJson(),
  };

  /// Drops the URLs [urlFor] derives from the anchor anyway, so a triple
  /// stored by an older build shrinks to one string on load. The anchor is
  /// the medium URL, else small, else large. Shapes no known pattern
  /// reproduces stay fully stored and load exactly as today.
  static (String?, String?, String?) compactUrls(EmoteType type, String? small, String? medium, String? large) {
    final anchor = medium ?? small ?? large;
    if (anchor == null) return (null, null, null);
    final anchorScale = medium != null ? EmoteScale.medium : (small != null ? EmoteScale.small : EmoteScale.large);
    String? keep(String? url, EmoteScale scale) {
      if (url == null) return null;
      if (scale == anchorScale) return url;
      return url == emoteDerivedUrl(type, anchor, scale) ? null : url;
    }

    return (keep(small, EmoteScale.small), keep(medium, EmoteScale.medium), keep(large, EmoteScale.large));
  }

  factory Emote.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final code = json['code'];
    if (id is! String || code is! String) {
      throw FormatException('Invalid emote json: $json');
    }
    final meta = json['meta'];
    final parsedMeta = meta is Map<String, dynamic> ? EmoteMeta.fromJson(meta) : const BttvMeta();
    final urls = _decodeUrls(json);
    final compacted = compactUrls(parsedMeta.type, urls.$1, urls.$2, urls.$3);
    return Emote(
      id: id,
      code: code,
      smallUrl: compacted.$1,
      mediumUrl: compacted.$2,
      largeUrl: compacted.$3,
      scope: enumByName(EmoteScope.values, json['scope'], EmoteScope.global),
      isAnimated: json['isAnimated'] as bool? ?? false,
      isZeroWidth: json['isZeroWidth'] as bool? ?? false,
      createdAtMs: (json['createdAtMs'] as num?)?.toInt(),
      meta: parsedMeta,
    );
  }

  /// New flat URL fields, falling back to the legacy `scales` map shape so
  /// caches written before the compaction still load with their URLs.
  static (String?, String?, String?) _decodeUrls(Map<String, dynamic> json) {
    final small = json['smallUrl'];
    final medium = json['mediumUrl'];
    final large = json['largeUrl'];
    if (small is String || medium is String || large is String) {
      return (
        small is String && small.isNotEmpty ? small : null,
        medium is String && medium.isNotEmpty ? medium : null,
        large is String && large.isNotEmpty ? large : null,
      );
    }
    return _decodeScales(json['scales']);
  }

  static (String?, String?, String?) _decodeScales(Object? raw) {
    String? small;
    String? medium;
    String? large;
    if (raw is! Map) return (null, null, null);
    for (final entry in raw.entries) {
      final value = entry.value;
      if (value is! String || value.isEmpty) continue;
      if (entry.key == EmoteScale.small.name) {
        small ??= value;
      } else if (entry.key == EmoteScale.medium.name) {
        medium ??= value;
      } else if (entry.key == EmoteScale.large.name) {
        large ??= value;
      }
    }
    return (small, medium, large);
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
      final byDate = order == EmoteSortOrder.newest ? bt.compareTo(at) : at.compareTo(bt);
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

/// Bounded canonical store for repeated creator and owner names. Thousands
/// of emotes share far fewer creators, so decoded rows share one instance
/// each. FIFO eviction keeps the table small and clearing it stays safe
/// because equality never depends on identity.
class EmoteStringIntern {
  static final LinkedHashMap<String, String> _names = LinkedHashMap();

  /// Max names kept before the oldest leaves.
  static const int limit = 512;

  /// Canonical instance of [value].
  static String intern(String value) {
    final held = _names[value];
    if (held != null) return held;
    _names[value] = value;
    if (_names.length > limit) _names.remove(_names.keys.first);
    return value;
  }

  /// Canonical instance of [value], or null when absent.
  static String? internOrNull(String? value) => value == null ? null : intern(value);

  /// Drops every held name. Rows keep equal values and still compare the same.
  static void clear() => _names.clear();
}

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
        kind: enumByName(TwitchEmoteKind.values, json['kind'], TwitchEmoteKind.standard),
        subTier: (json['subTier'] as num?)?.toInt(),
        ownerChannel: EmoteStringIntern.internOrNull(json['ownerChannel'] as String?),
        ownerId: json['ownerId'] as String?,
        hypeTrain: json['hypeTrain'] == true,
      ),
      EmoteType.bttv => BttvMeta.fromJson(json),
      EmoteType.ffz => FfzMeta.fromJson(json),
      EmoteType.sevenTv => SevenTvMeta(
        creator: EmoteStringIntern.internOrNull(json['creator'] as String?),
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
  const TwitchMeta({required this.kind, this.subTier, this.ownerChannel, this.ownerId, this.hypeTrain = false});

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
  const BttvMeta({this.relativeScale = 1.0, this.aspectRatio = 1.0, this.sizeKnown = true});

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
  static const animated = slide | appear | leave | rotate | rainbow | shake | jam | bounce;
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
    e.type == EmoteType.bttv && e.scope == EmoteScope.global ? BttvEffect._byCode[e.code] ?? 0 : 0;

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
