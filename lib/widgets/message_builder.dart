import 'dart:collection';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_svg/flutter_svg.dart';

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
import '../util/settings.dart' show NameCopyGesture;
import 'badge_image.dart';
import 'emote_text.dart';
import 'emote_url_provider.dart';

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
  /// cached spans, so only the icon joins the cache key.
  bool showImages;

  /// Whether animated Twitch emotes play. Off freezes them; flips join the key.
  bool animateGifs;

  /// Whether FFZ modifier effects apply. Joins the cache key.
  bool ffzEffects = true;

  /// Whether BTTV prefix modifiers (`w!`, `h!` ...) apply. Joins the key.
  bool bttvModifiers = true;

  /// Inline image preview max height at textScale 1.0.
  double imageHeight;

  /// Chat body text weight; spans carry none, so it stays out of the key.
  FontWeight fontWeight = FontWeight.w400;

  /// Name-tap copy gesture. Off opens the user card on the first tap.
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

  // Render memos live here so the buffer stays plain data; bounded LRUs.
  final _bodyCache = _SpanLru<_BodySpans>();
  final _badgeCache = _SpanLru<_BadgeSpans>();

  /// Parsed action-row sender colors, keyed by raw color and surface. Bounded
  /// because colors arrive from the wire rather than a fixed palette.
  final _actionColors = <(String?, Color), Color?>{};
  static const _actionColorsKept = 64;

  /// Inputs the cached spans depend on. Tokens bake at ingest, so catalog
  /// changes alone never invalidate; reassignment and rebuilt tap handlers
  /// invalidate by identity.
  _SpanKey _spanKey(double scale) => (
    badges: badgeService.version,
    links: linkWhitelist.revision,
    imageHosts: imageHosts.revision,
    emailTap: onEmailTap == null ? 0 : identityHashCode(onEmailTap),
    emoteTap: identityHashCode(onShowEmoteSheet),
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
    // Tile-bound image callbacks skip the shared cache: panels reuse message
    // objects, and a cached closure would toggle the wrong tile.
    if (onImageTap != null) {
      final fresh = _computeMessageSpans(msg, channel, scale: textScale, onImageTap: onImageTap);
      if (!colored) return fresh;
      return _recolor(fresh, _textStyle(msg, surface, textScale));
    }
    // Hit path avoids the _spanKey record: tokens first, then fields.
    var cached = _bodyCache.get(msg);
    if (cached != null && identical(cached.tokens, msg.emoteTokens)) {
      final key = cached.key;
      if (key.scale == textScale &&
          key.images == showImages &&
          key.animate == animateGifs &&
          key.ffzEffects == ffzEffects &&
          key.bttvModifiers == bttvModifiers &&
          key.badges == badgeService.version &&
          key.links == linkWhitelist.revision &&
          key.imageHosts == imageHosts.revision &&
          key.emoteTap == identityHashCode(onShowEmoteSheet) &&
          key.emailTap == (onEmailTap == null ? 0 : identityHashCode(onEmailTap)) &&
          key.gifHeight == (showGifs ? gifHeight : null)) {
        return colored ? _cachedColored(cached, msg, surface) : cached.spans;
      }
    }
    {
      final key = _spanKey(textScale);
      if (cached == null || cached.key != key || !identical(cached.tokens, msg.emoteTokens)) {
        final fresh = _computeMessageSpans(msg, channel, scale: textScale);
        // Link and email spans own undisposed recognizers, so never cache them;
        // link-heavy messages rebuild per tile instead of leaking per message.
        if (_containsRecognizer(fresh)) {
          if (!colored) return fresh;
          return _recolor(fresh, _textStyle(msg, surface, textScale));
        }
        cached = _bodyCache.put(msg, _BodySpans(fresh, key, msg.emoteTokens));
      }
    }
    return colored ? _cachedColored(cached, msg, surface) : cached.spans;
  }

  /// Action-message spans recolored once per sender color and surface, so
  /// cached rows skip the color parse and span copies on rebuild.
  List<InlineSpan> _cachedColored(_BodySpans entry, TwitchMessage msg, Color surface) {
    final colored = entry.colored;
    if (colored != null && entry.coloredFrom == msg.color && entry.coloredSurface == surface) {
      return colored;
    }
    entry
      ..coloredFrom = msg.color
      ..coloredSurface = surface;
    return entry.colored = _recolor(entry.spans, _textStyle(msg, surface, entry.key.scale));
  }

  /// Whether [spans] is the shared cached body list, so the tile never owns it.
  bool bodyIsCached(TwitchMessage msg, List<InlineSpan> spans) {
    final cached = _bodyCache.get(msg);
    return cached != null && (identical(cached.spans, spans) || identical(cached.colored, spans));
  }

  bool _containsRecognizer(List<InlineSpan> spans) {
    // Flat scan first: bodies are usually plain and emote spans with no
    // children, so this returns without any extra allocation.
    List<InlineSpan>? stack;
    for (final span in spans) {
      if (span is TextSpan) {
        if (span.recognizer != null) return true;
        final children = span.children;
        if (children != null && children.isNotEmpty) {
          (stack ??= <InlineSpan>[]).addAll(children);
        }
      }
    }
    while (stack != null && stack.isNotEmpty) {
      final span = stack.removeLast();
      if (span is TextSpan) {
        if (span.recognizer != null) return true;
        final children = span.children;
        if (children != null && children.isNotEmpty) stack.addAll(children);
      }
    }
    return false;
  }

  /// Action-message style keyed by sender color and surface, so cached rows
  /// skip the color parse on rebuild. A hit refreshes recency; nulls
  /// recompute cheaply (early return, no normalize).
  TextStyle _textStyle(TwitchMessage msg, Color surface, double textScale) {
    final key = (msg.color, surface);
    var color = _actionColors.remove(key);
    color ??= parseColor(msg.color, background: surface);
    _actionColors[key] = color;
    if (_actionColors.length > _actionColorsKept) {
      _actionColors.remove(_actionColors.keys.first);
    }
    return TextStyle(fontSize: 14 * textScale, color: color, decoration: TextDecoration.none);
  }

  List<InlineSpan> _recolor(List<InlineSpan> spans, TextStyle style) {
    // Copy only once a recolorable span turns up; empty or link-only rows
    // hand back the shared list instead of a fresh one.
    List<InlineSpan>? out;
    for (var i = 0; i < spans.length; i++) {
      final span = spans[i];
      // Links keep blue style (repainting hides clickability).
      if (span is TextSpan && span.recognizer == null) {
        out ??= List<InlineSpan>.from(spans);
        out[i] = TextSpan(text: span.text, style: style);
      }
    }
    return out ?? spans;
  }

  /// Bakes [msg]'s emote tokens when missing, or re-parses a partial row
  /// against the live catalog. Frozen complete rows keep their tokens.
  List<EmoteToken>? ensureEmoteTokens(TwitchMessage msg, String channel) {
    if (msg.isSystem) return msg.emoteTokens;
    if (msg.emoteTokens != null && !msg.emotesPartial) return msg.emoteTokens;
    final (:tokens, :complete) = reparseEmoteTokens(msg, channel);
    msg.emoteTokens = tokens;
    // Unresolved source parses against the local channel and heals later.
    msg.emotesPartial = !complete;
    return msg.emoteTokens;
  }

  /// Recomputes [msg]'s tokens against the live mixer for kernel restamps.
  /// [complete] is false while a catalog or the source login is landing.
  ({List<EmoteToken>? tokens, bool complete}) reparseEmoteTokens(TwitchMessage msg, String channel) {
    if (msg.isSystem) return (tokens: null, complete: true);
    final source = msg.sourceBroadcasterId;
    final sourceLogin = source == null ? null : badgeService.resolveChannelLogin(source);
    final lookupChannel = sourceLogin ?? channel;
    final tokens = emoteSource.parseMessageEmotes(msg, lookupChannel: lookupChannel);
    final complete = (source == null || sourceLogin != null) && emoteSource.catalogComplete(lookupChannel);
    return (tokens: tokens, complete: complete);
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
    // Ingest-baked tokens render as-is. Null rows (restored threads, archive)
    // parse once here and stick, partial until catalogs land; system rows
    // fall back to the live lookup below.
    final resolved = ensureEmoteTokens(msg, channel);
    final channelEmotes = resolved == null ? emoteSource.lookup(lookupChannel, msg.userId) : null;
    final emoteScale = msg.isGigantifiedEmote ? kGigantifiedEmoteScale : 1.0;
    // Snapshot once per message; gaps below reuse the same views.
    final whitelist = linkWhitelist.entries;
    final hosts = imageHosts.resolvedEntries;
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
        linkWhitelist: whitelist,
        imageHosts: hosts,
        onEmailTap: onEmailTap,
        showImages: showImages,
        onImageTap: onImageTap,
        animateGifs: animateGifs,
        ffzEffects: ffzEffects,
        bttvModifiers: bttvModifiers,
        emoteImages: emoteSource.images,
      );
    }
    // Splice inline GIFs over their text ranges; gaps take the normal path.
    final sorted = gifs.length < 2 ? gifs : [...gifs]
      ..sort((a, b) => a.startIndex.compareTo(b.startIndex));
    final spans = <InlineSpan>[];
    var cursor = 0;
    final positions = msg.emotePositions;

    void addGap(String gap, int gapStart) {
      if (gap.isEmpty) return;
      final gapEnd = gapStart + gap.length;
      List<EmotePosition>? inner;
      if (positions != null && positions.isNotEmpty) {
        for (final p in positions) {
          if (p.startIndex >= gapStart && p.endIndex <= gapEnd) {
            (inner ??= <EmotePosition>[]).add(
              EmotePosition(
                emoteId: p.emoteId,
                startIndex: p.startIndex - gapStart,
                endIndex: p.endIndex - gapStart,
                emoteCode: p.emoteCode,
              ),
            );
          }
        }
      }
      // Rebase frozen tokens onto this gap.
      final gapTokens = resolved == null
          ? null
          : <EmoteToken>[
              for (final t in resolved)
                if (t.start >= gapStart && t.end <= gapEnd)
                  EmoteToken(emote: t.emote, text: t.text, start: t.start - gapStart, end: t.end - gapStart),
            ];
      spans.addAll(
        EmoteText.build(
          text: gap,
          twitchPositions: inner,
          channelEmotes: channelEmotes,
          resolvedTokens: gapTokens,
          onEmoteTap: onShowEmoteSheet,
          scale: scale,
          emoteScale: emoteScale,
          linkWhitelist: whitelist,
          imageHosts: hosts,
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

  /// Inline chat GIF in a fixed box. Memory-only stock provider: Giphy GIFs
  /// are sparse one-offs, so they skip emote disk slots and span-build I/O.
  WidgetSpan _buildGifSpan(String url, double scale) {
    final height = gifHeight * scale;
    final width = gifHeight * 1.5 * scale;
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: ValueListenableBuilder<bool>(
          valueListenable: EmoteUrlProvider.playing,
          builder: (_, on, child) => TickerMode(enabled: on, child: child!),
          child: Image(
            key: ValueKey(url),
            // Fit keeps the source aspect in the decoded bitmap; exact would
            // force every GIF into the 3:2 box, which contain cannot undo.
            image: ResizeImage(
              NetworkImage(url),
              width: width.round(),
              height: height.round(),
              policy: ResizeImagePolicy.fit,
            ),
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
                      borderRadius: BorderRadius.circular(kEmotePlaceholderRadius),
                    ),
                  ),
            errorBuilder: (_, _, _) => SizedBox(width: width, height: height),
          ),
        ),
      ),
    );
  }

  List<WidgetSpan> buildBadgeSpans(String channel, TwitchMessage msg, {double badgeScale = 1.0}) {
    // Badge cache depends on the viewing channel, third-party data,
    // shared-chat lookup, and scale.
    final _BadgeKey key = (channel, thirdPartyBadgeService.version, badgeService.version, badgeScale);
    final cached = _badgeCache.get(msg);
    if (cached != null && cached.key == key) return cached.spans;
    final spans = _computeBadgeSpans(channel, msg, badgeScale);
    _badgeCache.put(msg, _BadgeSpans(spans, key));
    return spans;
  }

  /// Channel-active badges for one message: shared-chat avatar, Twitch sets
  /// in tag order, then one third-party badge.
  List<CardBadge> resolveCardBadges(String channel, TwitchMessage msg) {
    final badges = msg.badges;
    final sharedChannelId = msg.sharedChatChannelId ?? msg.sourceBroadcasterId;
    final userId = msg.userId;
    if (badges == null && sharedChannelId == null && userId == null) {
      return const <CardBadge>[];
    }
    List<CardBadge>? out;
    if (sharedChannelId != null) {
      final avatarUrl = badgeService.resolveChannelAvatar(sharedChannelId);
      if (avatarUrl != null) {
        (out ??= <CardBadge>[]).add(
          CardBadge(
            url: avatarUrl,
            label: badgeService.resolveChannelDisplayName(sharedChannelId) ?? '',
            kind: CardBadgeKind.sharedChat,
            circular: true,
          ),
        );
      }
    }
    if (badges != null) {
      for (final badge in badges) {
        final version = badge.drawn ?? badgeService.resolveBadge(channel, badge.setId, badge.versionId);
        if (version == null) continue;
        // Archived rows keep their drawn art and title. A definition stored
        // before the description was kept still borrows today's wording, so
        // the sheet explains the badge instead of showing a title alone.
        final live = badge.drawn == null ? null : badgeService.resolveBadge(channel, badge.setId, badge.versionId);
        final months = badge.months;
        (out ??= <CardBadge>[]).add(
          CardBadge(
            url: version.imageUrl,
            label: version.title ?? _humanizeSetId(badge.setId),
            description: version.description ?? live?.description,
            months: months,
            versionMonths: months == null ? null : int.tryParse(badge.versionId),
          ),
        );
      }
    }
    if (userId != null) {
      final tp = thirdPartyBadgeService.resolveBadge(userId);
      if (tp != null) {
        (out ??= <CardBadge>[]).add(CardBadge(url: tp.url, label: tp.name, kind: CardBadgeKind.thirdParty));
      }
    }
    return out ?? const <CardBadge>[];
  }

  List<WidgetSpan> _computeBadgeSpans(String channel, TwitchMessage msg, double badgeScale) {
    final badges = resolveCardBadges(channel, msg);
    if (badges.isEmpty) return const <WidgetSpan>[];
    final badgeSize = 18.0 * badgeScale;
    final spans = <WidgetSpan>[];
    for (final badge in badges) {
      // BTTV serves badges as SVG only, which the decoder can't read.
      final image = badge.isSvg
          ? SvgPicture.network(
              badge.url,
              width: badgeSize,
              height: badgeSize,
              placeholderBuilder: (_) => SizedBox(width: badgeSize, height: badgeSize),
            )
          : BadgeImage(url: badge.url, size: badgeSize, circular: badge.circular);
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

final _setIdSeparators = RegExp(r'[-_]');
final _humanizedSetIds = <String, String>{};
const _humanizedSetIdsKept = 128;

/// "sub-gifter" -> "Sub gifter", for badges Helix sent without a title.
/// Bounded because set ids arrive from the wire; a hit refreshes recency.
String _humanizeSetId(String setId) {
  final cached = _humanizedSetIds.remove(setId);
  if (cached != null) {
    _humanizedSetIds[setId] = cached;
    return cached;
  }
  final words = setId.replaceAll(_setIdSeparators, ' ').trim();
  final humanized = words.isEmpty ? setId : '${words[0].toUpperCase()}${words.substring(1)}';
  _humanizedSetIds[setId] = humanized;
  if (_humanizedSetIds.length > _humanizedSetIdsKept) {
    _humanizedSetIds.remove(_humanizedSetIds.keys.first);
  }
  return humanized;
}

typedef _SpanKey = ({
  int badges,
  int links,
  int imageHosts,
  int emailTap,
  int emoteTap,
  double? gifHeight,
  bool images,
  bool animate,
  bool ffzEffects,
  bool bttvModifiers,
  double scale,
});

/// Identity-keyed LRU of render memos, capped at [cap] entries.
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

  /// Token list the spans were built from. A restamp assigns a new list, the
  /// only emote-driven invalidation.
  final List<EmoteToken>? tokens;

  /// [spans] recolored for action rows, plus what it was built for.
  List<InlineSpan>? colored;
  String? coloredFrom;
  Color? coloredSurface;
}

/// Inputs the cached badge spans depend on: viewing channel, badge versions and draw scale.
typedef _BadgeKey = (String, int, int, double);

class _BadgeSpans {
  _BadgeSpans(this.spans, this.key);

  final List<WidgetSpan> spans;
  final _BadgeKey key;
}
