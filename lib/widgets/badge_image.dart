import 'dart:async';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:http/http.dart' show ClientException;

import '../util/log.dart';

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

/// A badge image that requests nothing while [BadgeLoadBackoff] holds its URL
/// off, so a dead URL costs one failed load instead of one per rebuilt row.
class BadgeImage extends StatelessWidget {
  const BadgeImage({super.key, required this.url, required this.size, required this.circular});

  final String url;
  final double size;
  final bool circular;

  @override
  Widget build(BuildContext context) {
    final blank = SizedBox(width: size, height: size);
    if (BadgeLoadBackoff.instance.isBlocked(url)) return blank;
    return CachedNetworkImage(
      imageUrl: url,
      cacheManager: BadgeDiskCache.instance,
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
        BadgeLoadBackoff.instance.record(failedUrl, permanent: BadgeLoadBackoff.isPermanent(error));
        return blank;
      },
    );
  }
}
