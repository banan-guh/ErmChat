import 'dart:async';

import 'package:ermchat/services/archive.dart';
import 'package:ermchat/services/archive_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show DatabaseException;

void main() {
  test('a stuck archive open gives up instead of hanging reads', () async {
    // Opening waits on the platform's reply, which a hot restart can lose.
    // Before the timeout this future stayed pending forever and every
    // history read hung behind it.
    final stuck = Completer<ArchiveStore?>();
    final store = await Archive.withOpenTimeout(stuck.future, timeout: const Duration(milliseconds: 20));
    expect(store, isNull);
    // Let the late-close continuation finish before the test ends.
    stuck.complete(null);
  });

  test('a locked stream end is retried, not dropped', () async {
    final store = _LockedStore(locked: 2);
    final delays = <Duration>[];
    final archive = Archive(
      Future.value(store),
      createTimer: (delay, callback) {
        delays.add(delay);
        callback();
        return _NoTimer();
      },
    );
    final endedAt = DateTime.utc(2026, 1, 1, 12);
    await archive.endStream('s1', endedAt);
    expect(store.attempts, 3, reason: 'two locked tries then the write lands');
    expect(store.endedAt, endedAt.millisecondsSinceEpoch);
    expect(delays, hasLength(2), reason: 'two retries, then it lands');
    expect(delays.last, greaterThan(delays.first), reason: 'the pause grows instead of spinning');

    // A lock that never clears gives up after the same tries instead of
    // spinning, and the failure is logged rather than thrown at chat.
    final stuck = _LockedStore(locked: 99);
    final quiet = Archive(
      Future.value(stuck),
      createTimer: (_, callback) {
        callback();
        return _NoTimer();
      },
    );
    await quiet.endStream('s2', endedAt);
    expect(stuck.attempts, 3, reason: 'a lock that never clears is bounded');
    expect(stuck.endedAt, isNull);
  });

  test('concurrent opens of one path share a single setup', () async {
    // Two engines racing open (activity recreated mid-setup) must not run
    // two write-heavy setups against each other and wedge on the lock.
    var calls = 0;
    final gates = <Completer<ArchiveStore>>[];
    Future<ArchiveStore> open() {
      calls++;
      final gate = Completer<ArchiveStore>();
      gates.add(gate);
      return gate.future;
    }

    final a = Archive.openShared('p', open);
    final b = Archive.openShared('p', open);
    expect(calls, 1, reason: 'second open attaches instead of reopening');
    final c = Archive.openShared('q', open);
    expect(calls, 2, reason: 'a different path opens separately');
    for (final gate in gates) {
      gate.completeError(StateError('nope'));
    }
    Future<Object?> guard(Future<ArchiveStore?> f) => f.then<Object?>((_) => null, onError: (Object e) => e);
    expect(await guard(a), isStateError);
    expect(await guard(b), isStateError);
    expect(await guard(c), isStateError);

    // Settled: the next open starts fresh instead of reusing a dead setup.
    final d = Archive.openShared('p', open);
    expect(calls, 3);
    gates.last.completeError(StateError('nope'));
    expect(await guard(d), isStateError);
  });
}

/// A database exception that reads as SQLite refusing a locked write.
class _LockedException extends DatabaseException {
  _LockedException() : super('database is locked');

  @override
  int? getResultCode() => null;

  @override
  Object? get result => null;
}

/// A store whose [endStream] reports a lock [locked] times before it lands.
class _LockedStore implements ArchiveStore {
  _LockedStore({required this.locked});

  int locked;
  int attempts = 0;
  int? endedAt;

  @override
  Set<String> Function(String channel)? heldEdits;

  @override
  Set<int> Function(String channel)? heldStates;

  @override
  bool Function(String channel)? writing;

  @override
  Future<void> endStream(String id, int endedTs) async {
    attempts++;
    if (locked > 0) {
      locked--;
      throw _LockedException();
    }
    endedAt = endedTs;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoTimer implements Timer {
  @override
  void cancel() {}

  @override
  bool get isActive => false;

  @override
  int get tick => 0;
}
