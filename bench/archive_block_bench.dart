// Group: archive/sqlite. Block codec only.
//
// Run: dart run bench/archive_block_bench.dart
//
// Decodes 200 sealed blocks of 256 rows, five passes, and reports ms per
// block plus rows per second. Rows come from bench/corpus.dart, the same
// realistic mix the other benches use, with reply refs, Twitch and 7TV
// emote tokens, actions, unicode and highlighted ids.
//
// The number includes zlib inflate, the adler32 check and row construction.
// It cannot tell you what a phone does. This is a JIT desktop VM, and it
// excludes the SQLite read, the isolate hop and the ArchiveRow to
// TwitchMessage adapter the reader pays on top.
import 'dart:typed_data';

import 'package:ermchat/archive/archive_block.dart';

import 'corpus.dart';
import 'stats.dart';

const _blocks = 200;
const _rowsPerBlock = 256;
const _passes = 5;

void main() {
  printGroupHeader('archive/sqlite', 'dart run bench/archive_block_bench.dart');

  final encoded = <Uint8List>[];
  var bytes = 0;
  for (var b = 0; b < _blocks; b++) {
    final data = ArchiveBlock.encode(benchRowsForBlock(b, rowsPerBlock: _rowsPerBlock));
    encoded.add(data);
    bytes += data.length;
  }

  // Warmup, then timed passes over every block.
  ArchiveBlock.decode(encoded.first);
  final stats = Stats();
  var decodedRows = 0;
  final total = Stopwatch()..start();
  for (var p = 0; p < _passes; p++) {
    for (final data in encoded) {
      final one = Stopwatch()..start();
      final rows = ArchiveBlock.decode(data);
      one.stop();
      stats.addMicros(one.elapsedMicroseconds);
      decodedRows += rows.length;
    }
  }
  total.stop();

  stats.printLine('archive/sqlite', 'decode.block', extra: 'rows=$_rowsPerBlock');
  final rowsPerSecond = decodedRows / total.elapsedMicroseconds * 1e6;
  // ignore: avoid_print
  print(
    'archive/sqlite decode.throughput rows=${decodedRows ~/ _passes} '
    'bytesPerRow=${(bytes / (_blocks * _rowsPerBlock)).toStringAsFixed(1)} rowsPerSecond=${rowsPerSecond.toStringAsFixed(0)}',
  );
}
