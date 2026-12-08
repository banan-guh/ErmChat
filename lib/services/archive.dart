import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path_provider/path_provider.dart';

import '../archive/archive_row.dart';
import '../util/log.dart';
import '../util/prefs.dart';
import '../util/settings.dart';
import 'archive_reader.dart';
import 'archive_store.dart';
import 'archive_writer.dart';
import 'set_history.dart';
import 'fake_chat_feed.dart';

/// The history archive: one SQLite store with its writer and reader. The
/// store opens lazily on first use; if it cannot open (for example after a
/// downgrade) the archive logs once and acts empty, and chat is unaffected.
class Archive {
  Archive(this.store, {this.createTimer = Timer.new}) : writer = ArchiveWriter(store), sets = SetHistory(store) {
    reader = ArchiveReader(store, unsealed: writer.unsealed, sets: sets);
  }

  /// Waits between retries of a write that found the database locked. Tests
  /// fire the retries by hand instead of waiting.
  final Timer Function(Duration, void Function()) createTimer;

  /// The shared store; null once resolved when it could not open. Saved
  /// threads persist through it.
  final Future<ArchiveStore?> store;

  /// The store open started at boot, handed to the first [inAppSupport].
  static Future<ArchiveStore?>? _warmStore;

  /// Starts the default store open so it overlaps startup. The first
  /// [inAppSupport] adopts the result instead of opening again.
  static void warmDefault() => _warmStore ??= _openDefault();

  /// Opens `archive.db` in the app support directory.
  factory Archive.inAppSupport() {
    final warm = _warmStore;
    _warmStore = null;
    return Archive(warm ?? _openDefault());
  }

  final ArchiveWriter writer;
  late final ArchiveReader reader;

  /// The emote and badge sets over time, which reads draw rows with.
  final SetHistory sets;

  /// Where [Archive.inAppSupport] keeps its database.
  static Future<String> defaultPath() async {
    final dir = await getApplicationSupportDirectory();
    return '${dir.path}${Platform.pathSeparator}archive.db';
  }

  /// How long the store may take to open. Opening waits on the platform's
  /// reply, and a hot restart can lose that reply, leaving the future pending
  /// forever and every read hanging. Past this the archive stays off for the
  /// session rather than hanging chat history.
  static const openTimeout = Duration(seconds: 30);

  /// An open slower than this logs, so a stall leaves a trace before the
  /// timeout hides it.
  static const _slowOpen = Duration(seconds: 5);

  static Future<ArchiveStore?> _openDefault() async {
    final sw = Stopwatch()..start();
    Future<ArchiveStore?> open() async {
      try {
        // The open prunes once, so the chosen limits apply before it.
        await Prefs.load();
        final prefsMs = sw.elapsedMilliseconds;
        ArchiveStore.retention = Duration(days: Settings.archiveRetentionDays.value);
        ArchiveStore.channelCapBytes = capBytes(Settings.archiveChannelCapMb.value);
        final path = await defaultPath();
        final pathMs = sw.elapsedMilliseconds;
        final store = await openShared(path, () => ArchiveStore.open(path));
        final total = sw.elapsedMilliseconds;
        logDebug(
          '[Archive] opened in ${total}ms '
          '(prefs $prefsMs, path ${pathMs - prefsMs}, db ${total - pathMs})',
          persist: total >= _slowOpen.inMilliseconds,
        );
        return store;
      } catch (e) {
        logDebug('[Archive] open failed: $e');
        return null;
      }
    }

    final opening = open();
    return withOpenTimeout(opening);
  }

  /// In-flight opens by path. Two engines racing open (activity recreated
  /// while the first setup still runs) share one setup instead of holding
  /// the write lock against each other. Cleared on completion so a later
  /// legitimate re-open starts fresh.
  static final Map<String, Future<ArchiveStore?>> _opening = {};

  /// Coalesces concurrent opens of [path] onto one setup. Exposed for tests.
  @visibleForTesting
  static Future<ArchiveStore?> openShared(String path, Future<ArchiveStore> Function() open) {
    final existing = _opening[path];
    if (existing != null) return existing;
    final future = open();
    _opening[path] = future;
    // Block bodies (not =>): returning the removed future would adopt its
    // error into this derived future, which nobody listens to. Identical
    // check so a newer setup is never unregistered from under itself.
    future.then(
      (_) {
        if (identical(_opening[path], future)) _opening.remove(path);
      },
      onError: (_) {
        if (identical(_opening[path], future)) _opening.remove(path);
      },
    );
    return future;
  }

  /// [opening] with [timeout] applied; null means the archive stays off.
  /// Opening blocks on the platform's reply, and a hot restart can lose that
  /// reply, so a stuck open must not hang every read and write forever.
  @visibleForTesting
  static Future<ArchiveStore?> withOpenTimeout(Future<ArchiveStore?> opening, {Duration timeout = openTimeout}) async {
    try {
      return await opening.timeout(timeout);
    } on TimeoutException {
      logDebug('[Archive] open stuck ${timeout.inSeconds}s, archive off');
      // A late open still holds a connection and its pages; hand them back.
      unawaited(() async {
        try {
          await (await opening)?.close();
        } catch (_) {
          // Already logged; nothing is waiting on it.
        }
      }());
      return null;
    }
  }

  /// The database's size on disk, write-ahead log included, or null when
  /// it cannot be read.
  static Future<int?> defaultSizeBytes() async {
    try {
      final path = await defaultPath();
      var total = 0;
      for (final suffix in ['', '-wal']) {
        final file = File('$path$suffix');
        if (await file.exists()) total += await file.length();
      }
      return total;
    } catch (_) {
      // Unreadable files report no size.
      return null;
    }
  }

  /// Deletes the default database while no archive has it open. Never
  /// throws.
  static Future<void> deleteDefault() async {
    try {
      final path = await defaultPath();
      for (final suffix in ['', '-wal', '-shm']) {
        final file = File('$path$suffix');
        if (await file.exists()) await file.delete();
      }
    } catch (e) {
      logDebug('[Archive] delete failed: $e');
    }
  }

  /// Bytes of chat that kept days hold, or null when the store is closed.
  Future<int?> keptBytes() async {
    try {
      return await (await store)?.keptBytes();
    } catch (_) {
      // A closed store reports no size.
      return null;
    }
  }

  /// Sets how long chat stays and prunes to it now. Never throws.
  Future<void> setRetention(Duration retention) async {
    ArchiveStore.retention = retention;
    await _shrink();
  }

  /// Bytes for a per-channel cap of [mb] megabytes, null for 0 (no cap).
  static int? capBytes(int mb) => mb > 0 ? mb * 1024 * 1024 : null;

  /// Sets the per-channel cap and prunes to it now. Never throws.
  Future<void> setChannelCap(int? bytes) async {
    ArchiveStore.channelCapBytes = bytes;
    await _shrink();
  }

  /// Prunes to the current limits and hands the freed space back to the
  /// file system, so the size shown drops at once.
  Future<void> _shrink() => _quiet((s) async {
    await s.serializeMaintenance(() async {
      await s.prune(DateTime.now());
      await s.pruneUsers();
      await s.reclaimSpace(all: true);
    });
  });

  /// Records a broadcast seen live. Never throws.
  Future<void> recordStream({
    required String channel,
    required String id,
    required DateTime startedAt,
    String? title,
    String? game,
  }) => _quiet((s) async {
    final changed = await s.putStream(
      channel: channel,
      id: id,
      startedTs: startedAt.millisecondsSinceEpoch,
      title: title,
      game: game,
    );
    if (changed) reader.streamsChanged.emit();
  });

  /// Records the end of broadcast [id]. Never throws.
  Future<void> endStream(String id, DateTime endedAt) => _quiet((s) async {
    await s.endStream(id, endedAt.millisecondsSinceEpoch);
    reader.streamsChanged.emit();
  });

  /// Keeps the day [start] to [end] of [channel] past retention, or releases
  /// it. Never throws.
  Future<void> setDayKept(String channel, DateTime start, DateTime end, {required bool keep}) => _quiet((s) {
    final from = start.millisecondsSinceEpoch;
    final to = end.millisecondsSinceEpoch;
    const kind = ArchiveReader.dayPin;
    return keep ? s.addPin(channel, from, to, kind) : s.removePin(channel, from, to, kind);
  });

  /// Remembers the video on demand of broadcast [streamId]. Never throws.
  Future<void> setVod(String streamId, String vodId) => _quiet((s) => s.setVod(streamId, vodId));

  /// Records rows by [login] (everyone when null) from [from] to [to] as
  /// deleted, for rows already sealed. Never throws.
  Future<void> recordModeration(String channel, String? login, DateTime from, DateTime to) {
    if (!FakeChatFeed.archived && FakeChatFeed.ownsLogin(login)) {
      return Future.value();
    }
    reader.clears.emit((channel, (login: login, from: from, to: to)));
    return _quiet(
      (s) => s.addModeration(
        channel,
        login,
        from.millisecondsSinceEpoch,
        to.millisecondsSinceEpoch,
        atTs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  /// Records an edit of every id in [messageIds] in one store transaction: drop
  /// them or mark them deleted. A row still in the writer's tail changes there.
  /// Never throws.
  Future<void> recordEdits(String channel, Iterable<String> messageIds, ArchiveEdit edit) async {
    try {
      await writer.recordEdits(channel, messageIds, edit);
    } catch (e) {
      logDebug('[Archive] edits failed: $e');
    }
  }

  /// Runs one step of the archive's upkeep when the 24 h upkeep is due. The
  /// caller waits for an idle moment: upkeep holds the write lock.
  Future<void> maintainWhenIdle() => _quiet((s) => s.upkeepIfDue());

  /// Attempts at a quiet write before it is dropped, and the pause before the
  /// first retry, grown by that much each later one. The connection waits out
  /// a short lock itself, and a retry covers a longer one.
  static const int _lockAttempts = 3;
  static const Duration _lockBackoff = Duration(milliseconds: 100);

  /// Runs [write], retrying while SQLite reports the database locked. A quiet
  /// write is the only record of its fact, so a short lock must not drop it.
  Future<void> _quiet(Future<void> Function(ArchiveStore s) write) async {
    for (var attempt = 1; ; attempt++) {
      try {
        final s = await store;
        if (s != null) await write(s);
        return;
      } catch (e) {
        if (attempt >= _lockAttempts || !ArchiveStore.isLocked(e)) {
          logDebug('[Archive] write failed: $e');
          return;
        }
        logDebug('[Archive] locked, retry $attempt');
        final done = Completer<void>();
        createTimer(_lockBackoff * attempt, done.complete);
        await done.future;
      }
    }
  }

  /// Deletes the whole archive. Never throws.
  Future<void> wipe() async {
    try {
      await sets.clear();
      await writer.wipe();
    } catch (e) {
      logDebug('[Archive] wipe failed: $e');
    }
  }

  Future<void> dispose() => writer.dispose();
}
