// Size and speed benchmark for the archive block codec.
//
//   dart run tool/archive_bench.dart
//
// Generates seeded synthetic chat (no network, no fixtures) and prints bytes
// per message and encode/decode microseconds per 256-row block.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ermchat/archive/archive_block.dart';
import 'package:ermchat/archive/archive_io.dart';
import 'package:ermchat/archive/archive_row.dart';
import 'package:ermchat/archive/archive_users.dart';
import 'package:ermchat/archive/archive_words.dart';

const _words = [
  'lol',
  'true',
  'KEKW',
  'that',
  'was',
  'insane',
  'no',
  'way',
  'chat',
  'gg',
  'the',
  'play',
  'W',
  'L',
  'omg',
  'bro',
  'what',
  'is',
  'this',
  'actually',
  'clip',
  'it',
  'nice',
  'LETSGO',
  'hello',
  'from',
  'brazil',
  'again',
  'so',
  'good',
  'wait',
  'really',
  'monkaS',
  'pog',
  'sadge',
  'copium',
  'yes',
];
const _emotes = ['25', '1902', '305954156', 'emotesv2_a1b2c3d4e5f6', '86'];
const _msgIds = ['highlighted-message', 'user-intro', 'sub-gift'];

String _uuid(Random r) {
  String h(int n) => List.generate(n, (_) => r.nextInt(16).toRadixString(16)).join();
  return '${h(8)}-${h(4)}-4${h(3)}-a${h(3)}-${h(12)}';
}

List<ArchiveRow> _makeRows(Random r, int n, List<int> userStates, int t0) {
  final rows = <ArchiveRow>[];
  final ids = <String>[];
  var t = t0;
  for (var i = 0; i < n; i++) {
    t += r.nextInt(1500) + 1;
    final words = List.generate(1 + r.nextInt(r.nextInt(10) == 0 ? 25 : 8), (_) => _words[r.nextInt(_words.length)]);
    final emotes = <ArchiveEmote>[];
    var text = '';
    for (final w in words) {
      if (r.nextInt(6) == 0) {
        final code = 'Emote${r.nextInt(50)}';
        emotes.add(ArchiveEmote(_emotes[r.nextInt(_emotes.length)], text.length, text.length + code.length - 1));
        text += '$code ';
      } else {
        text += '$w ';
      }
    }
    final id = _uuid(r);
    final reply = ids.isNotEmpty && r.nextInt(12) == 0;
    final parent = reply ? ids[r.nextInt(ids.length)] : null;
    ids.add(id);
    rows.add(
      ArchiveRow(
        timestampMs: t,
        text: text.trimRight(),
        // Skewed: a few chatters send most messages.
        user: userStates[(pow(r.nextDouble(), 3) * userStates.length).floor()],
        messageId: id,
        replyParentId: parent,
        threadRootId: parent,
        replyToUser: reply ? 'user${r.nextInt(30)}' : null,
        isFirstMessage: r.nextInt(80) == 0,
        isAction: r.nextInt(40) == 0,
        msgId: r.nextInt(30) == 0 ? _msgIds[r.nextInt(3)] : null,
        emotes: emotes,
      ),
    );
  }
  return rows;
}

void main() {
  final r = Random(7);
  final tables = UserTables();
  const colors = ['#FF0000', '#00FF7F', '#1E90FF', '#B22222', '#DAA520'];
  const badges = ['', 'subscriber/12', 'subscriber/3,vip/1', 'moderator/1'];
  final states = <int>[];
  for (var i = 0; i < 400; i++) {
    final who = tables.internWho(
      Who(userId: '${10000000 + r.nextInt(90000000)}', login: 'user$i', displayName: r.nextBool() ? 'User$i' : null),
    );
    final look = tables.internLook(
      Look(color: colors[r.nextInt(colors.length)], badges: badges[r.nextInt(badges.length)]),
    );
    states.add(tables.internState(who, look));
  }

  const blocks = 200;
  const perBlock = 256;
  final all = [for (var b = 0; b < blocks; b++) _makeRows(r, perBlock, states, 1760000000000 + b * 600000)];

  var textBytes = 0;
  var totalBytes = 0;
  final encoded = <Uint8List>[];
  final enc = Stopwatch()..start();
  for (final rows in all) {
    encoded.add(ArchiveBlock.encode(rows));
  }
  enc.stop();
  for (var b = 0; b < blocks; b++) {
    totalBytes += encoded[b].length;
    // Text-only block for the text share of the cost.
    textBytes += ArchiveBlock.encode([for (final row in all[b]) ArchiveRow(timestampMs: 0, text: row.text)]).length;
  }
  final dec = Stopwatch()..start();
  for (final bytes in encoded) {
    ArchiveBlock.decode(bytes);
  }
  dec.stop();

  const messages = blocks * perBlock;
  stdout.writeln('blocks=$blocks rows/block=$perBlock (synthetic, seed 7)');
  stdout.writeln('bytes/msg total      : ${(totalBytes / messages).toStringAsFixed(1)}');
  stdout.writeln(
    'bytes/msg text only  : ${(textBytes / messages).toStringAsFixed(1)}'
    ' (timestamps zero, no other fields)',
  );
  stdout.writeln('bytes/block avg      : ${(totalBytes / blocks).toStringAsFixed(0)}');
  stdout.writeln('encode us/block      : ${(enc.elapsedMicroseconds / blocks).toStringAsFixed(0)}');
  stdout.writeln('decode us/block      : ${(dec.elapsedMicroseconds / blocks).toStringAsFixed(0)}');
  stdout.writeln(
    'user tables          : ${tables.whos.length} whos, '
    '${tables.looks.length} looks, ${tables.states.length} states',
  );

  _breakdown(encoded.first);
  _nSweep(states);
  _levelSweep(encoded);
  _wordListSweep();
}

/// Raw (pre-deflate) section sizes of one block, so a win can be aimed at the
/// bytes that survive compression (random ids) vs the ones zlib hides (text).
void _breakdown(Uint8List block) {
  final raw = unpackPayload(ArchiveBlock.version, block, 'block');
  final r = ByteReader(raw);
  final count = r.varint();
  const names = [
    'ts',
    'flags',
    'presence',
    'user',
    'textLen',
    'textBytes',
    'ids',
    'refs',
    'bits',
    'emoteCol',
    'tagCol',
    'tagVals',
    'msgIds.codes',
    'msgIds.strings',
    'replyUsers.codes',
    'replyUsers.strings',
    'rewards.codes',
    'rewards.strings',
    'paid.codes',
    'paid.strings',
    'sourceBroadcasters.codes',
    'sourceBroadcasters.strings',
    'emoteIds.codes',
    'emoteIds.strings',
    'tagKeys.codes',
    'tagKeys.strings',
    'tokenCol',
    'tokenKeys.codes',
    'tokenKeys.strings',
  ];
  final sizes = <int>[];
  for (var i = 0; i < names.length; i++) {
    sizes.add(r.section().remaining);
  }
  stdout.writeln('raw payload/block   : ${raw.length} (packed ${block.length}, count $count)');
  for (var i = 0; i < names.length; i++) {
    if (sizes[i] == 0) continue;
    stdout.writeln(
      '  raw ${names[i].padRight(22)}: ${sizes[i].toString().padLeft(5)} '
      '(${(sizes[i] / count).toStringAsFixed(2)}/msg)',
    );
  }
}

/// Fixed per-block overhead vs per-message cost: same-shaped rows at several
/// block sizes. A flat bytes/msg means per-message fields dominate.
void _nSweep(List<int> userStates) {
  final buf = <String>[];
  for (final n in [1, 8, 64, 256, 1024]) {
    final rows = _makeRows(Random(99), n, userStates, 1760000000000);
    final bytes = ArchiveBlock.encode(rows).length;
    buf.add('N=$n ${(bytes / n).toStringAsFixed(1)}/msg ($bytes B)');
  }
  stdout.writeln('n sweep              : ${buf.join(', ')}');
}

/// What zlib levels 1..9 do to the same 200 raw payloads: packed bytes/msg
/// and deflate us/block. Levels are transparent to the reader.
void _levelSweep(List<Uint8List> encoded) {
  final raws = [for (final b in encoded) unpackPayload(ArchiveBlock.version, b, 'block')];
  final buf = <String>[];
  for (var level = 1; level <= 9; level++) {
    final codec = ZLibCodec(level: level, raw: true);
    final sw = Stopwatch()..start();
    var packed = 0;
    for (final raw in raws) {
      packed += codec.encode(raw).length;
    }
    sw.stop();
    // Header around each payload: version byte, two length varints, adler32.
    const overhead = 1 + 2 + 2 + 4;
    final total = packed + raws.length * overhead;
    buf.add(
      'l$level ${(total / (raws.length * 256)).toStringAsFixed(1)}/msg ${(sw.elapsedMicroseconds / raws.length).toStringAsFixed(0)}us',
    );
  }
  stdout.writeln('zlib sweep           : ${buf.join(', ')}');
}

/// Index payloads at raw vs level 6 vs 9: a 256-row block's word, sender and
/// state lists plus one vocabulary chunk, as the store writes them.
void _wordListSweep() {
  final words = encodeWordList([for (var i = 0; i < 80; i++) i * 3]);
  final senders = encodeWordList([for (var i = 0; i < 150; i++) i * 2]);
  final vocab = encodeVocabChunk([for (var i = 0; i < 500; i++) 'word$i']);
  String row(String name, Uint8List blob) {
    final body = Uint8List.sublistView(blob, 1);
    final repacked = Uint8List.fromList(ZLibCodec(level: 9, raw: true).encode(_inflateRaw(body)));
    return '$name raw?/${blob.length}B l9/${repacked.length + 1}B';
  }

  stdout.writeln('index sweep          : ${row('words', words)}, ${row('senders', senders)}, vocab/${vocab.length}B');
}

Uint8List _inflateRaw(Uint8List body) {
  try {
    return Uint8List.fromList(ZLibCodec(raw: true).decode(body));
  } on Object {
    return body;
  }
}
