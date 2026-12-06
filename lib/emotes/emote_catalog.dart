import 'emote.dart';

/// Dedup priority within one scope: lower wins.
const kEmoteProviderPriority = <EmoteType, int>{
  EmoteType.sevenTv: 0,
  EmoteType.bttv: 1,
  EmoteType.ffz: 2,
  EmoteType.twitch: 3,
};

/// Read-only view of a merged catalog.
class EmoteLookup {
  EmoteLookup({
    required this.byCode,
    List<Emote>? suggestions,
    List<Emote> Function()? suggestionsBuilder,
  }) : _eagerSuggestions = suggestions,
       _lazySuggestions = suggestionsBuilder;

  final Map<String, Emote> byCode;
  final List<Emote>? _eagerSuggestions;
  final List<Emote> Function()? _lazySuggestions;
  List<Emote>? _builtSuggestions;

  /// Sorted emotes for suggestion lists.
  List<Emote> get suggestions =>
      _eagerSuggestions ??
      (_builtSuggestions ??= _lazySuggestions?.call() ?? const <Emote>[]);
}

/// Immutable per-scope provider emote lists. Loops walk [_slots] and
/// [_providerSlots], never the map, so precedence never rides on map order.
class EmoteCatalog {
  final Map<(EmoteScope, EmoteType), List<Emote>> _lists;

  final List<Emote> twitchSubs;

  /// Global and channel slots in catalog order; Twitch first, so a later
  /// provider wins a code.
  static const _providerSlots = <(EmoteScope, EmoteType)>[
    (EmoteScope.global, EmoteType.twitch),
    (EmoteScope.global, EmoteType.bttv),
    (EmoteScope.global, EmoteType.ffz),
    (EmoteScope.global, EmoteType.sevenTv),
    (EmoteScope.channel, EmoteType.twitch),
    (EmoteScope.channel, EmoteType.bttv),
    (EmoteScope.channel, EmoteType.ffz),
    (EmoteScope.channel, EmoteType.sevenTv),
  ];

  /// Every slot in catalog order.
  static const _slots = <(EmoteScope, EmoteType)>[
    ..._providerSlots,
    (EmoteScope.personal, EmoteType.sevenTv),
  ];

  static Iterable<(EmoteScope, EmoteType)> _scopeSlots(EmoteScope scope) =>
      _providerSlots.where((slot) => slot.$1 == scope);

  static Map<(EmoteScope, EmoteType), List<Emote>> _frozen(
    Map<(EmoteScope, EmoteType), List<Emote>> lists,
  ) => Map.unmodifiable(lists);

  EmoteCatalog({
    List<Emote> twitchGlobal = const [],
    List<Emote> bttvGlobal = const [],
    List<Emote> ffzGlobal = const [],
    List<Emote> sevenTvGlobal = const [],
    List<Emote> twitchChannel = const [],
    List<Emote> bttvChannel = const [],
    List<Emote> ffzChannel = const [],
    List<Emote> sevenTvChannel = const [],
    List<Emote> twitchSubs = const [],
    List<Emote> sevenTvPersonal = const [],
  }) : _lists = _frozen({
         (EmoteScope.global, EmoteType.twitch): List.unmodifiable(twitchGlobal),
         (EmoteScope.global, EmoteType.bttv): List.unmodifiable(bttvGlobal),
         (EmoteScope.global, EmoteType.ffz): List.unmodifiable(ffzGlobal),
         (EmoteScope.global, EmoteType.sevenTv): List.unmodifiable(
           sevenTvGlobal,
         ),
         (EmoteScope.channel, EmoteType.twitch): List.unmodifiable(
           twitchChannel,
         ),
         (EmoteScope.channel, EmoteType.bttv): List.unmodifiable(bttvChannel),
         (EmoteScope.channel, EmoteType.ffz): List.unmodifiable(ffzChannel),
         (EmoteScope.channel, EmoteType.sevenTv): List.unmodifiable(
           sevenTvChannel,
         ),
         (EmoteScope.personal, EmoteType.sevenTv): List.unmodifiable(
           sevenTvPersonal,
         ),
       }),
       twitchSubs = List.unmodifiable(twitchSubs);

  const EmoteCatalog._(this._lists, this.twitchSubs);

  List<Emote> get twitchGlobal => _listOf(EmoteScope.global, EmoteType.twitch);

  List<Emote> get bttvGlobal => _listOf(EmoteScope.global, EmoteType.bttv);

  List<Emote> get ffzGlobal => _listOf(EmoteScope.global, EmoteType.ffz);

  List<Emote> get sevenTvGlobal =>
      _listOf(EmoteScope.global, EmoteType.sevenTv);

  List<Emote> get twitchChannel =>
      _listOf(EmoteScope.channel, EmoteType.twitch);

  List<Emote> get bttvChannel => _listOf(EmoteScope.channel, EmoteType.bttv);

  List<Emote> get ffzChannel => _listOf(EmoteScope.channel, EmoteType.ffz);

  List<Emote> get sevenTvChannel =>
      _listOf(EmoteScope.channel, EmoteType.sevenTv);

  List<Emote> get sevenTvPersonal =>
      _listOf(EmoteScope.personal, EmoteType.sevenTv);

  bool get isEmpty =>
      _slots.every((slot) => _listOf(slot.$1, slot.$2).isEmpty) &&
      twitchSubs.isEmpty;

  bool get isNotEmpty => !isEmpty;

  List<Emote> _listOf(EmoteScope scope, EmoteType type) =>
      _lists[(scope, type)] ?? const [];

  List<Emote> listFor(EmoteScope scope, EmoteType type) => _listOf(scope, type);

  EmoteCatalog withList(EmoteScope scope, EmoteType type, List<Emote> emotes) =>
      EmoteCatalog._(
        _frozen({
          for (final (slotScope, slotType) in _slots)
            (slotScope, slotType): slotScope == scope && slotType == type
                ? List.unmodifiable(emotes)
                : _listOf(slotScope, slotType),
        }),
        twitchSubs,
      );

  EmoteCatalog copyWith({
    List<Emote>? twitchGlobal,
    List<Emote>? bttvGlobal,
    List<Emote>? ffzGlobal,
    List<Emote>? sevenTvGlobal,
    List<Emote>? twitchChannel,
    List<Emote>? bttvChannel,
    List<Emote>? ffzChannel,
    List<Emote>? sevenTvChannel,
    List<Emote>? twitchSubs,
    List<Emote>? sevenTvPersonal,
  }) => EmoteCatalog(
    twitchGlobal: twitchGlobal ?? this.twitchGlobal,
    bttvGlobal: bttvGlobal ?? this.bttvGlobal,
    ffzGlobal: ffzGlobal ?? this.ffzGlobal,
    sevenTvGlobal: sevenTvGlobal ?? this.sevenTvGlobal,
    twitchChannel: twitchChannel ?? this.twitchChannel,
    bttvChannel: bttvChannel ?? this.bttvChannel,
    ffzChannel: ffzChannel ?? this.ffzChannel,
    sevenTvChannel: sevenTvChannel ?? this.sevenTvChannel,
    twitchSubs: twitchSubs ?? this.twitchSubs,
    sevenTvPersonal: sevenTvPersonal ?? this.sevenTvPersonal,
  );

  /// Returns a catalog seeded from [other] where this one is empty.
  EmoteCatalog fillMissing(EmoteCatalog other) {
    List<Emote> pick(EmoteScope scope, EmoteType type) {
      final own = _listOf(scope, type);
      return own.isEmpty ? other._listOf(scope, type) : own;
    }

    return EmoteCatalog._(
      _frozen({
        for (final (scope, type) in _slots) (scope, type): pick(scope, type),
      }),
      twitchSubs.isEmpty ? other.twitchSubs : twitchSubs,
    );
  }

  Iterable<Emote> channelProviderEmotes() => _emotesIn(EmoteScope.channel);

  Iterable<Emote> globalProviderEmotes() => _emotesIn(EmoteScope.global);

  Iterable<Emote> _emotesIn(EmoteScope scope) sync* {
    for (final (_, type) in _scopeSlots(scope)) {
      yield* _listOf(scope, type);
    }
  }

  /// Persisted key of one provider list.
  static String _jsonKey(EmoteScope scope, EmoteType type) => switch (scope) {
    EmoteScope.global => '${type.name}Global',
    EmoteScope.channel => '${type.name}Channel',
    EmoteScope.personal => '${type.name}Personal',
  };

  static const _subsKey = 'twitchSubs';

  Map<String, dynamic> toJsonMap() {
    final map = <String, dynamic>{};
    void put(String key, List<Emote> emotes) {
      if (emotes.isEmpty) return;
      map[key] = [for (final e in emotes) e.toJson()];
    }

    for (final (scope, type) in _providerSlots) {
      put(_jsonKey(scope, type), _listOf(scope, type));
    }
    put(_subsKey, twitchSubs);
    put(_jsonKey(EmoteScope.personal, EmoteType.sevenTv), sevenTvPersonal);
    return map;
  }

  static List<Emote> _decode(Object? raw) {
    final out = <Emote>[];
    if (raw is! List<dynamic>) return out;
    for (final item in raw) {
      try {
        if (item is Map<String, dynamic>) out.add(Emote.fromJson(item));
      } catch (_) {
        // A malformed emote drops only itself.
      }
    }
    return out;
  }

  static EmoteCatalog fromJsonMap(Object? raw) {
    if (raw is! Map<String, dynamic>) return EmoteCatalog();
    return EmoteCatalog._(
      _frozen({
        for (final (scope, type) in _slots)
          (scope, type): List.unmodifiable(_decode(raw[_jsonKey(scope, type)])),
      }),
      List.unmodifiable(_decode(raw[_subsKey])),
    );
  }
}

({Set<String> ids, Set<String> codes}) emoteOverlayKeys(
  Iterable<Emote> emotes,
) {
  final ids = <String>{};
  final codes = <String>{};
  for (final e in emotes) {
    if (e.id.isNotEmpty) ids.add(e.id);
    codes.add(e.code);
  }
  return (ids: ids, codes: codes);
}

bool overlayCollides(
  Emote emote,
  ({Set<String> ids, Set<String> codes}) keys,
) => keys.ids.contains(emote.id) || keys.codes.contains(emote.code);

/// Applies the account unlock overlay to a Twitch list.
List<Emote> applyAccountUnlocks(List<Emote> base, Iterable<Emote> unlocks) {
  if (unlocks.isEmpty) return base;
  final keys = emoteOverlayKeys(unlocks);
  return [
    for (final e in base)
      if (e.type != EmoteType.twitch || !overlayCollides(e, keys)) e,
    ...unlocks,
  ];
}

/// Merges global, channel, personal 7TV and unlock overlay into one lookup.
/// Channel beats global; within a scope [kEmoteProviderPriority] wins.
EmoteLookup mergeEmoteLookup({
  required EmoteCatalog global,
  EmoteCatalog? channel,
  Iterable<Emote> personal = const [],
  Iterable<Emote> accountUnlocks = const [],
  Set<EmoteType> disabledProviders = const {},
  bool allowUnlisted7tv = false,
}) {
  final best = <String, Emote>{};
  final scopeOf = <String, int>{};

  bool hidden(Emote e) {
    if (disabledProviders.contains(e.type)) return true;
    final meta = e.meta;
    if (meta is SevenTvMeta) {
      if (!allowUnlisted7tv && meta.unlisted) return true;
      // A personal set can hold pending or rejected emotes.
      if (e.scope == EmoteScope.personal && !meta.personalUse) return true;
    }
    return false;
  }

  void add(Emote e) {
    if (hidden(e)) return;
    final existing = best[e.code];
    if (existing == null) {
      best[e.code] = e;
      scopeOf[e.code] = e.scope.index;
      return;
    }
    final existingScope = scopeOf[e.code] ?? 0;
    final newScope = e.scope.index;
    if (newScope > existingScope) {
      best[e.code] = e;
      scopeOf[e.code] = newScope;
    } else if (newScope == existingScope &&
        (kEmoteProviderPriority[e.type] ?? 99) <
            (kEmoteProviderPriority[existing.type] ?? 99)) {
      best[e.code] = e;
    }
  }

  for (final (_, type) in EmoteCatalog._scopeSlots(EmoteScope.global)) {
    final emotes = global._listOf(EmoteScope.global, type);
    final source = type == EmoteType.twitch
        ? applyAccountUnlocks(emotes, accountUnlocks)
        : emotes;
    for (final e in source) {
      add(e);
    }
  }
  if (channel != null) {
    for (final e in channel.twitchSubs) {
      add(e);
    }
    for (final (_, type) in EmoteCatalog._scopeSlots(EmoteScope.channel)) {
      for (final e in channel._listOf(EmoteScope.channel, type)) {
        add(e);
      }
    }
  }
  for (final e in personal) {
    if (hidden(e)) continue;
    final existing = best[e.code];
    if (existing != null && existing.type == EmoteType.twitch) continue;
    best[e.code] = e;
    scopeOf[e.code] = e.scope.index;
  }

  final visible = best.values.toList();
  visible.sort((a, b) => a.code.compareTo(b.code));
  return EmoteLookup(
    byCode: {for (final e in visible) e.code: e},
    suggestions: visible,
  );
}
