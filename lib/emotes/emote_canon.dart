import 'emote.dart';

/// One definition object per emote at a time, shared by the live catalogs,
/// history lookups, archive reads and baked tokens.
///
/// Values are weak references, so the cache never keeps a definition alive
/// by itself. A lookup finds the live instance while anything still holds
/// it, and misses once it has been collected. Callers with an older
/// definition (a history observation, a stored archive def) reuse the live
/// instance only when it is equivalent, and keep their own parse otherwise,
/// so old rows keep rendering what was stored.
///
/// Keys namespace provider, id, code and scope. Provider matters because id
/// formats overlap across providers (Twitch and FFZ both use bare numbers,
/// BTTV and 7TV both use 24 hex chars). Code matters because a rename keeps
/// the id while the token text changes. Scope matters because the merge
/// ranks channel above global, so a shared instance must carry the scope it
/// was read for.
class EmoteCanon {
  static final Map<String, WeakReference<Emote>> _entries = {};

  /// Upper bound on keys. Dead keys do not pin anything, but they still cost
  /// a map slot, so an overflow first sweeps the collected ones and then
  /// drops the stalest keys. Dropping a live key is harmless: the next parse
  /// simply registers it again.
  static const int maxEntries = 32768;

  /// Stable key of [e]'s definition. Never split it: codes may hold colons.
  static String keyOf(Emote e) => '${e.type.name}:${e.id}:${e.code}:${e.scope.name}';

  /// True when [a] and [b] render and resolve the same. Compares the fields
  /// directly, never through JSON. The creation time is skipped: it only
  /// orders suggestions and is stable per id in practice.
  static bool equivalent(Emote a, Emote b) {
    if (identical(a, b)) return true;
    if (a.id != b.id ||
        a.code != b.code ||
        a.scope != b.scope ||
        a.smallUrl != b.smallUrl ||
        a.mediumUrl != b.mediumUrl ||
        a.largeUrl != b.largeUrl ||
        a.isAnimated != b.isAnimated ||
        a.isZeroWidth != b.isZeroWidth) {
      return false;
    }
    return _sameMeta(a.meta, b.meta);
  }

  static bool _sameMeta(EmoteMeta a, EmoteMeta b) {
    if (a.runtimeType != b.runtimeType) return false;
    return switch (a) {
      TwitchMeta m =>
        b is TwitchMeta &&
            m.kind == b.kind &&
            m.subTier == b.subTier &&
            m.ownerChannel == b.ownerChannel &&
            m.ownerId == b.ownerId &&
            m.hypeTrain == b.hypeTrain,
      BttvMeta m =>
        b is BttvMeta &&
            m.relativeScale == b.relativeScale &&
            m.aspectRatio == b.aspectRatio &&
            m.sizeKnown == b.sizeKnown,
      FfzMeta m =>
        b is FfzMeta &&
            m.ownerChannel == b.ownerChannel &&
            m.effects == b.effects &&
            m.relativeScale == b.relativeScale &&
            m.aspectRatio == b.aspectRatio &&
            m.sizeKnown == b.sizeKnown,
      SevenTvMeta m =>
        b is SevenTvMeta &&
            m.creator == b.creator &&
            m.baseName == b.baseName &&
            m.unlisted == b.unlisted &&
            m.personalUse == b.personalUse &&
            m.relativeScale == b.relativeScale &&
            m.aspectRatio == b.aspectRatio,
    };
  }

  /// The live instance equivalent to [probe], or null when none is held or
  /// the held one differs. Never stores: historical parses probe but keep
  /// their own object on a miss, so stale art never replaces live art here.
  static Emote? find(Emote probe) {
    if (probe.id.isEmpty) return null;
    final key = keyOf(probe);
    final ref = _entries[key];
    final held = ref?.target;
    if (held == null || !equivalent(held, probe)) return null;
    _touch(key, ref!);
    return held;
  }

  /// The shared instance for [e]'s definition. An equivalent live instance
  /// wins. Otherwise [e] becomes the shared one, deliberately replacing a
  /// held definition that genuinely differs.
  static Emote intern(Emote e) {
    if (e.id.isEmpty) return e;
    final key = keyOf(e);
    final ref = _entries[key];
    final held = ref?.target;
    if (held != null) {
      if (equivalent(held, e)) {
        _touch(key, ref!);
        return held;
      }
    } else {
      _entries.remove(key);
    }
    _entries[key] = WeakReference(e);
    _evictOverflow();
    return e;
  }

  /// Moves [key] to the recent end in constant time. Reading
  /// `_entries.keys.last` to test recency walks every key, which made each
  /// archive or history parse scan the whole table.
  static void _touch(String key, WeakReference<Emote> ref) {
    _entries.remove(key);
    _entries[key] = ref;
  }

  /// Keys inserted past the cap before the next sweep. Evicting on every
  /// insert made a catalog commit scan the whole table per emote, which
  /// stalled the UI thread for hundreds of milliseconds.
  static const int _overflowSlack = 2048;

  static void _evictOverflow() {
    if (_entries.length <= maxEntries + _overflowSlack) return;
    _entries.removeWhere((_, ref) => ref.target == null);
    final excess = _entries.length - maxEntries;
    if (excess > 0) {
      for (final key in _entries.keys.take(excess).toList()) {
        _entries.remove(key);
      }
    }
  }

  /// Drops [probe]'s key. Tests use it to stand in for a collected entry,
  /// which the VM only reaches on its own schedule. Live objects stay alive
  /// through their other holders.
  static void evict(Emote probe) {
    _entries.remove(keyOf(probe));
  }

  /// Drops every key. Tests use it to isolate cases from each other.
  static void clear() => _entries.clear();
}
