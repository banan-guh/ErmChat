import 'dart:collection';

class BadgeVersion {
  final String imageUrl;

  /// Display name from Helix, like "6-Month Subscriber".
  final String? title;

  /// How the badge is earned, as Helix words it. Null for sets fetched
  /// before this field was kept.
  final String? description;

  const BadgeVersion({required this.imageUrl, this.title, this.description});

  Map<String, dynamic> toJson() => {
    'imageUrl': imageUrl,
    if (title != null) 'title': title,
    if (description != null) 'description': description,
  };

  factory BadgeVersion.fromJson(Map<String, dynamic> json) => BadgeVersion(
    imageUrl: json['imageUrl'] as String? ?? '',
    title: json['title'] as String?,
    description: json['description'] as String?,
  );
}

class BadgeSet {
  final Map<String, BadgeVersion> versions;

  const BadgeSet({required this.versions});
}

class MessageBadge {
  final String setId;
  final String versionId;

  /// Subscriber months from the `badge-info` tag; null for other badges.
  final int? months;

  /// The image and title an archived row had; null draws today's.
  final BadgeVersion? drawn;

  const MessageBadge({required this.setId, required this.versionId, this.months, this.drawn});
}

/// Bounded canonical store for badge set and version ids. Dozens of distinct
/// values repeat across messages, so decoded rows share one instance each.
/// FIFO eviction keeps the table small and clearing it stays safe because
/// equality never depends on identity.
class BadgeStringIntern {
  static final LinkedHashMap<String, String> _sets = LinkedHashMap();
  static final LinkedHashMap<String, String> _versions = LinkedHashMap();

  /// Max ids kept per table before the oldest leaves.
  static const int limit = 256;

  /// Canonical instance of a badge set id.
  static String internSet(String value) {
    final held = _sets[value];
    if (held != null) return held;
    _sets[value] = value;
    if (_sets.length > limit) _sets.remove(_sets.keys.first);
    return value;
  }

  /// Canonical instance of a badge version id.
  static String internVersion(String value) {
    final held = _versions[value];
    if (held != null) return held;
    _versions[value] = value;
    if (_versions.length > limit) _versions.remove(_versions.keys.first);
    return value;
  }

  /// Drops every held id. Rows keep equal values and still compare the same.
  static void clear() {
    _sets.clear();
    _versions.clear();
  }
}

/// Where a card badge comes from, so its sheet can name the type when Twitch
/// ships no description.
enum CardBadgeKind { twitch, thirdParty, sharedChat }

/// Badge resolved for non-chat surfaces (user card). Same order and
/// fallback rules as the chat row: shared-chat avatar, Twitch sets in tag
/// order, one third-party badge.
class CardBadge {
  final String url;

  /// Empty when the badge has no name; the card supplies a localized fallback.
  final String label;

  /// How the badge is earned; null for third-party badges and for sets
  /// fetched before Helix's description was kept.
  final String? description;

  final CardBadgeKind kind;

  /// Subscriber months from the `badge-info` tag; null for other badges.
  final int? months;

  /// Month milestone encoded in the badge version, so a matching count is
  /// already in the badge name and needs no suffix.
  final int? versionMonths;
  final bool circular;

  const CardBadge({
    required this.url,
    required this.label,
    this.description,
    this.kind = CardBadgeKind.twitch,
    this.months,
    this.versionMonths,
    this.circular = false,
  });

  bool get isSvg => Uri.tryParse(url)?.path.endsWith('.svg') ?? false;
}
