// Ingest coalescing bench: per-message notify cost on the live path.
//
// Run: flutter test -r expanded tool/ingest_coalesce_bench_test.dart
//
// Drives the REAL kernel verbs (Chat.receive / Chat.receiveAll) with seeded
// synthetic live traffic at 10/50/100 msgs per second over 10 simulated
// seconds, grouped into 16ms windows (one frame of messages). Counts
// notifier bumps per owner and checks the batched run ends in exactly the
// same state as the per-message run: same order, same truncation, same
// exemptions, same thread index, same unread/mention counts.
//
// No assertions on counts: this prints the baseline vs the change. State
// equality is asserted: batching changes WHEN listeners are told, never WHAT.
import 'dart:math';

import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/models/highlight_state.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:flutter_test/flutter_test.dart';

const _mention = HighlightState(types: {HighlightType.username});
const _ownLogin = 'me';
const _maxMessages = 200;
const _windowMs = 16;
const _simSeconds = 10;

class _Spec {
  _Spec(this.id, this.login, this.atMs, {this.mention = false, this.replyTo, this.dupOf});

  final String id;
  final String login;
  final int atMs;
  final bool mention;
  final String? replyTo;
  final String? dupOf;
}

/// Seeded bursty traffic: Poisson arrivals plus a reply, dup, own and
/// mention mix, so truncation, exemptions, thread roots and unread all move.
List<_Spec> _traffic(int seed, int perSecond) {
  final rng = Random(seed);
  final out = <_Spec>[];
  var at = 0.0;
  var i = 0;
  final meanGapMs = 1000.0 / perSecond;
  final ids = <String>[];
  while (true) {
    at += -log(1 - rng.nextDouble()) * meanGapMs;
    if (at >= _simSeconds * 1000) break;
    final roll = rng.nextInt(100);
    final login = roll < 4 ? _ownLogin : 'user${rng.nextInt(60)}';
    String id = 'b$i';
    String? dupOf;
    if (roll >= 4 && roll < 7 && ids.isNotEmpty) {
      // Only recent ids: an evicted id would reinsert as a new arrival,
      // which is correct kernel behavior but not a dedup case.
      final recent = ids.length > 5 ? ids.sublist(ids.length - 5) : ids;
      dupOf = recent[rng.nextInt(recent.length)];
      id = dupOf;
    }
    String? replyTo;
    if (roll >= 7 && roll < 13 && ids.length > 5) {
      replyTo = ids[ids.length - 1 - rng.nextInt(5)];
    }
    out.add(
      _Spec(
        id,
        login,
        at.round(),
        mention: roll >= 13 && roll < 21 && login != _ownLogin,
        replyTo: replyTo,
        dupOf: dupOf,
      ),
    );
    if (dupOf == null) ids.add(id);
    i++;
  }
  return out;
}

TwitchMessage _row(_Spec s, DateTime base) => TwitchMessage(
  login: s.login,
  text: 'hello ${s.id}',
  messageId: s.id,
  channel: 'test',
  timestamp: base.add(Duration(milliseconds: s.atMs)),
  highlight: s.mention ? _mention : null,
  replyToParentId: s.replyTo,
  replyThreadRootId: s.replyTo,
);

class _Counts {
  int messages = 0;
  int threads = 0;
  int unread = 0;
  int bump = 0;
  int mirror = 0;

  int get total => messages + threads + unread + bump + mirror;
}

class _Outcome {
  _Outcome(this.counts, this.ids, this.unreadMentions, this.mentionCount, this.mirrorIds, this.threadRoots);

  final _Counts counts;
  final List<String?> ids;
  final int unreadMentions;
  final int mentionCount;
  final List<String?> mirrorIds;
  final Map<String, int> threadRoots;
}

/// Runs one scenario: per-message [Chat.receive] or per-window
/// [Chat.receiveAll]. Returns notifier bumps plus the end state.
_Outcome _run(List<_Spec> specs, DateTime base, {required bool batched}) {
  final chat = Chat(now: () => base);
  addTearDown(chat.dispose);
  final channel = chat.ensure('test');
  // A saved root and a pinned row: truncation must retain both either way.
  channel.threads.syncSavedKeys('test', {'test:save-root'});
  channel.threads.pin('pinned-row');
  final counts = _Counts();
  channel.messages.version.addListener(() => counts.messages++);
  channel.threads.version.addListener(() => counts.threads++);
  chat.unreadVersion.addListener(() => counts.unread++);
  chat.mentionsBump.addListener(() => counts.bump++);
  chat.mentions.version.addListener(() => counts.mirror++);

  // Seed rows the traffic replies to, including exempt threads: a saved
  // root and a pinned row each keep their reply, so truncation retains them.
  for (final id in ['save-root', 'pinned-row', 'plain-a', 'plain-b']) {
    final msg = TwitchMessage(login: 'alice', text: 'seed $id', messageId: id, channel: 'test', timestamp: base);
    chat.receive('test', msg, maxMessages: _maxMessages, isSelected: false, ownLogin: _ownLogin);
  }
  for (final (root, id) in [('save-root', 'save-reply'), ('pinned-row', 'pinned-reply')]) {
    chat.receive(
      'test',
      TwitchMessage(
        login: 'bob',
        text: 'seed $id',
        messageId: id,
        channel: 'test',
        timestamp: base,
        replyToParentId: root,
        replyThreadRootId: root,
      ),
      maxMessages: _maxMessages,
      isSelected: false,
      ownLogin: _ownLogin,
    );
  }
  for (final s in specs) {
    assert(s.id != 'save-root' && s.id != 'pinned-row');
  }

  if (!batched) {
    for (final s in specs) {
      chat.receive('test', _row(s, base), maxMessages: _maxMessages, isSelected: false, ownLogin: _ownLogin);
    }
  } else {
    var window = -1;
    var batch = <TwitchMessage>[];
    void flush() {
      if (batch.isEmpty) return;
      chat.receiveAll('test', batch, maxMessages: _maxMessages, isSelected: false, ownLogin: _ownLogin);
      batch = <TwitchMessage>[];
    }

    for (final s in specs) {
      final w = s.atMs ~/ _windowMs;
      if (w != window) {
        flush();
        window = w;
      }
      batch.add(_row(s, base));
    }
    flush();
  }

  final roots = <String, int>{};
  for (final id in ['save-root', 'pinned-row', 'plain-a']) {
    roots[id] = channel.threads.threadFor(id)?.length ?? 0;
  }
  return _Outcome(
    counts,
    [for (final m in channel.messages.items) m.messageId],
    chat.unreadMentions,
    channel.unread.mentionCount,
    [for (final m in chat.mentions.items) m.messageId],
    roots,
  );
}

/// Counts arrival-order inversions still present in the buffer: for every
/// pair of arrivals both resident, the later arrival must sit newer (lower
/// index). Anything else is an ordering violation.
int _violations(List<_Spec> specs, List<String?> ids) {
  final pos = <String, int>{};
  for (var i = 0; i < ids.length; i++) {
    pos.putIfAbsent(ids[i] ?? 'null-$i', () => i);
  }
  final seen = <String>{};
  var bad = 0;
  for (final s in specs) {
    if (s.dupOf != null) continue;
    final p = pos[s.id];
    if (p == null) continue;
    for (final prev in seen) {
      if (pos[prev]! < p) bad++;
    }
    seen.add(s.id);
  }
  return bad;
}

void main() {
  test('ingest coalescing bench', () {
    final base = DateTime(2026, 6, 1);
    for (final rate in [10, 50, 100]) {
      final specs = _traffic(7, rate);
      final windows = {for (final s in specs) s.atMs ~/ _windowMs}.length;
      final single = _run(specs, base, batched: false);
      final burst = _run(specs, base, batched: true);

      expect(burst.ids, single.ids, reason: 'batched buffer order matches at $rate/s');
      expect(burst.unreadMentions, single.unreadMentions, reason: 'same unread total at $rate/s');
      expect(burst.mentionCount, single.mentionCount, reason: 'same channel count at $rate/s');
      expect(burst.mirrorIds, single.mirrorIds, reason: 'same mirror at $rate/s');
      expect(burst.threadRoots, single.threadRoots, reason: 'same thread index at $rate/s');
      expect(burst.ids, contains('save-root'), reason: 'saved root survives at $rate/s');
      expect(burst.ids, contains('pinned-row'), reason: 'pinned row survives at $rate/s');

      final bad = _violations(specs, burst.ids);
      expect(bad, 0, reason: 'no ordering violations at $rate/s');

      void line(String mode, _Outcome o) {
        // Rebuilds derive from notifies: spaced arrivals land one per
        // frame, so each notify rebuilds; a windowed flush lands its rows
        // together, so one window costs one rebuild.
        final rebuilds = mode.trim() == 'single' ? o.counts.total : windows;
        // ignore: avoid_print
        print(
          'rate=$rate/s mode=$mode msgs=${specs.length} windows=$windows '
          'msgVer=${o.counts.messages} thrVer=${o.counts.threads} '
          'unreadVer=${o.counts.unread} bump=${o.counts.bump} mirror=${o.counts.mirror} '
          'total=${o.counts.total} notifiesPerSec=${(o.counts.total / _simSeconds).toStringAsFixed(1)} '
          'rebuildsPerSec=${(rebuilds / _simSeconds).toStringAsFixed(1)}',
        );
      }

      line('single ', single);
      line('batched', burst);
      // ignore: avoid_print
      print('rate=$rate/s orderingViolations=$bad stateMatch=true');
    }
  });
}
