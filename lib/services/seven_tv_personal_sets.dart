import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/foundation.dart' show kIsWeb;

import '../emotes/emote.dart';
import '../emotes/emote_catalog.dart';
import '../models/emote_fetch_tier.dart';
import '../util/log.dart';
import 'emote_fetcher.dart';
import 'emote_meta_store.dart';
import 'seven_tv_event_client.dart';

typedef _PersistedPersonalSets = ({
  DateTime ts,
  String? viewerId,
  Map<String, List<Emote>> viewer,
  Map<String, List<Emote>> foreign,
  Map<String, List<String>> owners,
});

typedef _ViewerSetEdit = ({
  List<Emote> added,
  List<String> removedIds,
  Map<String, String> renamed,
  Map<String, String?> renamedBaseNames,
});

/// 7TV personal emote sets: the viewer's own grants and other viewers'
/// (foreign) grants learned from the socket.
///
/// Viewer sets merge everywhere for the active account; foreign sets are
/// sender-scoped, so only their owner's messages render them. Metadata only
/// (codes and URLs); image bytes stay centralized by URL in the image module,
/// so a personal emote shared with a channel set decodes once.
///
/// Persistence is a long-lived cold-start seed, not a source of truth: the
/// socket corrects the sets live.
class SevenTvPersonalSets {
  SevenTvPersonalSets({
    required this._fetcher,
    required this._metaStore,
    required this._tier,
    required bool Function(EmoteType) isProviderEnabled,
    required this._notifyChanged,
    DateTime Function()? now,
    String? Function()? viewerTwitchIdSource,
    this.onSendersChanged,
  }) : _isProviderOn = isProviderEnabled,
       _viewerIdSource = viewerTwitchIdSource,
       _now = now ?? DateTime.now;

  final EmoteFetcher _fetcher;
  final EmoteMetaStore _metaStore;
  final EmoteFetchTier Function() _tier;
  final bool Function(EmoteType) _isProviderOn;
  final void Function() _notifyChanged;

  /// Senders whose personal emotes just changed, reported after
  /// [_notifyChanged] so lookups already see the new sets. Their recent
  /// messages can then pick up emotes that arrived after they did. Mutable so
  /// the manager wires it after construction without a provider cycle.
  void Function(Set<String> twitchIds)? onSendersChanged;

  void _sendersChanged(Iterable<String>? twitchIds) {
    final ids = {...?twitchIds}..remove('');
    if (ids.isNotEmpty) onSendersChanged?.call(ids);
  }

  final DateTime Function() _now;

  /// Live account-id source, read when no explicit id was set. Wired by the
  /// app layer; null in unit tests, which set the id through the manager.
  final String? Function()? _viewerIdSource;

  // Viewer Twitch user id; personal 7TV grants are matched against it.
  String? _viewerTwitchId;

  // Owned 7TV set ids and their merged emotes (personal grants, usable in
  // every channel). Kept out of the persisted caches; rebuilt per account.
  final _personalSevenTvSetIds = <String>{};
  final _personalSevenTvSets = <String, List<Emote>>{};

  // Other viewers' personal 7TV sets, learned from the socket (chatterino7
  // parity): entitlement.create maps users to sets, emote_set.* fills the
  // contents. Sender-scoped: only that sender's messages render them. No
  // per-sender REST; unknown set contents fetch once per set id. Foreign sets
  // are sparse (seen only when their owner chats), so the 50-entry LRU below
  // needs no churn handling.
  final _foreignPersonalSetOwners = <String, Set<String>>{};
  final _foreignPersonalUserSets = <String, Set<String>>{};
  final _foreignPersonalSetContents = <String, List<Emote>>{};
  final _foreignPersonalSetInflight = <String, Future<void>>{};
  final _foreignPersonalSets = <String, EmoteLookup>{};
  // Sets announced over the socket before their contents arrive. Tracked so
  // the cap counts them, and distinguished from a filled set so a later grant
  // can still trigger the REST fill.
  final _foreignPlaceholderSets = <String>{};
  // Filled sets mapped to a user stay for the session (chatterino7 parity):
  // the socket sends each set once per connection, so a dropped set never
  // comes back until reconnect. Unmapped or still-empty sets render nothing
  // and are bounded, least-recently-touched first (touches reinsert).
  static const _maxIdleForeignSets = 50;
  // The disk seed keeps the most recently touched mapped sets.
  static const _maxPersistedForeignSets = 200;

  // Bumped on reset so an in-flight foreign fill that lands afterwards is
  // dropped instead of repopulating cleared state.
  int _generation = 0;

  // Viewer-set REST loads replay socket edits that land while they run.
  Future<void>? _viewerLoad;
  bool _viewerReconcileActive = false;
  final _viewerReconcileEdits = <String, List<_ViewerSetEdit>>{};
  final _viewerReconcileGranted = <String>{};
  final _viewerReconcileRevoked = <String>{};

  // Personal sets change rarely and the socket corrects them live, so the
  // disk copy is a long-lived cold-start seed (not a source of truth).
  static const personalSetsKey = 'emotes5_personal_sets';
  static const _personalSetsTtl = Duration(days: 30);

  // Socket grants and updates arrive in bursts; writes ride a quiet debounce.
  Timer? _saveTimer;
  bool _savePending = false;
  static const _saveDelay = Duration(seconds: 1);

  // Schedules a debounced save. Later changes ride the pending timer.
  void _scheduleSave() {
    _savePending = true;
    _saveTimer ??= Timer(_saveDelay, () {
      _saveTimer = null;
      unawaited(_flushSave());
    });
  }

  // Writes pending changes now, cancelling the debounce. Used by reset,
  // dispose, and tests.
  Future<void> _flushSave() async {
    _saveTimer?.cancel();
    _saveTimer = null;
    if (!_savePending) return;
    _savePending = false;
    await _save();
  }

  /// Viewer Twitch user id for matching personal 7TV grants. Clears viewer
  /// sets on change so the old account's emotes never leak.
  set viewerTwitchId(String? value) {
    if (viewerTwitchId == value) return;
    _viewerTwitchId = value;
    _personalSevenTvSetIds.clear();
    _personalSevenTvSets.clear();
    _notifyChanged();
  }

  String? get viewerTwitchId => _viewerTwitchId ?? _viewerIdSource?.call();

  /// Viewer personal 7TV emotes in merge order (first set wins conflicts).
  Iterable<Emote> get viewerEmotes sync* {
    for (final setEmotes in _personalSevenTvSets.values) {
      yield* setEmotes;
    }
  }

  /// The viewer's owned set ids, so their live updates can be subscribed.
  Iterable<String> get viewerSetIds => _personalSevenTvSetIds;

  /// Sender-scoped personal lookup, null when [senderTwitchId] has none.
  EmoteLookup? foreignFor(String? senderTwitchId) =>
      senderTwitchId == null ? null : _foreignPersonalSets[senderTwitchId];

  /// Bootstrap: fetch the viewer's owned 7TV sets and their emotes.
  /// Restores the persisted seed first, then refetches every set so a seed
  /// from an earlier session cannot outlive the socket's missed edits. A
  /// failed fetch keeps the seeded contents. A gap heal fetches only sets the
  /// socket named or sets with no cached contents.
  Future<void> loadViewerPersonalSevenTvSets({
    bool reconcile = false,
    Set<String> changedSetIds = const {},
  }) {
    final running = _viewerLoad;
    if (running != null) return running;
    late final Future<void> future;
    future =
        _loadViewerPersonalSevenTvSets(
          reconcile: reconcile,
          changedSetIds: changedSetIds,
        ).whenComplete(() {
          if (identical(_viewerLoad, future)) _viewerLoad = null;
        });
    _viewerLoad = future;
    return future;
  }

  Future<void> _loadViewerPersonalSevenTvSets({
    required bool reconcile,
    required Set<String> changedSetIds,
  }) async {
    // A gap heal runs after boot, so the persisted seed is already in memory.
    if (!reconcile) await loadPersisted();
    final viewerId = viewerTwitchId;
    if (viewerId == null || viewerId.isEmpty) return;
    if (_tier() == EmoteFetchTier.nothing) return;
    if (!_isProviderOn(EmoteType.sevenTv)) return;
    final generation = _generation;
    _viewerReconcileActive = true;
    _viewerReconcileEdits.clear();
    _viewerReconcileGranted.clear();
    _viewerReconcileRevoked.clear();
    try {
      List<String> setIds;
      try {
        setIds = await _fetcher.fetchSevenTvOwnedSetIds(viewerId);
      } catch (e) {
        logDebug('[SevenTvPersonalSets] personal 7TV set listing failed: $e');
        return;
      }
      // An account switch mid-load must not file the old viewer's sets under
      // the new one.
      if (viewerTwitchId != viewerId || generation != _generation) return;
      final snapshots = <String, List<Emote>>{};
      for (final setId in setIds) {
        final cached = _personalSevenTvSets[setId];
        if (reconcile &&
            !changedSetIds.contains(setId) &&
            cached != null &&
            cached.isNotEmpty) {
          continue;
        }
        List<Emote> emotes;
        try {
          emotes = await _fetcher.fetchSevenTvEmoteSet(setId);
        } catch (e) {
          logDebug('[SevenTvPersonalSets] personal 7TV set $setId failed: $e');
          continue;
        }
        if (viewerTwitchId != viewerId || generation != _generation) return;
        snapshots[setId] = emotes;
      }
      if (viewerTwitchId != viewerId || generation != _generation) return;

      // The listing is permission-gated, so it decides which sets the account
      // may still use: a lapsed subscription drops its set here. Socket
      // grants and revokes that landed mid-load override the listing.
      final nextIds = <String>{
        for (final id in setIds)
          if (!_viewerReconcileRevoked.contains(id)) id,
      }..addAll(_viewerReconcileGranted);
      final nextSets = <String, List<Emote>>{};
      var changed =
          nextIds.length != _personalSevenTvSetIds.length ||
          !nextIds.containsAll(_personalSevenTvSetIds);
      for (final id in nextIds) {
        final edits = _viewerReconcileEdits[id];
        List<Emote> contents;
        if (edits != null && edits.isNotEmpty) {
          final base =
              snapshots[id] ??
              (_viewerReconcileGranted.contains(id)
                  ? _personalSevenTvSets[id]
                  : null);
          contents = base == null ? <Emote>[] : List<Emote>.from(base);
          for (final edit in edits) {
            _applyEdits(
              contents,
              added: edit.added,
              removedIds: edit.removedIds,
              renamed: edit.renamed,
              renamedBaseNames: edit.renamedBaseNames,
            );
          }
        } else if (snapshots[id] case final snapshot?) {
          contents = snapshot;
        } else {
          contents = _personalSevenTvSets[id] ?? <Emote>[];
        }
        nextSets[id] = contents;
        if (!_sameEmotes(_personalSevenTvSets[id], contents)) changed = true;
      }
      _personalSevenTvSetIds
        ..clear()
        ..addAll(nextIds);
      _personalSevenTvSets
        ..clear()
        ..addAll(nextSets);
      if (changed) {
        _notifyChanged();
        _sendersChanged([viewerId]);
        _scheduleSave();
      }
    } finally {
      _viewerReconcileActive = false;
      _viewerReconcileEdits.clear();
      _viewerReconcileGranted.clear();
      _viewerReconcileRevoked.clear();
    }
  }

  void _recordViewerEdit(
    String setId, {
    required List<Emote> added,
    required List<String> removedIds,
    required Map<String, String> renamed,
    Map<String, String?> renamedBaseNames = const {},
  }) {
    if (!_viewerReconcileActive) return;
    (_viewerReconcileEdits[setId] ??= <_ViewerSetEdit>[]).add((
      added: List.of(added),
      removedIds: List.of(removedIds),
      renamed: Map.of(renamed),
      renamedBaseNames: Map.of(renamedBaseNames),
    ));
  }

  /// Live personal 7TV grant/revoke from the entitlement stream. The
  /// viewer's own EMOTE_SET events feed the personal merge; everyone else's
  /// feed the socket-first foreign discovery (chatterino7 parity, no
  /// per-sender REST).
  Future<void> applyEntitlement(SevenTvEntitlementEvent event) async {
    if (event.cosmeticKind != 'EMOTE_SET') return;
    final viewerId = viewerTwitchId;
    if (viewerId == null || !event.twitchUserIds.contains(viewerId)) {
      if (event.kind == 'entitlement.delete') {
        dropForeignGrant(event.twitchUserIds, event.cosmeticId);
      } else {
        await trackForeignGrant(event.twitchUserIds, event.cosmeticId);
      }
      return;
    }
    if (event.kind == 'entitlement.delete') {
      _viewerReconcileRevoked.add(event.cosmeticId);
    } else {
      _viewerReconcileGranted.add(event.cosmeticId);
    }
    if (_tier() == EmoteFetchTier.nothing) return;
    if (!_isProviderOn(EmoteType.sevenTv)) return;
    if (event.kind == 'entitlement.delete') {
      final hadSet = _personalSevenTvSetIds.remove(event.cosmeticId);
      final hadEmotes = _personalSevenTvSets.remove(event.cosmeticId) != null;
      if (hadSet || hadEmotes) {
        _notifyChanged();
        _scheduleSave();
      }
      return;
    }
    if (_personalSevenTvSetIds.contains(event.cosmeticId)) return;
    List<Emote> emotes;
    try {
      emotes = await _fetcher.fetchSevenTvEmoteSet(event.cosmeticId);
    } catch (e) {
      logDebug('[SevenTvPersonalSets] personal 7TV grant fetch failed: $e');
      return;
    }
    if (viewerTwitchId != viewerId) return;
    _personalSevenTvSetIds.add(event.cosmeticId);
    _personalSevenTvSets[event.cosmeticId] = emotes;
    _notifyChanged();
    _sendersChanged([viewerId]);
    _scheduleSave();
  }

  /// Maps foreign users to a personal set from a socket entitlement grant.
  /// Unknown set contents fetch once per set id (shared by all owners).
  Future<void> trackForeignGrant(
    Iterable<String> userTwitchIds,
    String setId,
  ) async {
    if (setId.isEmpty) return;
    var mappingChanged = false;
    for (final userId in userTwitchIds) {
      if (userId.isEmpty) continue;
      // The viewer's own grants live in the viewer sets, never here.
      if (userId == viewerTwitchId) continue;
      if (_foreignPersonalUserSets.putIfAbsent(userId, () => {}).add(setId)) {
        mappingChanged = true;
      }
      _foreignPersonalSetOwners.putIfAbsent(setId, () => {}).add(userId);
    }
    _touchForeignSet(setId);
    if (_foreignPersonalSetContents.containsKey(setId) &&
        !_foreignPlaceholderSets.contains(setId)) {
      if (mappingChanged) {
        _rebuildForeignUsers(setId);
        _notifyChanged();
        _sendersChanged(userTwitchIds);
      }
      return;
    }
    if (mappingChanged) _rebuildForeignUsers(setId);
    // The placeholder ties the mapping to a capped entry, so a fill that
    // fails, comes back empty, or never runs still evicts with the set.
    trackSet(setId);
    await _fillForeignSet(setId);
    _scheduleSave();
  }

  /// Drops a foreign user's personal-set grant (entitlement.delete).
  void dropForeignGrant(Iterable<String> userTwitchIds, String setId) {
    if (setId.isEmpty) return;
    var changed = false;
    for (final userId in userTwitchIds) {
      final sets = _foreignPersonalUserSets[userId];
      if (sets == null) continue;
      if (sets.remove(setId)) changed = true;
      if (sets.isEmpty) {
        _foreignPersonalUserSets.remove(userId);
        _foreignPersonalSets.remove(userId);
      } else {
        _rebuildForeignUser(userId);
      }
    }
    final owners = _foreignPersonalSetOwners[setId];
    if (owners != null) {
      owners.removeAll(userTwitchIds);
      if (owners.isEmpty) {
        _foreignPersonalSetOwners.remove(setId);
        _foreignPersonalSetContents.remove(setId);
        _foreignPlaceholderSets.remove(setId);
      }
    }
    if (changed) {
      _notifyChanged();
      _scheduleSave();
    }
  }

  // Marks a live set recently used. Placeholders stay put; only live sets
  // move, so untouched empties are evicted first.
  void _touchForeignSet(String setId) {
    final contents = _foreignPersonalSetContents[setId];
    if (contents == null || contents.isEmpty) return;
    _foreignPersonalSetContents.remove(setId);
    _foreignPersonalSetContents[setId] = contents;
  }

  // Drops a set nobody references (revoked or over the cap).
  void _evictForeignSet(String setId) {
    _foreignPersonalSetOwners.remove(setId);
    _foreignPersonalSetContents.remove(setId);
    _foreignPlaceholderSets.remove(setId);
    for (final userId in _foreignPersonalUserSets.keys.toList()) {
      final sets = _foreignPersonalUserSets[userId];
      if (sets == null) continue;
      if (!sets.remove(setId)) continue;
      if (sets.isEmpty) {
        _foreignPersonalUserSets.remove(userId);
        _foreignPersonalSets.remove(userId);
      } else {
        _rebuildForeignUser(userId);
      }
    }
  }

  // Shared insert for placeholders and filled sets: reinserts (recency) and
  // evicts idle sets (unmapped or empty) down to their cap. Filled, mapped
  // sets are never evicted.
  void _putForeignSet(String setId, List<Emote> contents) {
    _foreignPersonalSetContents.remove(setId);
    _foreignPersonalSetContents[setId] = contents;
    final idle = [
      for (final MapEntry(key: id, value: emotes)
          in _foreignPersonalSetContents.entries)
        if (emotes.isEmpty || _foreignPersonalSetOwners[id]?.isNotEmpty != true)
          id,
    ];
    for (var i = 0; i < idle.length - _maxIdleForeignSets; i++) {
      _evictForeignSet(idle[i]);
    }
  }

  /// Placeholder for a personal set announced over the socket whose contents
  /// arrive via later emote_set.update dispatches.
  void trackSet(String setId) {
    if (setId.isEmpty) return;
    if (_foreignPersonalSetContents.containsKey(setId)) return;
    _foreignPlaceholderSets.add(setId);
    _putForeignSet(setId, <Emote>[]);
  }

  /// Applies a socket emote_set.update to a tracked foreign personal set.
  /// Unknown sets are ignored: without a grant mapping the contents render
  /// for nobody.
  void applyForeignSetUpdate({
    required String setId,
    required List<Emote> added,
    required List<String> removedIds,
    required Map<String, String> renamed,
    Map<String, String?> renamedBaseNames = const {},
  }) {
    final contents = _foreignPersonalSetContents[setId];
    if (contents == null) return;
    if (!_applyEdits(
      contents,
      added: added,
      removedIds: removedIds,
      renamed: renamed,
      renamedBaseNames: renamedBaseNames,
    )) {
      return;
    }
    _foreignPlaceholderSets.remove(setId);
    _touchForeignSet(setId);
    _rebuildForeignUsers(setId);
    _notifyChanged();
    _sendersChanged(_foreignPersonalSetOwners[setId]);
    _scheduleSave();
  }

  /// Whether [setId] is one of the viewer's own personal sets.
  bool isViewerSet(String setId) => _personalSevenTvSetIds.contains(setId);

  /// Applies a socket emote_set.update to one of the viewer's own personal
  /// sets. Only loaded sets change: an unknown id has no baseline to edit.
  void applyViewerSetUpdate({
    required String setId,
    required List<Emote> added,
    required List<String> removedIds,
    required Map<String, String> renamed,
    Map<String, String?> renamedBaseNames = const {},
  }) {
    _recordViewerEdit(
      setId,
      added: added,
      removedIds: removedIds,
      renamed: renamed,
      renamedBaseNames: renamedBaseNames,
    );
    final contents = _personalSevenTvSets[setId];
    if (contents == null) return;
    if (!_applyEdits(
      contents,
      added: added,
      removedIds: removedIds,
      renamed: renamed,
      renamedBaseNames: renamedBaseNames,
    )) {
      return;
    }
    _notifyChanged();
    final viewerId = viewerTwitchId;
    if (viewerId != null) _sendersChanged([viewerId]);
    _scheduleSave();
  }

  // Mutates [contents] in place and reports whether anything changed.
  bool _applyEdits(
    List<Emote> contents, {
    required List<Emote> added,
    required List<String> removedIds,
    required Map<String, String> renamed,
    Map<String, String?> renamedBaseNames = const {},
  }) {
    var changed = false;
    if (removedIds.isNotEmpty) {
      final ids = removedIds.toSet();
      final before = contents.length;
      contents.removeWhere((e) => ids.contains(e.id));
      changed = changed || contents.length != before;
    }
    for (final entry in renamed.entries) {
      final idx = contents.indexWhere((e) => e.id == entry.key);
      if (idx < 0) continue;
      var renamedEmote = contents[idx].copyWith(code: entry.value);
      if (renamedBaseNames.containsKey(entry.key)) {
        renamedEmote = renamedEmote.withSevenTvBaseName(
          renamedBaseNames[entry.key],
        );
      }
      contents[idx] = renamedEmote;
      changed = true;
    }
    for (final e in added) {
      if (contents.any((x) => x.id == e.id)) continue;
      contents.add(e);
      changed = true;
    }
    return changed;
  }

  // Same ids and codes in the same order: a refetch can be skipped as a
  // change when only image metadata moved.
  static bool _sameEmotes(List<Emote>? a, List<Emote> b) {
    if (a == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].id != b[i].id || a[i].code != b[i].code) return false;
    }
    return true;
  }

  /// One-time REST fill for a socket-announced set. Once per set id, shared
  /// by all owners; failures stay uncached so a later grant retries.
  Future<void> _fillForeignSet(String setId) async {
    final filled =
        _foreignPersonalSetContents.containsKey(setId) &&
        !_foreignPlaceholderSets.contains(setId);
    if (filled) return;
    if (_tier() == EmoteFetchTier.nothing) return;
    if (!_isProviderOn(EmoteType.sevenTv)) return;
    if (_foreignPersonalSetInflight.containsKey(setId)) return;
    final generation = _generation;
    final future = () async {
      List<Emote> fetched;
      try {
        fetched = await _fetcher.fetchSevenTvEmoteSet(setId);
      } catch (e) {
        logDebug('[SevenTvPersonalSets] foreign 7TV set $setId failed: $e');
        return;
      }
      // A reset cleared this state while the fetch was in flight.
      if (generation != _generation) return;
      if (fetched.isEmpty) return;
      _foreignPlaceholderSets.remove(setId);
      _putForeignSet(setId, fetched);
      _rebuildForeignUsers(setId);
      _notifyChanged();
      _sendersChanged(_foreignPersonalSetOwners[setId]);
    }();
    _foreignPersonalSetInflight[setId] = future;
    try {
      await future;
    } finally {
      if (identical(_foreignPersonalSetInflight[setId], future)) {
        _foreignPersonalSetInflight.remove(setId);
      }
    }
  }

  void _rebuildForeignUsers(String setId) {
    final owners = _foreignPersonalSetOwners[setId];
    if (owners == null) return;
    for (final userId in owners) {
      _rebuildForeignUser(userId);
    }
  }

  void _rebuildForeignUser(String userId) {
    final setIds = _foreignPersonalUserSets[userId];
    if (setIds == null || setIds.isEmpty) {
      _foreignPersonalSets.remove(userId);
      return;
    }
    final merged = <String, Emote>{};
    for (final id in setIds) {
      for (final e in _foreignPersonalSetContents[id] ?? const <Emote>[]) {
        merged.putIfAbsent(e.code, () => e);
      }
    }
    if (merged.isEmpty) {
      _foreignPersonalSets.remove(userId);
    } else {
      final suggestions = merged.values.toList()
        ..sort((a, b) => a.code.compareTo(b.code));
      _foreignPersonalSets[userId] = EmoteLookup(
        byCode: merged,
        suggestions: suggestions,
      );
    }
  }

  Future<void> flushForTest() => _flushSave();

  static Future<T> _offIsolate<T>(FutureOr<T> Function() action) =>
      kIsWeb ? Future.sync(action) : Isolate.run(action);

  int get foreignSetCount => _foreignPersonalSetContents.length;

  int get foreignUserCount => _foreignPersonalUserSets.length;

  /// Clears viewer and foreign personal state (account switch) and emits,
  /// so no caller can serve a stale merge built from dropped sets.
  void reset() {
    // Persist pending changes before dropping state.
    unawaited(_flushSave());
    _generation++;
    _viewerLoad = null;
    _viewerReconcileActive = false;
    _viewerReconcileEdits.clear();
    _viewerReconcileGranted.clear();
    _viewerReconcileRevoked.clear();
    _personalSevenTvSetIds.clear();
    _personalSevenTvSets.clear();
    _foreignPersonalSetOwners.clear();
    _foreignPersonalUserSets.clear();
    _foreignPersonalSetContents.clear();
    _foreignPersonalSetInflight.clear();
    _foreignPlaceholderSets.clear();
    _foreignPersonalSets.clear();
    _notifyChanged();
  }

  /// Writes any pending personal-set changes and stops the debounce.
  void dispose() {
    unawaited(_flushSave());
  }

  Future<void> _save() async {
    try {
      final viewer = <String, List<Emote>>{};
      for (final id in _personalSevenTvSetIds) {
        final emotes = _personalSevenTvSets[id];
        if (emotes == null || emotes.isEmpty) continue;
        viewer[id] = emotes;
      }
      final foreign = <String, List<Emote>>{};
      final owners = <String, List<String>>{};
      final entries = _foreignPersonalSetContents.entries.toList();
      final newest = entries.length > _maxPersistedForeignSets
          ? entries.sublist(entries.length - _maxPersistedForeignSets)
          : entries;
      for (final entry in newest) {
        if (entry.value.isEmpty) continue;
        final setOwners = _foreignPersonalSetOwners[entry.key];
        if (setOwners == null || setOwners.isEmpty) continue;
        foreign[entry.key] = entry.value;
        owners[entry.key] = setOwners.toList();
      }
      if (viewer.isEmpty && foreign.isEmpty) {
        await _metaStore.delete(personalSetsKey);
        return;
      }
      final timestamp = _now().toIso8601String();
      final viewerId = viewerTwitchId;
      final raw = await _offIsolate(
        () => _encodePersisted(
          timestamp: timestamp,
          viewerId: viewerId,
          viewer: viewer,
          foreign: foreign,
          owners: owners,
        ),
      );
      await _metaStore.write(personalSetsKey, raw);
    } catch (_) {
      logDebug('[SevenTvPersonalSets] failed to save personal sets');
    }
  }

  static String _encodePersisted({
    required String timestamp,
    required String? viewerId,
    required Map<String, List<Emote>> viewer,
    required Map<String, List<Emote>> foreign,
    required Map<String, List<String>> owners,
  }) => jsonEncode({
    'ts': timestamp,
    'viewerId': viewerId,
    'viewer': {
      for (final entry in viewer.entries)
        entry.key: entry.value.map((e) => e.toJson()).toList(),
    },
    'foreignOwners': owners,
    'foreign': {
      for (final entry in foreign.entries)
        entry.key: entry.value.map((e) => e.toJson()).toList(),
    },
  });

  /// Restores persisted personal sets. Viewer sets apply only to the matching
  /// account; foreign sets apply to everyone. Never overwrites live data:
  /// only unknown set ids are filled.
  Future<void> loadPersisted() async {
    try {
      final raw = await _metaStore.read(personalSetsKey);
      if (raw == null) return;
      final data = await _offIsolate(() => _decodePersisted(raw));
      if (data == null) {
        logDebug('[SevenTvPersonalSets] failed to load personal sets');
        return;
      }
      final ts = data.ts;
      if (_now().difference(ts) > _personalSetsTtl) {
        await _metaStore.delete(personalSetsKey);
        return;
      }
      var changed = false;
      final viewerId = viewerTwitchId;
      if (viewerId != null && data.viewerId == viewerId) {
        for (final entry in data.viewer.entries) {
          if (_personalSevenTvSetIds.contains(entry.key)) continue;
          if (entry.value.isEmpty) continue;
          _personalSevenTvSetIds.add(entry.key);
          _personalSevenTvSets[entry.key] = entry.value;
          changed = true;
        }
      }
      for (final entry in data.foreign.entries) {
        final placeholder = _foreignPlaceholderSets.contains(entry.key);
        if (_foreignPersonalSetContents.containsKey(entry.key) &&
            !placeholder) {
          continue;
        }
        if (entry.value.isEmpty) continue;
        final setOwners = (data.owners[entry.key] ?? const <String>[])
            .where((u) => u.isNotEmpty && u != viewerId)
            .toSet();
        if (setOwners.isEmpty) continue;
        _foreignPlaceholderSets.remove(entry.key);
        _foreignPersonalSetContents[entry.key] = entry.value;
        _foreignPersonalSetOwners[entry.key] = setOwners;
        for (final userId in setOwners) {
          _foreignPersonalUserSets.putIfAbsent(userId, () => {}).add(entry.key);
        }
        _rebuildForeignUsers(entry.key);
        changed = true;
      }
      if (changed) _notifyChanged();
    } catch (_) {
      logDebug('[SevenTvPersonalSets] failed to load personal sets');
    }
  }

  static _PersistedPersonalSets? _decodePersisted(String raw) {
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final ts = DateTime.tryParse(data['ts'] as String? ?? '');
      if (ts == null) return null;
      return (
        ts: ts,
        viewerId: data['viewerId'] as String?,
        viewer: _decodeSets(data['viewer']),
        foreign: _decodeSets(data['foreign']),
        owners: {
          for (final entry
              in (data['foreignOwners'] as Map<String, dynamic>? ?? {}).entries)
            entry.key: (entry.value as List<dynamic>? ?? const [])
                .whereType<String>()
                .toList(),
        },
      );
    } catch (_) {
      return null;
    }
  }

  static Map<String, List<Emote>> _decodeSets(Object? raw) {
    if (raw is! Map<String, dynamic>) return {};
    return {
      for (final entry in raw.entries)
        if (_decodeEmoteList(entry.value) case final emotes
            when emotes.isNotEmpty)
          entry.key: emotes,
    };
  }

  static List<Emote> _decodeEmoteList(Object? raw) {
    final out = <Emote>[];
    if (raw is! List<dynamic>) return out;
    for (final item in raw) {
      try {
        if (item is Map<String, dynamic>) {
          out.add(Emote.fromJson(item));
        }
      } catch (e) {
        logDebug('[SevenTvPersonalSets] skipping malformed emote: $e');
      }
    }
    return out;
  }
}
