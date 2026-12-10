import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:http/http.dart' show ClientException;

import '../services/emote_cache_manager.dart';
import '../services/emote_images.dart';
import '../util/log.dart';
import 'emote_decode.dart';
import 'inline_emote_view.dart';

/// Disk cache for badges, avatars, and thumbnails. Their URLs are stable,
/// so staleness evicts and nothing else does: the package default would
/// cap objects at 200 and churn hot badges to save disk nobody misses.
/// Same key as the default, so existing files stay valid.
class BadgeDiskCache {
  BadgeDiskCache._();

  static const stalePeriod = Duration(days: 30);

  /// No object cap: 200 hot badges would evict each other daily.
  static const maxNrOfCacheObjects = 1 << 30;

  static Config get config =>
      Config('libCachedImageData', stalePeriod: stalePeriod, maxNrOfCacheObjects: maxNrOfCacheObjects);

  static final CacheManager instance = CacheManager(config);
}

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
  /// decoder rejects. IO errors, timeouts and 5xx keep the short retry.
  static bool isPermanent(Object error) {
    if (error is HttpExceptionWithStatus) {
      final code = error.statusCode;
      return code < 500 && code != 408 && code != 429;
    }
    if (error is IOException || error is TimeoutException || error is ClientException) {
      return false;
    }
    return true;
  }

  void record(String url, {required bool permanent}) {
    final strikes = (_entries.remove(url)?.strikes ?? 0) + 1;
    final delay = permanent
        ? permanentDelay
        : Duration(
            seconds: (transientBase.inSeconds * (1 << (strikes - 1).clamp(0, 16))).clamp(0, transientCap.inSeconds),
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

/// Byte owner for loop-routed badges, over the same disk repo the stock path
/// writes, with the emote byte budget trimming badge frames like emote frames.
final EmoteImages _loopImages = EmoteImages(cacheManager: EmoteCacheManager(BadgeDiskCache.config));

/// Animated-badge routing, memoized per URL on a sniff of the cached bytes.
/// A disk miss stays unknown and retries when the stock load lands or a
/// later rebuild asks again.
class BadgeAnimationMemo {
  static final Map<String, bool> _animated = {};
  static final Map<String, Future<bool?>> _pending = {};

  /// Test seam replacing the disk read. Null in production.
  @visibleForTesting
  static Future<Uint8List?> Function(String url)? debugBytesLookup;

  /// The memoized verdict: true animated, false static, null unknown.
  static bool? verdict(String url) => _animated[url];

  /// Starts or joins the sniff for [url]. Resolves true, false, or null
  /// when the bytes are not on disk yet.
  static Future<bool?> sniff(String url) => _pending.putIfAbsent(url, () async {
    try {
      final bytes = await (debugBytesLookup?.call(url) ?? _readFromDisk(url));
      if (bytes == null) return null;
      final animated = webpIsAnimated(bytes);
      _animated[url] = animated;
      return animated;
    } finally {
      _pending.remove(url);
    }
  });

  static Future<Uint8List?> _readFromDisk(String url) async {
    final info = await BadgeDiskCache.instance.getFileFromCache(url);
    return info?.file.readAsBytes();
  }

  @visibleForTesting
  static void reset() {
    _animated.clear();
    _pending.clear();
    debugBytesLookup = null;
  }
}

/// A badge image that requests nothing while [BadgeLoadBackoff] holds its URL
/// off, so a dead URL costs one failed load instead of one per rebuilt row.
/// A badge that sniffs animated from its cached bytes rides the emote loop
/// instead: grid-aligned playback and a one-cycle capture replace the stock
/// player's endless per-frame decode. Circular badges keep the stock path for
/// its cover fit.
class BadgeImage extends StatefulWidget {
  const BadgeImage({super.key, required this.url, required this.size, required this.circular});

  final String url;
  final double size;
  final bool circular;

  @override
  State<BadgeImage> createState() => _BadgeImageState();
}

class _BadgeImageState extends State<BadgeImage> {
  bool _looped = false;

  @override
  void initState() {
    super.initState();
    _looped = BadgeAnimationMemo.verdict(widget.url) == true;
    _sniff();
  }

  @override
  void didUpdateWidget(BadgeImage old) {
    super.didUpdateWidget(old);
    if (old.url == widget.url) return;
    _looped = BadgeAnimationMemo.verdict(widget.url) == true;
    _sniff();
  }

  Future<void> _sniff() async {
    final url = widget.url;
    final verdict = BadgeAnimationMemo.verdict(url) ?? await BadgeAnimationMemo.sniff(url);
    if (!mounted || url != widget.url || verdict != true || _looped) return;
    setState(() => _looped = true);
  }

  @override
  Widget build(BuildContext context) {
    final blank = SizedBox(width: widget.size, height: widget.size);
    if (BadgeLoadBackoff.instance.isBlocked(widget.url)) return blank;
    if (_looped && !widget.circular) {
      return InlineEmoteView(url: widget.url, width: widget.size, height: widget.size, images: _loopImages);
    }
    return CachedNetworkImage(
      imageUrl: widget.url,
      cacheManager: BadgeDiskCache.instance,
      width: widget.size,
      height: widget.size,
      fit: widget.circular ? BoxFit.cover : BoxFit.contain,
      fadeInDuration: Duration.zero,
      placeholder: (_, _) => blank,
      imageBuilder: (_, image) {
        BadgeLoadBackoff.instance.forget(widget.url);
        // The load put the bytes on disk, so the sniff can decide now
        // instead of waiting for the next row rebuild.
        _sniff();
        return Image(
          image: image,
          width: widget.size,
          height: widget.size,
          fit: widget.circular ? BoxFit.cover : BoxFit.contain,
          filterQuality: FilterQuality.low,
        );
      },
      errorWidget: (_, failedUrl, error) {
        logDebug('Badge image load failed: $failedUrl - $error');
        BadgeLoadBackoff.instance.record(failedUrl, permanent: BadgeLoadBackoff.isPermanent(error));
        return blank;
      },
    );
  }
}
