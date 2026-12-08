import 'package:flutter/foundation.dart';

import '../../models/twitch_message.dart';
import 'messages.dart' show TruncateExemptions;

/// One tracked reply thread: the pinned root (null when the root was never
/// seen) plus replies still present in the channel buffer.
class ThreadEntry {
  TwitchMessage? root;
  DateTime lastActivity = DateTime.now();
  final List<TwitchMessage> replies = [];
  // Reply ids mirror [replies] so dedupe is O(1) even when a saved root keeps
  // its reply list growing for the whole session.
  final Set<String> _replyIds = {};

  bool hasMessage(String messageId) => root?.messageId == messageId || _replyIds.contains(messageId);

  bool holdsReply(String id) => _replyIds.contains(id);

  void addReply(TwitchMessage msg) {
    replies.add(msg);
    final id = msg.messageId;
    if (id != null) _replyIds.add(id);
  }

  void removeReply(TwitchMessage msg) {
    final id = msg.messageId;
    replies.removeWhere((r) {
      final match = identical(r, msg) || (id != null && r.messageId == id);
      if (match && r.messageId != null) _replyIds.remove(r.messageId);
      return match;
    });
  }
}

/// Read-only summary of one tracked thread for the threads dashboard.
class ThreadSummary {
  final String rootId;
  final TwitchMessage? root;
  final DateTime lastActivity;
  final int replyCount;

  /// The root's author and text from the archive, when no row holds it.
  final String previewAuthor;
  final String previewText;

  const ThreadSummary({
    required this.rootId,
    required this.root,
    required this.lastActivity,
    required this.replyCount,
    this.previewAuthor = '',
    this.previewText = '',
  });
}

/// Per-channel reply index. Tracks at most 64 unsaved threads; saved and
/// on-screen holds are exempt; evicted replies decay out.
class Threads {
  Threads({DateTime Function()? now}) : now = now ?? DateTime.now;

  final DateTime Function() now;

  static const maxTrackedThreads = 64;

  final Map<String, ThreadEntry> _threads = {};

  final Set<String> _savedRootIds = {};
  final Set<String> _pinnedMessageIds = {};

  /// Bumped when the index gains, merges, or drops a thread row. The channel
  /// verb bumps `Messages.version` before the index runs, so thread views
  /// observe this instead of reading the index too early.
  final ValueNotifier<int> version = ValueNotifier(0);

  int _batchDepth = 0;
  bool _batchDirty = false;

  /// Runs [work] while holding [version]: per-row index laws still run in
  /// order, but listeners hear a single bump for the burst.
  void batch(void Function() work) {
    _batchDepth++;
    try {
      work();
    } finally {
      if (--_batchDepth == 0 && _batchDirty) {
        _batchDirty = false;
        version.value++;
      }
    }
  }

  int get length => _threads.length;

  TruncateExemptions get exemptions =>
      TruncateExemptions(savedRootIds: Set.of(_savedRootIds), pinnedMessageIds: Set.of(_pinnedMessageIds));

  void pin(String messageId) {
    _pinnedMessageIds.add(messageId);
  }

  void clearPinned() {
    _pinnedMessageIds.clear();
  }

  /// Syncs the per-channel saved view from global `$channel:$rootId` keys.
  void syncSavedKeys(String channel, Set<String> globalKeys) {
    final prefix = '$channel:';
    final next = <String>{};
    for (final k in globalKeys) {
      if (k.startsWith(prefix)) next.add(k.substring(prefix.length));
    }
    if (next.length == _savedRootIds.length && next.containsAll(_savedRootIds)) {
      return;
    }
    _savedRootIds
      ..clear()
      ..addAll(next);
  }

  /// [own] marks the account's own echo, whose missing parent may resolve to
  /// the open thread's pinned root.
  void index(Iterable<TwitchMessage> msgs, {TwitchMessage? Function(String rootId)? lookupRoot, bool own = false}) {
    var changed = false;
    for (final msg in msgs) {
      if (_indexOne(msg, lookupRoot, own)) changed = true;
    }
    if (!changed) return;
    _enforceCap();
    _bump();
  }

  /// Live path for one message: avoids wrapping it in a list per arrival.
  void indexOne(TwitchMessage msg, {TwitchMessage? Function(String rootId)? lookupRoot, bool own = false}) {
    if (!_indexOne(msg, lookupRoot, own)) return;
    _enforceCap();
    _bump();
  }

  bool _indexOne(TwitchMessage msg, TwitchMessage? Function(String rootId)? lookupRoot, bool own) {
    final id = msg.messageId;
    if (id == null || msg.isSystem) return false;
    final rootId = _resolveRootId(msg, lookupRoot, own);

    if (rootId == null || rootId == id) {
      final entry = _threads[id];
      if (entry != null && entry.root == null && !msg.isSystem) {
        entry.root = msg;
        return true;
      } else if (entry != null && entry.root != null) {
        final root = entry.root!;
        var changed = false;
        if (msg.deleted && !root.deleted) {
          root.deleted = true;
          changed = true;
        }
        if (root.text != msg.text && msg.text.isNotEmpty) {
          root.text = msg.text;
          // Tokens baked for the old text no longer match its spans. Leave
          // partial so the next catalog commit reparses them.
          root.emoteTokens = null;
          root.emotesPartial = true;
          changed = true;
        }
        return changed;
      }
      return false;
    }

    final entry = _threads.putIfAbsent(rootId, () => ThreadEntry()..lastActivity = now());
    if (entry.hasMessage(id)) return false;
    entry.lastActivity = now();
    entry.root ??= lookupRoot?.call(rootId);
    entry.addReply(msg);
    return true;
  }

  /// The root a reply belongs to. An explicit root wins. A row that only
  /// carries its parent walks the parent chain through the channel buffer,
  /// matching [threadKeyFor], so live indexing and the thread panel agree.
  String? _resolveRootId(TwitchMessage msg, TwitchMessage? Function(String rootId)? lookupRoot, bool own) {
    final explicit = msg.replyThreadRootId;
    final parentId = msg.replyToParentId;
    // The codec falls back to the parent when Twitch omits the thread tag.
    // Only an explicit root different from the parent is authoritative.
    if (explicit != null && explicit != parentId) return explicit;

    if (parentId == null) return explicit;
    var current = parentId;
    final seen = <String>{};
    while (seen.add(current)) {
      // A pinned or saved root is authoritative even if it has a parent.
      if (_pinnedMessageIds.contains(current) || _savedRootIds.contains(current)) {
        return current;
      }
      final parent = lookupRoot?.call(current);
      if (parent == null) return _rootOutsideBuffer(current, own: own);
      final next = parent.replyToParentId;
      if (next == null) return parent.messageId ?? current;
      current = next;
    }
    return current;
  }

  /// A parent the buffer no longer holds: a reply the index still tracks names
  /// its thread; an own echo falls back to the open thread's pinned root.
  String _rootOutsideBuffer(String messageId, {required bool own}) {
    for (final entry in _threads.entries) {
      if (entry.value.hasMessage(messageId)) return entry.key;
    }
    if (own && _pinnedMessageIds.length == 1) return _pinnedMessageIds.first;
    return messageId;
  }

  /// Drops the oldest unheld threads over the cap. Returns true when any
  /// entry went.
  bool _enforceCap() {
    if (_threads.length <= maxTrackedThreads) return false;
    var dropped = false;
    while (true) {
      final unsaved = _threads.entries.where((e) => !_savedRootIds.contains(e.key) && !_isHeld(e.key)).toList();
      if (unsaved.length <= maxTrackedThreads) break;
      unsaved.sort((a, b) => a.value.lastActivity.compareTo(b.value.lastActivity));
      _threads.remove(unsaved.first.key);
      dropped = true;
    }
    return dropped;
  }

  bool _isHeld(String rootId) {
    if (_pinnedMessageIds.contains(rootId)) return true;
    final entry = _threads[rootId];
    if (entry == null) return false;
    if (entry.root?.messageId != null && _pinnedMessageIds.contains(entry.root!.messageId!)) {
      return true;
    }
    return entry.replies.any((r) => r.messageId != null && _pinnedMessageIds.contains(r.messageId!));
  }

  List<TwitchMessage>? threadFor(String rootId) {
    final entry = _threads[rootId];
    if (entry == null) return null;
    return [if (entry.root != null) entry.root!, ...entry.replies];
  }

  List<ThreadSummary> activeThreads() {
    if (_threads.isEmpty) return const [];
    final out = <ThreadSummary>[];
    for (final e in _threads.entries) {
      if (e.value.replies.length <= 2) continue;
      out.add(
        ThreadSummary(
          rootId: e.key,
          root: e.value.root,
          lastActivity: e.value.lastActivity,
          replyCount: e.value.replies.length,
        ),
      );
    }
    out.sort((a, b) => b.lastActivity.compareTo(a.lastActivity));
    return out;
  }

  void decay(Iterable<TwitchMessage> evicted) {
    if (_threads.isEmpty) return;
    var changed = false;
    final heldCache = <String, bool>{};
    for (final msg in evicted) {
      final id = msg.messageId;
      if (id == null) continue;
      // A nested reply carries its parent in replyThreadRootId, while the
      // index files it under the walked thread root. Find the entry that
      // actually holds the reply so an evicted row is released.
      final direct = _threads[msg.replyThreadRootId];
      ThreadEntry? entry;
      String? rootId;
      if (direct != null && direct.holdsReply(id)) {
        entry = direct;
        rootId = msg.replyThreadRootId;
      } else {
        for (final candidate in _threads.entries) {
          if (candidate.value.holdsReply(id)) {
            entry = candidate.value;
            rootId = candidate.key;
            break;
          }
        }
      }
      if (entry == null || rootId == null) continue;
      final root = rootId;
      if (_savedRootIds.contains(root)) continue;
      final held = heldCache.putIfAbsent(root, () => _isHeld(root));
      if (held) continue;
      final before = entry.replies.length;
      entry.removeReply(msg);
      if (entry.replies.length != before) changed = true;
      if (entry.replies.isEmpty && entry.root == null) {
        _threads.remove(root);
        changed = true;
      }
    }
    if (changed) _bump();
  }

  void _bump() {
    if (_batchDepth > 0) {
      _batchDirty = true;
    } else {
      version.value++;
    }
  }

  void dispose() {
    version.dispose();
    _threads.clear();
    _savedRootIds.clear();
    _pinnedMessageIds.clear();
  }
}
