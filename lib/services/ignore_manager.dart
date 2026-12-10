import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../models/twitch_message.dart';
import '../util/log.dart';
import '../util/prefs.dart';
import '../util/settings.dart';

/// Local ignore: null replacement deletes; with replacement rewrites; block drops whole message.
class IgnoreEntry {
  final String id;
  final String pattern;
  final bool isRegex;
  final bool caseSensitive;

  /// Literal patterns match on word boundaries (regexes ignore this flag).
  final bool wordBoundary;
  final bool block;
  final String? replacement;

  const IgnoreEntry({
    required this.id,
    required this.pattern,
    this.isRegex = false,
    this.caseSensitive = false,
    this.wordBoundary = false,
    this.block = false,
    this.replacement,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'pattern': pattern,
    'isRegex': isRegex,
    'caseSensitive': caseSensitive,
    'wordBoundary': wordBoundary,
    'block': block,
    if (replacement != null) 'replacement': replacement,
  };

  factory IgnoreEntry.fromJson(Map<String, dynamic> json) => IgnoreEntry(
    id: json['id'] as String? ?? '',
    pattern: json['pattern'] as String? ?? '',
    isRegex: json['isRegex'] == true,
    caseSensitive: json['caseSensitive'] == true,
    wordBoundary: json['wordBoundary'] == true,
    block: json['block'] == true,
    replacement: json['replacement'] as String?,
  );
}

List<IgnoreEntry> decodeEntries(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return [];
    return [
      for (final e in decoded)
        if (e is Map) IgnoreEntry.fromJson(Map<String, dynamic>.from(e)),
    ];
  } catch (e) {
    logDebug('[IgnoreManager] malformed ignore list: $e');
    return [];
  }
}

/// A replaced region expressed in the ORIGINAL text's coordinates.
class TextEdit {
  final int start;
  final int end;
  final int replacementLength;
  const TextEdit(this.start, this.end, this.replacementLength);

  int get delta => replacementLength - (end - start);
}

class RewriteResult {
  final String text;

  /// Edits sorted ascending by [TextEdit.start], original coordinates.
  final List<TextEdit> edits;
  const RewriteResult(this.text, this.edits);

  bool get changed => edits.isNotEmpty;
}

/// One rewrite rule compiled once per keyword change, so live messages reuse
/// the RegExp and lowercase needle instead of rebuilding them per message.
class _CompiledKeyword {
  final RegExp? regex;
  final String? needle;
  final bool caseSensitive;
  final String replacement;
  const _CompiledKeyword({
    required this.regex,
    required this.needle,
    required this.caseSensitive,
    required this.replacement,
  });

  bool get isLiteral => regex == null;
}

/// Local ignores: user deletes, keyword rewrites (default "***").
class IgnoreManager extends ChangeNotifier {
  /// Shared instance; tests construct fresh ones.
  static final IgnoreManager instance = IgnoreManager();

  List<IgnoreEntry> _users = [];
  List<IgnoreEntry> _keywords = [];
  bool _loaded = false;
  final Map<String, RegExp?> _regexCache = {};

  /// O(1) literal-pattern sets for hot-path lookups.
  final Set<String> _literalUserPatterns = {};
  final Set<String> _literalBlockPatterns = {};

  /// True when a keyword can block or rewrite, so the hot path can skip early.
  bool _hasBlockKeywords = false;
  bool _hasReplacementKeywords = false;

  /// Rewrite rules compiled in [_rebuildLiteralSets]; the per-message pass
  /// scans this table instead of recompiling patterns.
  final List<_CompiledKeyword> _replacementTable = [];
  bool _replacementNeedsLower = false;

  bool get loaded => _loaded;
  List<IgnoreEntry> get users => List.unmodifiable(_users);
  List<IgnoreEntry> get keywords => List.unmodifiable(_keywords);
  bool get hasReplacementKeywords => _hasReplacementKeywords;

  Future<void> load() async {
    await Prefs.load();
    _users = decodeEntries(Settings.localIgnores.value);
    _keywords = decodeEntries(Settings.keywordReplacements.value);
    _rebuildLiteralSets();
    _loaded = true;
    notifyListeners();
  }

  Future<void> save() async {
    await Prefs.load();
    await Settings.localIgnores.set(jsonEncode([for (final u in _users) u.toJson()]));
    await Settings.keywordReplacements.set(jsonEncode([for (final k in _keywords) k.toJson()]));
    _rebuildLiteralSets();
    notifyListeners();
  }

  void _rebuildLiteralSets() {
    _literalUserPatterns.clear();
    _literalBlockPatterns.clear();
    _regexCache.clear();
    for (final e in _users) {
      if (e.pattern.isNotEmpty && !e.isRegex && !e.wordBoundary) {
        _literalUserPatterns.add(e.caseSensitive ? e.pattern : e.pattern.toLowerCase());
      }
    }
    _hasBlockKeywords = false;
    _hasReplacementKeywords = false;
    _replacementTable.clear();
    for (final e in _keywords) {
      if (e.pattern.isEmpty) continue;
      if (e.block) {
        _hasBlockKeywords = true;
        if (!e.isRegex && !e.wordBoundary) {
          _literalBlockPatterns.add(e.caseSensitive ? e.pattern : e.pattern.toLowerCase());
        }
      } else {
        _hasReplacementKeywords = true;
        _replacementTable.add(_compileKeyword(e));
      }
    }
    _replacementNeedsLower = _replacementTable.any((r) => r.isLiteral && !r.caseSensitive);
  }

  void upsertUser(IgnoreEntry entry) {
    _upsert(_users, entry);
    _rebuildLiteralSets();
    notifyListeners();
  }

  void removeUser(String id) {
    _users.removeWhere((e) => e.id == id);
    _rebuildLiteralSets();
    notifyListeners();
  }

  void upsertKeyword(IgnoreEntry entry) {
    _upsert(_keywords, entry);
    _rebuildLiteralSets();
    notifyListeners();
  }

  void removeKeyword(String id) {
    _keywords.removeWhere((e) => e.id == id);
    _rebuildLiteralSets();
    notifyListeners();
  }

  void _upsert(List<IgnoreEntry> list, IgnoreEntry entry) {
    final i = list.indexWhere((e) => e.id == entry.id);
    if (i >= 0) {
      list[i] = entry;
    } else {
      list.add(entry);
    }
  }

  /// Compiles one rewrite rule; invalid regex falls back to literal.
  static _CompiledKeyword _compileKeyword(IgnoreEntry entry) {
    final replacement = entry.replacement ?? '***';
    if (entry.isRegex || entry.wordBoundary) {
      try {
        // Lookaround anchors (not \b) for non-word-char patterns.
        if (!entry.isRegex) {
          return _CompiledKeyword(
            regex: RegExp('(?<!\\w)${RegExp.escape(entry.pattern)}(?!\\w)', caseSensitive: entry.caseSensitive),
            needle: null,
            caseSensitive: entry.caseSensitive,
            replacement: replacement,
          );
        }
        return _CompiledKeyword(
          regex: RegExp(entry.pattern, caseSensitive: entry.caseSensitive),
          needle: null,
          caseSensitive: entry.caseSensitive,
          replacement: replacement,
        );
      } on FormatException {
        // Fall through to literal.
      }
    }
    return _CompiledKeyword(
      regex: null,
      needle: entry.caseSensitive ? entry.pattern : entry.pattern.toLowerCase(),
      caseSensitive: entry.caseSensitive,
      replacement: replacement,
    );
  }

  RegExp? _regexFor(IgnoreEntry entry) {
    final key =
        '${entry.id}\u0000${entry.pattern}\u0000${entry.caseSensitive}'
        '\u0000${entry.wordBoundary}\u0000${entry.isRegex}';
    return _regexCache.putIfAbsent(key, () {
      try {
        // Lookaround anchors (not \b) for non-word-char patterns.
        if (!entry.isRegex && entry.wordBoundary) {
          return RegExp('(?<!\\w)${RegExp.escape(entry.pattern)}(?!\\w)', caseSensitive: entry.caseSensitive);
        }
        return RegExp(entry.pattern, caseSensitive: entry.caseSensitive);
      } on FormatException {
        return null;
      }
    });
  }

  bool matchesPattern(IgnoreEntry entry, String value) {
    if (entry.pattern.isEmpty) return false;
    if (entry.isRegex || entry.wordBoundary) {
      final re = _regexFor(entry);
      if (re != null) return re.hasMatch(value);
      // Invalid regex: fall back to literal.
    }
    return entry.caseSensitive
        ? value.contains(entry.pattern)
        : value.toLowerCase().contains(entry.pattern.toLowerCase());
  }

  bool isIgnored(String login) {
    final lower = login.toLowerCase();
    if (_literalUserPatterns.contains(lower)) return true;
    if (_literalUserPatterns.contains(login)) return true;
    return _users.any((e) => e.pattern.isNotEmpty && matchesPattern(e, login));
  }

  bool isBlockedPhrase(String text) {
    if (_literalBlockPatterns.isEmpty && !_hasBlockKeywords) return false;
    final lower = text.toLowerCase();
    for (final p in _literalBlockPatterns) {
      if (lower.contains(p)) return true;
    }
    return _keywords.any((e) => e.block && matchesPattern(e, text));
  }

  /// Finds non-overlapping keyword occurrences (earliest + longest wins).
  /// Collects matches from the precompiled table over one lowercased copy,
  /// then emits the rewritten text in a single buffer pass.
  RewriteResult applyKeywordReplacements(String text) {
    if (!_loaded || text.isEmpty) return RewriteResult(text, const []);
    if (!_hasReplacementKeywords) return RewriteResult(text, const []);
    final candidates = <(int, int, String)>[];
    final lower = _replacementNeedsLower ? text.toLowerCase() : '';
    for (final rule in _replacementTable) {
      final regex = rule.regex;
      if (regex != null) {
        for (final m in regex.allMatches(text)) {
          candidates.add((m.start, m.end, rule.replacement));
        }
        continue;
      }
      final needle = rule.needle!;
      final haystack = rule.caseSensitive ? text : lower;
      var from = 0;
      while (true) {
        final i = haystack.indexOf(needle, from);
        if (i < 0) break;
        candidates.add((i, i + needle.length, rule.replacement));
        from = i + needle.length;
      }
    }
    if (candidates.isEmpty) return RewriteResult(text, const []);
    if (candidates.length > 1) {
      candidates.sort((a, b) {
        final byStart = a.$1.compareTo(b.$1);
        if (byStart != 0) return byStart;
        // Longest first for determinism.
        return (b.$2 - b.$1).compareTo(a.$2 - a.$1);
      });
    }
    final chosen = <(int, int, String)>[];
    var lastEnd = -1;
    for (final c in candidates) {
      if (c.$1 < lastEnd) continue;
      chosen.add(c);
      lastEnd = c.$2;
    }

    final buffer = StringBuffer();
    final edits = <TextEdit>[];
    var cursor = 0;
    for (final (start, end, replacement) in chosen) {
      buffer.write(text.substring(cursor, start));
      buffer.write(replacement);
      edits.add(TextEdit(start, end, replacement.length));
      cursor = end;
    }
    buffer.write(text.substring(cursor));
    return RewriteResult(buffer.toString(), edits);
  }
}

/// Rewrites text and realigns emote positions; overlapping emotes drop.
/// GIF ranges only shift so the image stays valid. Starts from the sent
/// text, so it reruns after the rules change.
bool rewriteMessageKeywords(TwitchMessage msg, IgnoreManager manager) {
  final shown = msg.text;
  final gifs = msg.gifAttachments;
  final positions = msg.emotePositions;
  if (msg.sent case final sent?) {
    msg.text = sent.text;
    positions
      ?..clear()
      ..addAll(sent.positions ?? const []);
    gifs
      ?..clear()
      ..addAll(sent.gifs ?? const []);
    msg.sent = null;
  }
  final result = manager.applyKeywordReplacements(msg.text);
  if (!result.changed) return msg.text != shown;
  msg.sent = (
    text: msg.text,
    positions: positions == null ? null : List.of(positions),
    gifs: gifs == null ? null : List.of(gifs),
  );
  msg.text = result.text;
  if (gifs != null && gifs.isNotEmpty) {
    final shifted = <GifAttachment>[
      for (final g in gifs)
        GifAttachment(
          gifId: g.gifId,
          url: g.url,
          startIndex: _shiftIndex(g.startIndex, result.edits),
          endIndex: _shiftIndex(g.endIndex, result.edits),
        ),
    ];
    gifs
      ..clear()
      ..addAll(shifted);
  }
  if (positions == null || positions.isEmpty) return msg.text != shown;
  final kept = <EmotePosition>[];
  for (final p in positions) {
    var delta = 0;
    var overlaps = false;
    for (final edit in result.edits) {
      if (edit.end <= p.startIndex) {
        delta += edit.delta;
      } else if (edit.start >= p.endIndex) {
        break;
      } else {
        overlaps = true;
        break;
      }
    }
    if (overlaps) continue;
    kept.add(
      EmotePosition(
        emoteId: p.emoteId,
        startIndex: p.startIndex + delta,
        endIndex: p.endIndex + delta,
        emoteCode: p.emoteCode,
      ),
    );
  }
  positions
    ..clear()
    ..addAll(kept);
  return msg.text != shown;
}

/// Maps an index through [edits]; inside a region snaps to its end.
int _shiftIndex(int index, List<TextEdit> edits) {
  var result = index;
  for (final edit in edits) {
    if (edit.end <= index) {
      result += edit.delta;
    } else if (edit.start < index) {
      result = edit.start + edit.replacementLength;
    } else {
      break;
    }
  }
  return result;
}
