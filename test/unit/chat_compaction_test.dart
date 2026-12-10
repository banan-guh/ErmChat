import 'package:ermchat/models/highlight_state.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/util/chat_compaction.dart';
import 'package:flutter_test/flutter_test.dart';

TwitchMessage message(
  String text, {
  String login = 'alice',
  DateTime? at,
  bool system = false,
  bool deleted = false,
  bool highlighted = false,
  bool first = false,
  String? replyTo,
  String channel = 'channel',
}) => TwitchMessage(
  login: login,
  text: text,
  timestamp: at ?? DateTime(2026, 1, 1, 12),
  isSystem: system,
  deleted: deleted,
  highlight: highlighted ? const HighlightState(types: {HighlightType.tint}) : null,
  isFirstMessage: first,
  replyToUser: replyTo,
  channel: channel,
);

void main() {
  test('folds exact runs into the first', () {
    for (final count in [2, 3]) {
      final result = compactChat([for (var i = 0; i < count; i++) message('KEKW')]);
      expect(result.counts, {0: count});
      expect(result.hidden, {for (var i = 1; i < count; i++) i: 0});
    }
  });

  test('collapses whitespace and folds case', () {
    final result = compactChat([message('  KEKW   KEKW '), message('kekw kekw')]);
    expect(result.counts, {0: 2});
    expect(result.hidden, {1: 0});
  });

  test('one word apart stays separate', () {
    final result = compactChat([
      message('hello there friend'),
      message('hello there friend'),
      message('hello there buddy'),
      message('hello there buddy'),
    ]);
    expect(result.counts, {0: 2, 2: 2});
    expect(result.hidden, {1: 0, 3: 2});
  });

  test('matching stays inside one channel', () {
    final result = compactChat([
      message('KEKW', channel: 'a'),
      message('KEKW', channel: 'b'),
      message('KEKW', channel: 'a'),
      message('KEKW', channel: 'b'),
    ]);
    expect(result.counts, {0: 2, 1: 2});
    expect(result.hidden, {2: 0, 3: 1});
  });

  test('groups two copypastas independently', () {
    final result = compactChat([
      message('first'),
      message('second'),
      message('first'),
      message('second'),
      message('first'),
      message('second'),
    ]);
    expect(result.counts, {0: 3, 1: 3});
    expect(result.hidden, {2: 0, 3: 1, 4: 0, 5: 1});
  });

  test('a gap of ten seconds starts a new run', () {
    final at = DateTime(2026, 1, 1, 12);
    final result = compactChat([
      message('KEKW', at: at),
      message('KEKW', at: at.add(const Duration(seconds: 1))),
      message('KEKW', at: at.add(const Duration(seconds: 11))),
      message('KEKW', at: at.add(const Duration(seconds: 12))),
    ]);
    expect(result.counts, {0: 2, 2: 2});
    expect(result.hidden, {1: 0, 3: 2});
  });

  test('messages between copies do not split the run', () {
    final at = DateTime(2026, 1, 1, 12);
    final result = compactChat([
      message('KEKW', at: at),
      message('something else', at: at.add(const Duration(seconds: 2))),
      message('KEKW', at: at.add(const Duration(seconds: 3))),
    ]);
    expect(result.counts, {0: 2});
    expect(result.hidden, {2: 0});
  });

  test('starts a new run after one hundred rows', () {
    final at = DateTime(2026, 1, 1, 12);
    final rows = [for (var i = 0; i < 101; i++) message('KEKW', at: at.add(Duration(milliseconds: i)))];
    final result = compactChat(rows);
    expect(result.counts, {0: 100});
    expect(result.hidden.length, 99);
    expect(result.hidden.containsKey(100), isFalse);
  });

  test('skips highlighted, first, reply, system and deleted rows', () {
    final result = compactChat([
      message('KEKW'),
      message('KEKW', highlighted: true),
      message('KEKW', first: true),
      message('KEKW', replyTo: 'bob'),
      message('KEKW', system: true),
      message('KEKW', deleted: true),
      message('KEKW'),
      message('KEKW'),
    ]);
    expect(result.counts, {0: 3});
    expect(result.hidden, {6: 0, 7: 0});
  });

  test('a rewritten row folds by its new text', () {
    final a = message('KEKW');
    final b = message('KEKW');
    expect(compactChat([a, b]).counts, {0: 2});
    // Keyword replacements rewrite text in place between passes.
    b.text = 'OMEGALUL';
    final result = compactChat([a, b]);
    expect(result.counts, isEmpty);
    expect(result.hidden, isEmpty);
  });

  test('local skips never count', () {
    final result = compactChat([
      message('KEKW', login: 'ignored'),
      message('KEKW'),
      message('KEKW'),
      message('KEKW'),
    ], skip: (m) => m.login == 'ignored');
    expect(result.counts, {1: 3});
    expect(result.hidden, {2: 1, 3: 1});
  });

  test('compactor matches compactChat over chunked appends', () {
    final at = DateTime(2026, 1, 1, 12);
    bool ignored(TwitchMessage m) => m.login == 'ignored';
    final cases = <({String name, List<TwitchMessage> rows, bool Function(TwitchMessage)? skip, int start})>[
      (name: 'empty', rows: <TwitchMessage>[], skip: null, start: 0),
      (name: 'single', rows: [message('KEKW')], skip: null, start: 0),
      (name: 'two', rows: [message('KEKW'), message('KEKW')], skip: null, start: 0),
      (name: 'five copies', rows: [for (var i = 0; i < 5; i++) message('KEKW')], skip: null, start: 0),
      (
        name: 'two interleaved',
        rows: [
          message('first'),
          message('second'),
          message('first'),
          message('second'),
          message('first'),
          message('second'),
        ],
        skip: null,
        start: 0,
      ),
      (
        name: 'gap splits run',
        rows: [
          message('KEKW', at: at),
          message('KEKW', at: at.add(const Duration(seconds: 1))),
          message('KEKW', at: at.add(const Duration(seconds: 11))),
          message('KEKW', at: at.add(const Duration(seconds: 12))),
        ],
        skip: null,
        start: 0,
      ),
      (
        name: '101 rows',
        rows: [for (var i = 0; i < 101; i++) message('KEKW', at: at.add(Duration(milliseconds: i)))],
        skip: null,
        start: 0,
      ),
      (
        name: 'skipped rows interspersed',
        rows: [
          message('KEKW', login: 'ignored'),
          message('KEKW'),
          message('KEKW', login: 'ignored'),
          message('KEKW'),
          message('KEKW'),
        ],
        skip: ignored,
        start: 0,
      ),
      (
        name: 'excluded flags among copies',
        rows: [
          message('KEKW'),
          message('KEKW', highlighted: true),
          message('KEKW', first: true),
          message('KEKW', replyTo: 'bob'),
          message('KEKW', system: true),
          message('KEKW', deleted: true),
          message('KEKW'),
          message('KEKW'),
        ],
        skip: null,
        start: 0,
      ),
      (
        name: 'same text after a gap',
        rows: [
          message('KEKW', at: at),
          message('something else', at: at.add(const Duration(seconds: 2))),
          message('KEKW', at: at.add(const Duration(seconds: 20))),
          message('KEKW', at: at.add(const Duration(seconds: 21))),
        ],
        skip: null,
        start: 0,
      ),
      (
        name: 'non-zero start interleaved',
        rows: [
          message('first'),
          message('second'),
          message('first'),
          message('second'),
          message('first'),
          message('second'),
        ],
        skip: null,
        start: 41,
      ),
      (
        name: 'non-zero start copies with skip',
        rows: [
          message('KEKW', login: 'ignored'),
          message('KEKW'),
          message('KEKW'),
          message('KEKW'),
        ],
        skip: ignored,
        start: 7,
      ),
    ];
    const patterns = [
      [1],
      [2],
      [3],
      [1, 2, 3],
      [7, 2, 5, 1],
    ];
    for (final c in cases) {
      final expected = compactChat(c.rows, skip: c.skip);
      final expectedCounts = {for (final e in expected.counts.entries) e.key + c.start: e.value};
      final expectedHidden = {for (final e in expected.hidden.entries) e.key + c.start: e.value + c.start};
      for (final pattern in patterns) {
        final compactor = ChatCompactor(start: c.start);
        var offset = 0;
        var p = 0;
        while (offset < c.rows.length) {
          final size = pattern[p % pattern.length];
          p++;
          final next = (offset + size).clamp(0, c.rows.length);
          compactor.add(c.rows.sublist(offset, next), skip: c.skip);
          offset = next;
        }
        expect(compactor.counts, expectedCounts, reason: '${c.name} counts with chunks $pattern from ${c.start}');
        expect(compactor.hidden, expectedHidden, reason: '${c.name} hidden with chunks $pattern from ${c.start}');
        expect(compactor.end, c.start + c.rows.length, reason: '${c.name} end with chunks $pattern');
      }
    }
  });
}
