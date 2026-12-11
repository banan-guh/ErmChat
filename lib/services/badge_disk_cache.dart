import 'package:flutter_cache_manager/flutter_cache_manager.dart';

import 'emote_cache_manager.dart';
import 'emote_images.dart';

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

/// Byte owner for loop-routed badges over the badge disk repo, with the
/// emote byte budget trimming badge frames like emote frames.
final EmoteImages badgeEmoteImages = EmoteImages(cacheManager: EmoteCacheManager(BadgeDiskCache.config));
