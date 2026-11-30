import 'dart:async';
import 'dart:collection';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart'
    show HttpExceptionWithStatus;
import 'package:flutter_svg/flutter_svg.dart';
import 'package:http/http.dart' show ClientException;

import '../color_utils.dart';
import '../emotes/emote.dart';
import '../models/twitch_badge.dart';
import '../models/twitch_message.dart';
import '../util/constants.dart';
import '../services/emote_manager.dart';
import '../services/image_embed_hosts.dart';
import '../services/link_whitelist.dart';
import '../services/third_party_badge_service.dart';
import '../services/twitch_badge_service.dart';
import '../util/log.dart';
import '../util/settings.dart' show NameCopyGesture;
import 'emote_text.dart';

/// Per-URL memory of failed badge loads, so a dead URL is not refetched by
/// every row that builds it. A permanent failure (404, 410, undecodable bytes)
/// waits [permanentDelay]; a transient one starts at [transientBase] and
/// doubles per consecutive failure up to [transientCap]. Bounded to
/// [maxEntries], oldest first. Time comes from `package:clock`.
class BadgeLoadBackoff {
  static const permanentDelay = Duration(minutes: 30);
  static const transientBase = Duration(seconds: 30);
  static const transientCap = Duration(minutes: 10);
  static const maxEntries = 512;

  /// Shared by chat rows, thread panels and user cards.
  static final BadgeLoadBackoff instance = BadgeLoadBackoff();

  final Map<String, ({DateTime until, int strikes})> _entries = {};

  /// Whether [url] failed recently enough that it must not be requested yet.
  bool isBlocked(String url) {
    final entry = _entries[url];
    return entry != null && clock.now().isBefore(entry.until);
  }

  /// Whether [error] never recovers: a gone URL (404, 410) or bytes the image
  /// decoder rejects. Socket errors, timeouts and 5xx keep the short retry.
  static bool isPermanent(Object error) {
    if (error is HttpExceptionWithStatus) {
      final code = error.statusCode;
      return code < 500 && code != 408 && code != 429;
    }
    return error is! TimeoutException && error is! ClientException;
  }

  void record(String url, {required bool permanent}) {
    final strikes = (_entries.remove(url)?.strikes ?? 0) + 1;
    final delay = permanent
        ? permanentDelay
        : Duration(
            seconds:
                (transientBase.inSeconds * (1 << (strikes - 1).clamp(0, 16)))
                    .clamp(0, transientCap.inSeconds),
          );
    _entries[url] = (until: clock.now().add(delay), strikes: strikes);
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  /// Forgets [url] after a good load, so a later failure starts from the base.
  void forget(String url) => _entries.remove(url);

  void clear() => _entries.clear();
}

class MessageBuilder {
  final EmoteLookupSource emoteSource;
  final TwitchBadgeService badgeService;
  final ThirdPartyBadgeService thirdPartyBadgeService;
  final void Function(List<Emote>) onShowEmoteSheet;
  final LinkWhitelist linkWhitelist;

  /// Hosts that serve raw images without an extension.
  final ImageEmbedHosts imageHosts;

  /// Whether Giphy attachments render inline. Off falls back to plain text.
  bool showGifs;

  /// Inline Giphy box height at textScale 1.0; width derives from 3:2 aspect.
  double gifHeight;

  /// Whether image links get an expand icon. Previews render outside the
  /// cached spans (tile column), so only the icon joins the cache key.
  bool showImages;

  /// Whether animated Twitch emotes play. Off renders them frozen through
  /// the custom pipeline; on renders them via the stock image provider.
  /// Joins the cache key so flips recompute spans lazily.
  bool animateGifs;

  /// Whether FFZ modifier effects apply. Joins the cache key.
  bool ffzEffects = true;

  /// Whether BTTV prefix modifiers (`w!`, `h!` ...) apply. Joins the cache
  /// key.
  bool bttvModifiers = true;

  /// Inline image preview max height at textScale 1.0.
  double imageHeight;

  /// Weight of chat body text. Rows read it; spans carry no weight, so it
  /// stays out of the cache key.
  FontWeight fontWeight = FontWeight.w400;

  /// How a tap on a name copies the username. Off opens the user card on
  /// the first tap instead of waiting out the double-tap window.
  NameCopyGesture nameCopyGesture = NameCopyGesture.off;

  /// Tap handler for email spans (copy + feedback). Null copies silently.
  void Function(String email)? onEmailTap;

  MessageBuilder({
    required this.emoteSource,
    required this.badgeService,
    required this.thirdPartyBadgeService,
    required this.onShowEmoteSheet,
    LinkWhitelist? linkWhitelist,
    ImageEmbedHosts? imageHosts,
    this.showGifs = kGiphyInlineEnabledDefault,
    this.gifHeight = kGiphyInlineHeightDefault,
    this.showImages = kImageEmbedEnabledDefault,
    this.imageHeight = kImageEmbedHeightDefault,
    this.animateGifs = true,
  }) : linkWhitelist = linkWhitelist ?? LinkWhitelist.instance,
       imageHosts = imageHosts ?? ImageEmbedHosts.instance;

  // Render memos live here, not on the messages: the buffer stays plain data.
  // Each is a bounded LRU, so scrolling a long buffer keeps only recent spans.
  final _bodyCache = _SpanLru<_BodySpans>();
  final _badgeCache = _SpanLru<_BadgeSpans>();

  /// Inputs the cached spans depend on. Emote tokens bake onto the message at
  /// ingest, so a catalog change alone does not invalidate spans; only badge
  /// data, link prefs, and gif/image prefs join the key. A token
  /// reassignment (a late catalog, or a replaced emote) invalidates through
  /// the stored token identity instead.
  _SpanKey _spanKey(double scale) => (
    badges: badgeService.version,
    links: linkWhitelist.revision,
    imageHosts: imageHosts.revision,
    email: onEmailTap != null,
    gifHeight: showGifs ? gifHeight : null,
    images: showImages,
    animate: animateGifs,
    ffzEffects: ffzEffects,
    bttvModifiers: bttvModifiers,
    scale: scale,
  );

  List<InlineSpan> buildMessageSpans(
    TwitchMessage msg,
    String channel,
    Color surface, {
    bool colored = false,
    double textScale = 1.0,
    void Function(String url)? onImageTap,
  }) {
    // Tile-bound image callbacks must not ride the shared cache: panels reuse
    // message objects, and a cached closure would toggle the wrong tile.
    if (onImageTap != null) {
      final fresh = _computeMessageSpans(
        msg,
        channel,
        scale: textScale,
        onImageTap: onImageTap,
      );
      if (!colored) return fresh;
      return _recolor(fresh, _textStyle(msg, surface, textScale));
    }
    final key = _spanKey(textScale);
    var cached = _bodyCache.get(msg);
    if (cached == null ||
        cached.key != key ||
        !identical(cached.tokens, msg.emoteTokens)) {
      final fresh = _computeMessageSpans(msg, channel, scale: textScale);
      // Link and email spans own TapGestureRecognizers that have no dispose
      // hook on message eviction, so never cache them. Link-heavy messages
      // rebuild per tile instead of leaking recognizers per message.
      if (_containsRecognizer(fresh)) {
        if (!colored) return fresh;
        return _recolor(fresh, _textStyle(msg, surface, textScale));
      }
      cached = _bodyCache.put(msg, _BodySpans(fresh, key, msg.emoteTokens));
    }
    return colored ? _cachedColored(cached, msg, surface) : cached.spans;
  }

  /// Action-message spans recolored once per sender color and surface, so
  /// cached rows skip the color parse and span copies on rebuild.
  List<InlineSpan> _cachedColored(
    _BodySpans entry,
    TwitchMessage msg,
    Color surface,
  ) {
    final colored = entry.colored;
    if (colored != null &&
        entry.coloredFrom == msg.color &&
        entry.coloredSurface == surface) {
      return colored;
    }
    entry
      ..coloredFrom = msg.color
      ..coloredSurface = surface;
    return entry.colored = _recolor(
      entry.spans,
      _textStyle(msg, surface, entry.key.scale),
    );
  }

  /// Whether [spans] is the shared cached body list for [msg], so the tile
  /// knows not to own (and dispose) it.
  bool bodyIsCached(TwitchMessage msg, List<InlineSpan> spans) {
    final cached = _bodyCache.get(msg);
    return cached != null &&
        (identical(cached.spans, spans) || identical(cached.colored, spans));
  }

  bool _containsRecognizer(List<InlineSpan> spans) {
    for (final span in spans) {
      if (span is TextSpan) {
        if (span.recognizer != null) return true;
        if (span.children != null && _containsRecognizer(span.children!)) {
          return true;
        }
      }
    }
    return false;
  }

  /// Body style for action (/me) messages: the sender's color.
  TextStyle _textStyle(TwitchMessage msg, Color surface, double textScale) =>
      TextStyle(
        fontSize: 14 * textScale,
        color: parseColor(msg.color, background: surface),
        decoration: TextDecoration.none,
      );

  List<InlineSpan> _recolor(List<InlineSpan> spans, TextStyle style) {
    return [
      for (final span in spans)
        // Links keep blue style (repainting hides clickability).
        if (span is TextSpan && span.recognizer == null)
          TextSpan(text: span.text, style: style)
        else
          span,
    ];
  }

  /// Bakes [msg]'s emote tokens if they are not set, so a caller can read the
  /// spans before the body builds. Partial until the catalogs land and a
  /// shared-chat source resolves, as in the body path.
  List<EmoteToken>? ensureEmoteTokens(TwitchMessage msg, String channel) {
    if (msg.emoteTokens != null || msg.isSystem) return msg.emoteTokens;
    // Shared-chat: resolve emotes against source channel's set.
    final source = msg.sourceBroadcasterId;
    final sourceLogin = source == null
        ? null
        : badgeService.resolveChannelLogin(source);
    final lookupChannel = sourceLogin ?? channel;
    msg.emoteTokens = emoteSource.parseMessageEmotes(
      msg,
      lookupChannel: lookupChannel,
    );
    // An unresolved source parses against the local channel, which is not
    // final: the row heals once the source login and its set land.
    msg.emotesPartial =
        (source != null && sourceLogin == null) ||
        !emoteSource.catalogComplete(lookupChannel);
    return msg.emoteTokens;
  }

  List<InlineSpan> _computeMessageSpans(
    TwitchMessage msg,
    String channel, {
    double scale = 1.0,
    void Function(String url)? onImageTap,
  }) {
    // Shared-chat: resolve emotes against source channel's set.
    final lookupChannel = msg.sourceBroadcasterId != null
        ? badgeService.resolveChannelLogin(msg.sourceBroadcasterId!) ?? channel
        : channel;
    // Tokens baked at ingest: the row renders what it arrived with, never
    // recomputed. Null (restored threads, archive rows) parses once against
    // the live mixer here and sticks, partial while catalogs are still
    // landing so a later commit can heal it. System rows parse to null and
    // fall back to the live lookup below.
    final resolved = ensureEmoteTokens(msg, channel);
    final channelEmotes = resolved == null
        ? emoteSource.lookup(lookupChannel, msg.userId)
        : null;
    final emoteScale = msg.isGigantifiedEmote ? kGigantifiedEmoteScale : 1.0;
    // Giphy toggle off falls back to plain text (same as no attachments).
    final gifs = showGifs ? msg.gifAttachments : null;
    if (gifs == null || gifs.isEmpty) {
      return EmoteText.build(
        text: msg.text,
        twitchPositions: msg.emotePositions,
        channelEmotes: channelEmotes,
        resolvedTokens: resolved,
        onEmoteTap: onShowEmoteSheet,
        scale: scale,
        emoteScale: emoteScale,
        linkWhitelist: linkWhitelist.entries,
        imageHosts: imageHosts.resolvedEntries,
        onEmailTap: onEmailTap,
        showImages: showImages,
        onImageTap: onImageTap,
        animateGifs: animateGifs,
        ffzEffects: ffzEffects,
        bttvModifiers: bttvModifiers,
        emoteImages: emoteSource.images,
      );
    }
    // GIF messages: splice inline GIF images over their text ranges; GIF wins
    // over emotes/text in its range, gaps render through the normal path.
    final sorted = [...gifs]
      ..sort((a, b) => a.startIndex.compareTo(b.startIndex));
    final spans = <InlineSpan>[];
    var cursor = 0;

    void addGap(String gap, int gapStart) {
      if (gap.isEmpty) return;
      final gapEnd = gapStart + gap.length;
      final inner = <EmotePosition>[];
      for (final p in msg.emotePositions ?? const <EmotePosition>[]) {
        if (p.startIndex >= gapStart && p.endIndex <= gapEnd) {
          inner.add(
            EmotePosition(
              emoteId: p.emoteId,
              startIndex: p.startIndex - gapStart,
              endIndex: p.endIndex - gapStart,
              emoteCode: p.emoteCode,
            ),
          );
        }
      }
      // Rebase the frozen tokens onto this gap's text.
      final gapTokens = resolved == null
          ? null
          : <EmoteToken>[
              for (final t in resolved)
                if (t.start >= gapStart && t.end <= gapEnd)
                  EmoteToken(
                    emote: t.emote,
                    text: t.text,
                    start: t.start - gapStart,
                    end: t.end - gapStart,
                  ),
            ];
      spans.addAll(
        EmoteText.build(
          text: gap,
          twitchPositions: inner.isEmpty ? null : inner,
          channelEmotes: channelEmotes,
          resolvedTokens: gapTokens,
          onEmoteTap: onShowEmoteSheet,
          scale: scale,
          emoteScale: emoteScale,
          linkWhitelist: linkWhitelist.entries,
          imageHosts: imageHosts.resolvedEntries,
          onEmailTap: onEmailTap,
          showImages: showImages,
          onImageTap: onImageTap,
          animateGifs: animateGifs,
          ffzEffects: ffzEffects,
          bttvModifiers: bttvModifiers,
          emoteImages: emoteSource.images,
        ),
      );
    }

    for (final gif in sorted) {
      if (gif.startIndex < cursor) continue;
      if (gif.startIndex > msg.text.length || gif.endIndex > msg.text.length) {
        continue;
      }
      addGap(msg.text.substring(cursor, gif.startIndex), cursor);
      spans.add(_buildGifSpan(gif.url, scale));
      cursor = gif.endIndex;
    }
    addGap(msg.text.substring(cursor), cursor);
    return spans;
  }

  /// Inline chat GIF. Fixed box with contain fit. Memory-only stock provider
  /// ([NetworkImage], no disk): Giphy GIFs are sparse one-offs, so they must
  /// not consume emote disk slots or init disk I/O during span build.
  /// Always animates (ignores the animate_gifs freeze, same as before) and
  /// shares one engine decode per URL within the session.
  WidgetSpan _buildGifSpan(String url, double scale) {
    final height = gifHeight * scale;
    final width = gifHeight * 1.5 * scale;
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Image(
          key: ValueKey(url),
          image: NetworkImage(url),
          width: width,
          height: height,
          fit: BoxFit.contain,
          gaplessPlayback: true,
          // Same static gray as every other placeholder app-wide.
          loadingBuilder: (_, child, progress) => progress == null
              ? child
              : Container(
                  width: width,
                  height: height,
                  decoration: BoxDecoration(
                    color: kEmotePlaceholderGray,
                    borderRadius: BorderRadius.circular(
                      kEmotePlaceholderRadius,
                    ),
                  ),
                ),
          errorBuilder: (_, _, _) => SizedBox(width: width, height: height),
        ),
      ),
    );
  }

  List<WidgetSpan> buildBadgeSpans(
    String channel,
    TwitchMessage msg, {
    double badgeScale = 1.0,
  }) {
    // Badge cache depends on third-party data, shared-chat lookup, and scale.
    final _BadgeKey key = (
      thirdPartyBadgeService.version,
      badgeService.version,
      badgeScale,
    );
    final cached = _badgeCache.get(msg);
    if (cached != null && cached.key == key) return cached.spans;
    final spans = _computeBadgeSpans(channel, msg, badgeScale);
    _badgeCache.put(msg, _BadgeSpans(spans, key));
    return spans;
  }

  /// Channel-active badges for one message, newest resolution wins. Shared
  /// chat avatar first, Twitch sets in tag order (unresolvable skipped),
  /// then one third-party badge.
  List<CardBadge> resolveCardBadges(String channel, TwitchMessage msg) {
    List<CardBadge>? out;
    final sharedChannelId = msg.sharedChatChannelId ?? msg.sourceBroadcasterId;
    if (sharedChannelId != null) {
      final avatarUrl = badgeService.resolveChannelAvatar(sharedChannelId);
      if (avatarUrl != null) {
        (out ??= <CardBadge>[]).add(
          CardBadge(
            url: avatarUrl,
            label:
                badgeService.resolveChannelDisplayName(sharedChannelId) ?? '',
            circular: true,
          ),
        );
      }
    }
    final badges = msg.badges;
    if (badges != null) {
      for (final badge in badges) {
        final version =
            badge.drawn ??
            badgeService.resolveBadge(channel, badge.setId, badge.versionId);
        if (version == null) continue;
        (out ??= <CardBadge>[]).add(
          CardBadge(
            url: version.imageUrl,
            label: version.title ?? _humanizeSetId(badge.setId),
            months: badge.months,
            versionMonths: int.tryParse(badge.versionId),
          ),
        );
      }
    }
    if (msg.userId != null) {
      final tp = thirdPartyBadgeService.resolveBadge(msg.userId!);
      if (tp != null) {
        (out ??= <CardBadge>[]).add(CardBadge(url: tp.url, label: tp.name));
      }
    }
    return out ?? const <CardBadge>[];
  }

  List<WidgetSpan> _computeBadgeSpans(
    String channel,
    TwitchMessage msg,
    double badgeScale,
  ) {
    final badges = resolveCardBadges(channel, msg);
    if (badges.isEmpty) return const <WidgetSpan>[];
    final badgeSize = 18.0 * badgeScale;
    final spans = <WidgetSpan>[];
    for (final badge in badges) {
      // BTTV serves its badges as SVG only, which the image decoder can't
      // read.
      final image = badge.isSvg
          ? SvgPicture.network(
              badge.url,
              width: badgeSize,
              height: badgeSize,
              placeholderBuilder: (_) =>
                  SizedBox(width: badgeSize, height: badgeSize),
            )
          : _BadgeImage(
              url: badge.url,
              size: badgeSize,
              circular: badge.circular,
            );
      spans.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Semantics(
            label: badge.label,
            child: Padding(
              padding: const EdgeInsets.only(right: 2),
              child: badge.circular ? ClipOval(child: image) : image,
            ),
          ),
        ),
      );
    }

    return spans;
  }
}

/// A badge image that requests nothing while [BadgeLoadBackoff] holds its URL
/// off, so a dead URL costs one failed load instead of one per rebuilt row.
class _BadgeImage extends StatelessWidget {
  const _BadgeImage({
    required this.url,
    required this.size,
    required this.circular,
  });

  final String url;
  final double size;
  final bool circular;

  @override
  Widget build(BuildContext context) {
    final blank = SizedBox(width: size, height: size);
    if (BadgeLoadBackoff.instance.isBlocked(url)) return blank;
    return CachedNetworkImage(
      imageUrl: url,
      width: size,
      height: size,
      fit: circular ? BoxFit.cover : BoxFit.contain,
      fadeInDuration: Duration.zero,
      placeholder: (_, _) => blank,
      imageBuilder: (_, image) {
        BadgeLoadBackoff.instance.forget(url);
        return Image(
          image: image,
          width: size,
          height: size,
          fit: circular ? BoxFit.cover : BoxFit.contain,
          filterQuality: FilterQuality.low,
        );
      },
      errorWidget: (_, failedUrl, error) {
        logDebug('Badge image load failed: $failedUrl - $error');
        BadgeLoadBackoff.instance.record(
          failedUrl,
          permanent: BadgeLoadBackoff.isPermanent(error),
        );
        return blank;
      },
    );
  }
}

/// "sub-gifter" -> "Sub gifter", for badges Helix sent without a title.
String _humanizeSetId(String setId) {
  final words = setId.replaceAll(RegExp(r'[-_]'), ' ').trim();
  if (words.isEmpty) return setId;
  return '${words[0].toUpperCase()}${words.substring(1)}';
}

typedef _SpanKey = ({
  int badges,
  int links,
  int imageHosts,
  bool email,
  double? gifHeight,
  bool images,
  bool animate,
  bool ffzEffects,
  bool bttvModifiers,
  double scale,
});

/// Identity-keyed LRU of render memos, evicting the least recently used past
/// [cap] entries.
class _SpanLru<V> {
  static const cap = 1000;
  final _map = LinkedHashMap<TwitchMessage, V>.identity();

  V? get(TwitchMessage msg) {
    final v = _map.remove(msg);
    if (v != null) _map[msg] = v;
    return v;
  }

  V put(TwitchMessage msg, V value) {
    _map.remove(msg);
    _map[msg] = value;
    if (_map.length > cap) _map.remove(_map.keys.first);
    return value;
  }
}

class _BodySpans {
  _BodySpans(this.spans, this.key, this.tokens);

  final List<InlineSpan> spans;
  final _SpanKey key;

  /// Token list the spans were built from. A restamp assigns a new list,
  /// which is the only emote-driven invalidation; catalog changes alone
  /// keep the identity and the freeze.
  final List<EmoteToken>? tokens;

  /// [spans] in the sender's color for action rows, and what it was built
  /// for.
  List<InlineSpan>? colored;
  String? coloredFrom;
  Color? coloredSurface;
}

/// Inputs the cached badge spans depend on: the third-party and Twitch badge
/// versions, and the scale the badges draw at.
typedef _BadgeKey = (int, int, double);

class _BadgeSpans {
  _BadgeSpans(this.spans, this.key);

  final List<WidgetSpan> spans;
  final _BadgeKey key;
}
