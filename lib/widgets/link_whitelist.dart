import 'package:linkify/linkify.dart';

/// Links whitelisted domains stock linkify misses plus fractured/spaced links.
class WhitelistLinkifier extends Linkifier {
  final Set<String> _tlds;
  final Set<String> _domains;

  /// When false, spaced (fractured) runs stay text; bare domains still link.
  final bool fractures;

  /// Rejoins fractured links for any host with a path, not just [whitelist].
  final bool joinAll;

  WhitelistLinkifier(
    List<String> whitelist, {
    this.fractures = true,
    this.joinAll = false,
  }) : _tlds = {
         for (final e in whitelist)
           if (!e.contains('.')) e.toLowerCase(),
       },
       _domains = {
         for (final e in whitelist)
           if (e.contains('.')) e.toLowerCase(),
       };

  // Matches fractured link runs; dots allow hugging spaces, a bare slash
  // needs a glued path while a spaced slash keeps fracture mode.
  static final _regex = RegExp(
    r'(?=(?:[A-Za-z0-9-./]|\s)*(?:\s|$|[,;:!?)]))'
    r'([A-Za-z0-9-]+(?:\s*\.\s*[A-Za-z0-9-._~%#+?=&]+)*'
    r'(?:\s+\/\s*[A-Za-z0-9-._~%#+?=&]*|\/[A-Za-z0-9-._~%#+?=&]*)*)',
    caseSensitive: false,
  );

  // Collapses spaces around dots/slashes. Word-dot-space is a sentence
  // boundary, not a fracture, unless pathed.
  static final _spaceAround = RegExp(r'\s*([.\/])\s*');
  static final _sentenceDot = RegExp(r'\S\.\s');
  static final _hasSpace = RegExp(r'\s');

  static final _schemeSuffix = RegExp(r'https?://$', caseSensitive: false);

  static bool _gluedToLink(String text, int start) {
    if (start <= 0) return false;
    if (text[start - 1] == '@') return true;
    return start >= 3 &&
        text[start - 1] == '/' &&
        text[start - 2] == '/' &&
        text[start - 3] == ':';
  }

  /// Host has a real label and a two-letter-or-longer TLD.
  static bool _plausibleHost(String url) {
    final host = Uri.tryParse('https://$url')?.host ?? '';
    final labels = host.split('.');
    return labels.length >= 2 &&
        labels.every((label) => label.isNotEmpty) &&
        RegExp(r'^[a-z]{2,}$').hasMatch(labels.last);
  }

  @override
  List<LinkifyElement> parse(
    List<LinkifyElement> elements,
    LinkifyOptions options,
  ) {
    if (_tlds.isEmpty && _domains.isEmpty && !joinAll) return elements;
    final result = <LinkifyElement>[];
    for (final element in elements) {
      if (element is! TextElement) {
        result.add(element);
        continue;
      }
      _splitElement(element, result);
    }
    return result;
  }

  void _splitElement(TextElement element, List<LinkifyElement> out) {
    final text = element.text;
    final matches = _regex.allMatches(text).toList();
    if (matches.isEmpty) {
      out.add(element);
      return;
    }
    var lastEnd = 0;
    for (final m in matches) {
      // Closing sentence dots belong to the prose.
      var raw = m.group(1)!;
      var end = m.end;
      while (raw.endsWith('.')) {
        raw = raw.substring(0, raw.length - 1);
        end--;
      }
      final fractured = _hasSpace.hasMatch(raw);
      final glued = _gluedToLink(text, m.start);
      // Fractured host after a scheme belongs to that URL.
      final schemeRaw = glued && fractured && fractures
          ? _schemeSuffix.firstMatch(text.substring(0, m.start))?.group(0)
          : null;
      if (!raw.contains('.') ||
          (glued && schemeRaw == null) ||
          (fractured && !fractures)) {
        // Plain word, email/contiguous scheme URL, or fractures off.
        continue;
      }

      final normalized = raw.replaceAllMapped(
        _spaceAround,
        (mm) => mm.group(1)!,
      );
      // Sentence dots need a path to count as a fracture.
      final needsPath = _sentenceDot.hasMatch(raw);
      final host = normalized.split('/').first.toLowerCase();
      final tld = host.split('.').last;
      final isWhitelisted =
          host.contains('.') &&
          (_tlds.contains(tld) ||
              _domains.any((d) => host == d || host.endsWith('.$d')));
      // Any-domain joins still need a path, or prose around sentence dots links.
      final joinAny =
          joinAll && normalized.contains('/') && _plausibleHost(normalized);

      if ((!isWhitelisted && !joinAny) ||
          (needsPath && !normalized.contains('/'))) {
        continue;
      }
      // Fold the scheme into the link when fractured after one.
      final schemeStart = schemeRaw == null
          ? m.start
          : m.start - schemeRaw.length;
      if (schemeStart > lastEnd) {
        out.add(TextElement(text.substring(lastEnd, schemeStart)));
      }
      final display = schemeRaw == null
          ? raw
          : text.substring(schemeStart, end);
      final url = schemeRaw == null
          ? 'https://$normalized'
          : '$schemeRaw$normalized';
      if (fractured) {
        out.add(UrlElement(url, display));
      } else {
        // Bare links show without the scheme, like humanized stock links.
        out.add(UrlElement(url, normalized, raw));
      }
      lastEnd = end;
    }
    if (lastEnd < text.length) {
      out.add(TextElement(text.substring(lastEnd)));
    }
  }
}

/// Demotes loose matches with empty host labels (...can). Runs last.
class LooseUrlGuardLinkifier extends Linkifier {
  const LooseUrlGuardLinkifier();

  @override
  List<LinkifyElement> parse(elements, options) {
    final out = <LinkifyElement>[];
    for (final e in elements) {
      if (e is UrlElement && !_validHost(e.url)) {
        out.add(TextElement(e.originText));
      } else {
        out.add(e);
      }
    }
    return out;
  }
}

// Host has no empty labels.
bool _validHost(String url) {
  final host = Uri.tryParse(url)?.host ?? '';
  if (!host.contains('.')) return false;
  for (final label in host.split('.')) {
    if (label.isEmpty) return false;
  }
  return true;
}

/// Links single-char domains (x.com, t.co) stock linkify misses. Ordinary
/// links, not spaced evasions, so this runs always with no toggle.
class SingleCharDomainLinkifier extends Linkifier {
  const SingleCharDomainLinkifier();

  static const domains = {'x.com', 't.co', 'q.com', 'z.com', 'a.co', 'x.org'};

  // One label char plus dot, TLD, glued path, optional scheme. The lookbehind
  // keeps emails and longer labels whole; scheme URLs are claimed here too.
  static final _regex = RegExp(
    r'(?<![A-Za-z0-9@:.])((?:https?://)?[A-Za-z0-9]\.[A-Za-z]{2,}(?:\/[^\s]*)?)',
    caseSensitive: false,
  );
  static final _trailingPunct = RegExp(r'[.,;:!?]+$');
  static final _schemePrefix = RegExp(r'^https?://', caseSensitive: false);

  @override
  List<LinkifyElement> parse(elements, options) {
    final result = <LinkifyElement>[];
    for (final element in elements) {
      if (element is! TextElement) {
        result.add(element);
        continue;
      }
      _splitElement(element.text, result);
    }
    return result;
  }

  // Drops trailing sentence punctuation and any closing paren with no opener.
  static String _trimTrailing(String raw) {
    var s = raw.replaceAll(_trailingPunct, '');
    while (s.endsWith(')') &&
        '('.allMatches(s).length < ')'.allMatches(s).length) {
      s = s.substring(0, s.length - 1).replaceAll(_trailingPunct, '');
    }
    return s;
  }

  void _splitElement(String text, List<LinkifyElement> out) {
    var lastEnd = 0;
    for (final m in _regex.allMatches(text)) {
      final raw = m.group(1)!;
      final shown = _trimTrailing(raw);
      final bare = shown.replaceFirst(_schemePrefix, '');
      if (!domains.contains(bare.split('/').first.toLowerCase())) continue;
      if (m.start > lastEnd) {
        out.add(TextElement(text.substring(lastEnd, m.start)));
      }
      final url = shown.contains('://') ? shown : 'https://$shown';
      out.add(UrlElement(url, shown));
      lastEnd = m.start + shown.length;
    }
    if (lastEnd < text.length) {
      out.add(TextElement(text.substring(lastEnd)));
    }
  }
}

/// Links hosts with TLDs longer than stock linkify's four-letter cap. A path
/// or scheme is required, so prose ending in a dot word stays text.
class LongTldLinkifier extends Linkifier {
  const LongTldLinkifier();

  static final _regex = RegExp(
    // A following dot plus label means this stopped inside a longer host
    // (www.youtube.com), which stock linkify handles whole.
    r'(?<![A-Za-z0-9@:./])((?:https?://)?(?:www\.)?(?:[A-Za-z0-9-]+\.)+[A-Za-z]{5,}'
    r'(?![A-Za-z0-9])(?!\.[A-Za-z0-9])(?:/[^\s]*)?)',
    caseSensitive: false,
  );
  static final _trailingPunct = RegExp(r'[.,;:!?]+$');
  static final _schemePrefix = RegExp(r'^https?://', caseSensitive: false);
  static final _pathOrScheme = RegExp(r'^(?:https?://|www\.)|/');

  @override
  List<LinkifyElement> parse(elements, options) {
    final result = <LinkifyElement>[];
    for (final element in elements) {
      if (element is! TextElement) {
        result.add(element);
        continue;
      }
      _splitElement(element.text, result);
    }
    return result;
  }

  static String _trimTrailing(String raw) {
    var s = raw.replaceAll(_trailingPunct, '');
    while (s.endsWith(')') &&
        '('.allMatches(s).length < ')'.allMatches(s).length) {
      s = s.substring(0, s.length - 1).replaceAll(_trailingPunct, '');
    }
    return s;
  }

  void _splitElement(String text, List<LinkifyElement> out) {
    var lastEnd = 0;
    for (final m in _regex.allMatches(text)) {
      final shown = _trimTrailing(m.group(1)!);
      if (!_pathOrScheme.hasMatch(shown)) continue;
      if (m.start > lastEnd) {
        out.add(TextElement(text.substring(lastEnd, m.start)));
      }
      final url = shown.contains(_schemePrefix) ? shown : 'https://$shown';
      out.add(UrlElement(url, shown));
      lastEnd = m.start + shown.length;
    }
    if (lastEnd < text.length) {
      out.add(TextElement(text.substring(lastEnd)));
    }
  }
}

/// Email linkifier that leaves scheme URLs whole. Runs before UrlLinkifier.
class SafeEmailLinkifier extends Linkifier {
  const SafeEmailLinkifier();

  static final _emailRegex = RegExp(
    r'^(.*?)((mailto:)?[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z][A-Z]+)',
    caseSensitive: false,
    dotAll: true,
  );
  static final _whitespace = RegExp(r'\s');
  static final _schemeInToken = RegExp(r'://');
  static final _mailtoPrefix = RegExp(r'mailto:', caseSensitive: false);

  @override
  List<LinkifyElement> parse(elements, options) {
    final result = <LinkifyElement>[];
    for (final element in elements) {
      if (element is! TextElement) {
        result.add(element);
        continue;
      }
      _splitElement(element.text, result);
    }
    return result;
  }

  void _splitElement(String text, List<LinkifyElement> out) {
    final match = _emailRegex.firstMatch(text);
    if (match == null) {
      out.add(TextElement(text));
      return;
    }
    final before = match.group(1)!;
    final token = _tokenAround(text, match.start, match.end);
    if (_schemeInToken.hasMatch(text.substring(token.start, token.end))) {
      // Glued to a scheme URL: emit the whole token for UrlLinkifier.
      out.add(TextElement(text.substring(0, token.end)));
      final rest = text.substring(token.end);
      if (rest.isNotEmpty) _splitElement(rest, out);
      return;
    }
    if (before.isNotEmpty) out.add(TextElement(before));
    out.add(EmailElement(match.group(2)!.replaceFirst(_mailtoPrefix, '')));
    final rest = text.substring(match.end);
    if (rest.isNotEmpty) _splitElement(rest, out);
  }

  _TokenSpan _tokenAround(String text, int start, int end) {
    var s = start;
    while (s > 0 && !_whitespace.hasMatch(text[s - 1])) {
      s--;
    }
    var e = end;
    while (e < text.length && !_whitespace.hasMatch(text[e])) {
      e++;
    }
    return _TokenSpan(s, e);
  }
}

class _TokenSpan {
  final int start;
  final int end;

  const _TokenSpan(this.start, this.end);
}
