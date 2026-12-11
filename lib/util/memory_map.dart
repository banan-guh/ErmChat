import 'dart:io';

import 'log.dart';

/// Splits the process's own resident memory by the mappings `dumpsys` cannot
/// name. `/proc/self/smaps` is readable by the app, so a bucket that shows up
/// as "Unknown" from the outside gets an owner here.
class MemoryMap {
  MemoryMap._();

  /// Logs the top mappings by resident bytes, largest first, then the largest
  /// unnamed anonymous mappings so heap regions can be told apart by size.
  static Future<void> dump() async {
    final List<String> lines;
    try {
      lines = await File('/proc/self/smaps').readAsLines();
    } catch (e) {
      logDebug('[mem] smaps unreadable: $e');
      return;
    }
    final rss = <String, int>{};
    final pss = <String, int>{};
    final anon = <({String where, String prot, int kb})>[];
    var current = '[anon]';
    var prot = '';
    var where = '';
    final header = RegExp(r'^([0-9a-f]+)-[0-9a-f]+ (\S+) ');
    for (final line in lines) {
      final head = header.firstMatch(line);
      if (head != null) {
        final parts = line.trim().split(RegExp(r'\s+'));
        current = _bucket(parts.skip(5).join(' '));
        prot = head.group(2) ?? '';
        where = head.group(1) ?? '';
        continue;
      }
      if (line.startsWith('Rss:')) {
        final kb = _kb(line);
        rss[current] = (rss[current] ?? 0) + kb;
        if (current == '[anon]') anon.add((where: where, prot: prot, kb: kb));
      } else if (line.startsWith('Pss:')) {
        pss[current] = (pss[current] ?? 0) + _kb(line);
      }
    }
    final names = rss.keys.toList()..sort((a, b) => (rss[b] ?? 0).compareTo(rss[a] ?? 0));
    var total = 0;
    for (final value in rss.values) {
      total += value;
    }
    logDebug('[mem] smaps rss=${_mb(total)}MB pss=${_mb(_sum(pss))}MB${await _status()}');
    for (final name in names.take(20)) {
      logDebug('[mem]   ${_mb(rss[name] ?? 0)}MB rss  ${_mb(pss[name] ?? 0)}MB pss  $name');
    }
    anon.sort((a, b) => b.kb.compareTo(a.kb));
    for (final entry in anon.take(10)) {
      logDebug('[mem]   anon ${_mb(entry.kb)}MB ${entry.prot} @${entry.where}');
    }
  }

  /// Resident accounting from `/proc/self/status`, to separate heap pages from
  /// mapped files.
  static Future<String> _status() async {
    try {
      final lines = await File('/proc/self/status').readAsLines();
      final values = <String, String>{};
      for (final line in lines) {
        if (line.startsWith('VmRSS:') ||
            line.startsWith('RssAnon:') ||
            line.startsWith('RssFile:') ||
            line.startsWith('RssShmem:')) {
          final parts = line.split(RegExp(r'\s+'));
          values[parts[0].substring(0, parts[0].length - 1)] = parts[1];
        }
      }
      final kb = int.tryParse(values['VmRSS'] ?? '') ?? 0;
      final anonMb = (int.tryParse(values['RssAnon'] ?? '') ?? 0) / 1024;
      final fileMb = (int.tryParse(values['RssFile'] ?? '') ?? 0) / 1024;
      final shmemMb = (int.tryParse(values['RssShmem'] ?? '') ?? 0) / 1024;
      return ' vm=${_mb(kb)}MB anon=${anonMb.toStringAsFixed(1)}MB '
          'file=${fileMb.toStringAsFixed(1)}MB shmem=${shmemMb.toStringAsFixed(1)}MB';
    } catch (_) {
      return '';
    }
  }

  static int _sum(Map<String, int> values) {
    var total = 0;
    for (final value in values.values) {
      total += value;
    }
    return total;
  }

  /// Parses the kB number after a `Size:`/`Rss:`/`Pss:` label.
  static int _kb(String line) => int.tryParse(line.split(RegExp(r'\s+'))[1]) ?? 0;

  static String _mb(int kb) => (kb / 1024).toStringAsFixed(1);

  /// Groups a mapping path or bracket name into a short, stable owner label.
  static String _bucket(String path) {
    if (path.startsWith('/')) {
      final slash = path.lastIndexOf('/');
      return path.substring(slash + 1);
    }
    if (!path.startsWith('[')) return '[anon]';
    final name = path.substring(1, path.length - 1);
    if (name.contains('dalvik')) return '[dalvik]';
    if (name.contains('scudo') || name.contains('libc_malloc') || name.contains('malloc')) return '[malloc]';
    if (name.contains('stack')) return '[stack]';
    if (name.contains('jit')) return '[jit]';
    if (name.contains('memfd')) return '[memfd]';
    return path;
  }
}
