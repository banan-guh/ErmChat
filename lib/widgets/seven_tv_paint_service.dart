import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart' show Color, Matrix4, Offset, Shader, Size;
import 'package:flutter/painting.dart'
    show ImageConfiguration, ImageInfo, ImageStream, ImageStreamCompleterHandle, ImageStreamListener;
import 'package:http/http.dart' as http;

import '../util/log.dart';
import '../services/emote_images.dart';
import '../services/cache_db.dart';
import '../services/seven_tv_event_client.dart';
import 'emote_url_provider.dart';

class SevenTvPaintStop {
  final double at;
  final Color color;

  const SevenTvPaintStop({required this.at, required this.color});
}

class SevenTvPaintShadow {
  final Color color;
  final double offsetX;
  final double offsetY;
  final double blur;

  const SevenTvPaintShadow({required this.color, required this.offsetX, required this.offsetY, required this.blur});
}

sealed class SevenTvPaintLayer {
  /// Per-layer alpha multiplier from the API (usually 1).
  final double opacity;

  const SevenTvPaintLayer({required this.opacity});
}

class SevenTvLinearGradientLayer extends SevenTvPaintLayer {
  final List<SevenTvPaintStop> stops;

  /// CSS-style angle in degrees: 0 points up, increasing clockwise.
  final int angleDegrees;
  final bool repeating;

  const SevenTvLinearGradientLayer({
    required this.stops,
    required this.angleDegrees,
    required this.repeating,
    required super.opacity,
  });
}

class SevenTvRadialGradientLayer extends SevenTvPaintLayer {
  final List<SevenTvPaintStop> stops;
  final bool repeating;
  final bool isCircle;

  const SevenTvRadialGradientLayer({
    required this.stops,
    required this.repeating,
    required this.isCircle,
    required super.opacity,
  });
}

class SevenTvSolidColorLayer extends SevenTvPaintLayer {
  final Color color;

  const SevenTvSolidColorLayer({required this.color, required super.opacity});
}

class SevenTvPaintImage {
  final String url;
  final int width;
  final int height;
  final int scale;

  const SevenTvPaintImage({required this.url, required this.width, required this.height, required this.scale});
}

class SevenTvImagePaintLayer extends SevenTvPaintLayer {
  final List<SevenTvPaintImage> images;

  const SevenTvImagePaintLayer({required this.images, required super.opacity});

  /// Picks smallest texture >=56px tall (for ~3x DPR crispness), falling
  /// back to largest. Animated WebP wins, then GIF, then stills; AVIF is
  /// skipped since Flutter cannot decode it.
  SevenTvPaintImage? pickVariant() {
    int rank(SevenTvPaintImage img) {
      final name = img.url.split('/').last;
      final still = name.contains('_static');
      if (name.endsWith('.avif')) return -1;
      if (name.endsWith('.webp')) return still ? 2 : 0;
      if (name.endsWith('.gif')) return 1;
      return 3;
    }

    var bestRank = -1;
    for (final img in images) {
      final r = rank(img);
      if (r >= 0 && (bestRank < 0 || r < bestRank)) bestRank = r;
    }
    if (bestRank < 0) return null;
    SevenTvPaintImage? best;
    SevenTvPaintImage? largest;
    for (final img in images) {
      if (rank(img) != bestRank) continue;
      if (largest == null || img.height > largest.height) largest = img;
      if (img.height >= 56 && (best == null || img.height < best.height)) {
        best = img;
      }
    }
    return best ?? largest;
  }
}

/// A parsed 7TV name paint. Unsupported layer kinds are dropped, so [layers]
/// may be empty.
class SevenTvPaint {
  final String id;
  final String name;
  final List<SevenTvPaintLayer> layers;
  final List<SevenTvPaintShadow> shadows;

  const SevenTvPaint({required this.id, required this.name, required this.layers, required this.shadows});

  /// True for single-solid-layer paints that can skip the ShaderMask.
  Color? get solidColor {
    final layer = layers.singleOrNull;
    if (layer is! SevenTvSolidColorLayer) return null;
    return layer.color.withValues(alpha: layer.color.a * layer.opacity);
  }

  /// First stop color, used as the fallback tint while an image texture loads.
  Color? get fallbackColor {
    for (final layer in layers) {
      final List<SevenTvPaintStop> stops;
      if (layer is SevenTvLinearGradientLayer) {
        stops = layer.stops;
      } else if (layer is SevenTvRadialGradientLayer) {
        stops = layer.stops;
      } else {
        continue;
      }
      if (stops.isEmpty) continue;
      var best = stops.first;
      for (final stop in stops.skip(1)) {
        if (stop.at < best.at) best = stop;
      }
      return best.color.withValues(alpha: layer.opacity);
    }
    return null;
  }
}

/// A paint image streamed through the emote pipeline: disk cached and
/// decoded a frame at a time on the shared emote tick, so an animated paint
/// holds a frame or two instead of its whole cycle. Names that follow it
/// keep it playing; with none it pauses on the frame it shows.
class _PaintTexture extends ChangeNotifier implements ValueListenable<ui.Image?> {
  _PaintTexture(this._provider);

  final EmoteUrlProvider _provider;
  ImageStream? _stream;
  ImageStreamCompleterHandle? _keepAlive;
  bool _playing = false;
  bool _released = false;
  DateTime? _lastShown;
  ImageInfo? _info;

  /// Image shaders built from [current], keyed by pixel size. One entry per
  /// size while the frame lives; cleared when the frame advances, so a cached
  /// shader never points at a disposed image. Lets N names on one paint share
  /// one shader build per frame instead of one each.
  ui.Image? _shaderImage;
  final _shaders = <String, Shader>{};

  /// Quantized notify timer, coalescing this texture's frames onto the shared
  /// 15fps grid. Cancelled on release so nothing fires past teardown.
  Timer? _pendingNotify;
  int _pendingDueUs = -1;

  late final ImageStreamListener _listener = ImageStreamListener(_onFrame, onError: (_, _) {});

  ui.Image? get current => _info?.image;

  /// Same frame as [current], for the ValueListenable ticker contract.
  @override
  ui.Image? get value => current;

  /// Pixels held by this texture at authored size, for the perf probe.
  int get pixels {
    final image = current;
    return image == null ? 0 : image.width * image.height * 4;
  }

  /// A name on screen follows it; evicting it would reload it at once.
  bool get inUse => hasListeners;

  /// Subscribes until the first frame lands. Started outside build and paint,
  /// since a cached completer answers synchronously.
  void start() {
    if (_released || _stream != null) return;
    final stream = _stream = _provider.resolve(ImageConfiguration.empty);
    // One handle for the texture's life: toggles only add or remove the
    // listener, so a cache eviction between them must not dispose it.
    _keepAlive = stream.completer?.keepAlive();
    EmoteUrlProvider.paintFreeze.addListener(_onFreeze);
    if (!EmoteUrlProvider.paintsFrozen) _play();
  }

  void _onFreeze() {
    if (EmoteUrlProvider.paintsFrozen) {
      _pause();
    } else if (hasListeners || _info == null) {
      // Wake names on screen, and a texture still fetching its first
      // frame: an unwatched one past that frame decodes forever behind
      // whatever the user is doing, so it stays parked.
      _play();
    }
  }

  /// Shader for [size] built from the current frame, shared across names.
  /// Null until the first frame lands. Built once per frame per size; the
  /// entry dies with the frame, never outliving its image.
  Shader? cachedShader(Size size, Shader Function(ui.Image image) build) {
    final current = _info?.image;
    if (current == null || size.isEmpty) return null;
    if (!identical(current, _shaderImage)) {
      _shaders.clear();
      _shaderImage = current;
    }
    final key = '${size.width.toStringAsFixed(1)}x${size.height.toStringAsFixed(1)}';
    final cached = _shaders[key];
    if (cached != null) return cached;
    final built = build(current);
    if (_shaders.length >= 64) _shaders.clear();
    return _shaders[key] = built;
  }

  void _onFrame(ImageInfo info, bool synchronousCall) {
    if (_released) {
      info.dispose();
      return;
    }
    if (EmoteUrlProvider.paintsFrozen) return;
    final now = clock.now();
    final cap = SevenTvPaintService.paintFrameRate;
    if (cap > 0 && _lastShown != null && now.difference(_lastShown!) < Duration(microseconds: 1000000 ~/ cap)) {
      // The completer owns the frame it hands out; disposing a skipped one
      // here would free the image the stream is still using.
      return;
    }
    _lastShown = now;
    final first = _info == null;
    _info?.dispose();
    _info = info;
    _shaders.clear();
    _shaderImage = info.image;
    if (first && !hasListeners) _pause();
    if (first) {
      notifyListeners();
      return;
    }
    if (cap <= 0) {
      notifyListeners();
      return;
    }
    // Quantize repaints onto one grid so N textures wake in the same frame
    // instead of scattered across it. The frame is already current; only the
    // wakeup waits, so a frozen or detached name still shows the last frame.
    final periodUs = 1000000 ~/ cap;
    final nowUs = now.microsecondsSinceEpoch;
    final dueUs = (nowUs ~/ periodUs + 1) * periodUs;
    if (_pendingNotify != null && _pendingDueUs == dueUs) return;
    _pendingNotify?.cancel();
    _pendingDueUs = dueUs;
    _pendingNotify = EmoteUrlProvider.runOnTick(dueUs - nowUs, () {
      _pendingNotify = null;
      _pendingDueUs = -1;
      if (!_released) notifyListeners();
    });
  }

  void _play() {
    final stream = _stream;
    if (_playing || stream == null || EmoteUrlProvider.paintsFrozen) return;
    _playing = true;
    stream.addListener(_listener);
  }

  /// Detaches while nothing follows; the start handle keeps the completer.
  void _pause() {
    final stream = _stream;
    if (!_playing || stream == null) return;
    stream.removeListener(_listener);
    _playing = false;
  }

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    if (_info != null) _play();
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners && _info != null) _pause();
  }

  /// Drops the stream and frame; names still painting it reload it.
  void release() {
    EmoteUrlProvider.paintFreeze.removeListener(_onFreeze);
    _released = true;
    _pause();
    _pendingNotify?.cancel();
    _pendingNotify = null;
    _pendingDueUs = -1;
    _keepAlive?.dispose();
    _keepAlive = null;
    _shaders.clear();
    _shaderImage = null;
    _info?.dispose();
    _info = null;
  }
}

/// Per-user paint notifier. Reports when its last listener detaches so the
/// service can drop the entry instead of pruning on the next refresh.
class _UserPaintNotifier extends ValueNotifier<SevenTvPaint?> {
  _UserPaintNotifier(this._onEmpty) : super(null);

  final void Function() _onEmpty;

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners) _onEmpty();
  }
}

/// Resolves 7TV name paints for chatters via catalog + batched lookups + live
/// entitlement events. Disabled by default.
class SevenTvPaintService extends ChangeNotifier {
  /// Animated paint frame cap, switchable from adb; 0 shows every frame.
  /// Forwards to the provider-owned decode gate.
  static int get paintFrameRate => EmoteUrlProvider.paintFrameRate;
  static set paintFrameRate(int value) => EmoteUrlProvider.paintFrameRate = value;
  static const _gqlUrl = 'https://7tv.io/v4/gql';
  static const _userTtl = Duration(hours: 6);
  static const _negativeTtl = Duration(minutes: 30);
  static const _failureBackoff = Duration(minutes: 5);
  static const _batchDelay = Duration(milliseconds: 250);
  static const _maxBatchSize = 25;

  /// The catalog is about a megabyte. It changes a few times a month, and a
  /// worn paint missing from it is fetched by id, so a day is plenty.
  static const _catalogTtl = Duration(hours: 24);

  static const _paintFields =
      'id name '
      // Shadows are a sibling of layers inside data.
      'data { layers { opacity ty { __typename '
      '... on PaintLayerTypeSingleColor { color { hex } } '
      '... on PaintLayerTypeLinearGradient { angle repeating stops { at color { hex } } } '
      '... on PaintLayerTypeRadialGradient { shape repeating stops { at color { hex } } } '
      '... on PaintLayerTypeImage { images { url scale width height } } '
      '} } shadows { blur offsetX offsetY color { hex } } }';

  final http.Client _client;
  final bool _ownsClient;
  late final Future<Map<String, dynamic>?> Function(String query) _gqlQuery;

  /// Byte owner for paint images. Null leaves image paints unloaded (tests).
  final EmoteImages? _emoteImages;
  final DateTime Function() _now;

  bool _enabled = false;
  bool get enabled => _enabled;

  /// A switch off and back on is a manual refresh: the next enable downloads
  /// the catalog and re-resolves known users instead of trusting their TTLs.
  bool _forceCatalog = false;

  set enabled(bool value) {
    if (_enabled == value) return;
    _enabled = value;
    if (value) {
      final force = _forceCatalog;
      _forceCatalog = false;
      unawaited(
        ensureCatalog(force: force).then((_) {
          if (_pendingUsers.isNotEmpty) _scheduleFlush();
        }),
      );
    } else {
      for (final texture in _images.values) {
        texture.release();
      }
      _images.clear();
      _staticShaders.clear();
      _variants.clear();
      _forceCatalog = true;
      _catalogFuture = null;
      final staleAt = _now().subtract(_userTtl + const Duration(seconds: 1));
      _assignments.updateAll((_, a) => (paintId: a.paintId, at: staleAt));
      _negative.clear();
      _backoffUntil.clear();
      _paintBackoff.clear();
    }
    notifyListeners();
    _refreshAllUserNotifiers();
  }

  /// Shared notifier for callers with no user id; never notified, never owned
  /// by the caller, so it does not allocate per call.
  static final ValueNotifier<SevenTvPaint?> _emptyNotifier = ValueNotifier<SevenTvPaint?>(null);

  /// Per-user notifiers for narrow subscription. Created on first lookup,
  /// dropped when no listeners remain.
  ValueNotifier<SevenTvPaint?> lookupNotifier(String? userId) {
    if (userId == null || userId.isEmpty) {
      return _emptyNotifier;
    }
    final existing = _userNotifiers[userId];
    if (existing != null) {
      lookup(userId);
      return existing;
    }
    final notifier = _UserPaintNotifier(() {
      final current = _userNotifiers[userId];
      if (current != null && !current.hasListeners) {
        _userNotifiers.remove(userId);
      }
    });
    notifier.value = lookup(userId);
    _userNotifiers[userId] = notifier;
    return notifier;
  }

  void _refreshUserNotifier(String userId) {
    final notifier = _userNotifiers[userId];
    if (notifier == null) return;
    if (!notifier.hasListeners) {
      _userNotifiers.remove(userId);
      return;
    }
    final assignment = _enabled ? _assignments[userId] : null;
    notifier.value = assignment == null ? null : _paintsById[assignment.paintId];
  }

  void _refreshAllUserNotifiers() {
    for (final userId in List.of(_userNotifiers.keys)) {
      _refreshUserNotifier(userId);
    }
  }

  final _paintsById = <String, SevenTvPaint>{};
  Future<void>? _catalogFuture;

  // twitchUserId -> assigned paint id + when it was confirmed.
  final _assignments = <String, ({String paintId, DateTime at})>{};
  final _negative = <String, DateTime>{};
  final _backoffUntil = <String, DateTime>{};

  static const _maxUserMapEntries = 1000;

  /// How long an assignment survives without a refresh. [_userTtl] only
  /// asks for a refresh; the restored cache keeps painting meanwhile.
  static const _assignmentKeep = Duration(days: 14);
  static const _sweepEvery = Duration(minutes: 1);
  DateTime? _lastSweep;

  // Per-user maps grow with every distinct chatter. The per-lookup checks only
  // touch the requested id, so once the maps get large, sweep (at most once a
  // minute) the entries whose TTL or backoff has elapsed.
  void _pruneStaleUserMaps(DateTime now) {
    _paintBackoff.removeWhere((_, until) => !now.isBefore(until));
    if (_paintsById.length > _maxCachedPaints) _pruneUnreferencedPaints();
    if (_assignments.length + _negative.length + _backoffUntil.length < _maxUserMapEntries) {
      return;
    }
    final last = _lastSweep;
    if (last != null && now.difference(last) < _sweepEvery) return;
    _lastSweep = now;
    _assignments.removeWhere((_, a) => now.difference(a.at) > _assignmentKeep);
    _negative.removeWhere((_, at) => now.difference(at) > _negativeTtl);
    _backoffUntil.removeWhere((_, until) => !now.isBefore(until));
  }

  /// Drops catalog paints nothing references, so a long session cannot grow
  /// them without bound. Assigned paints and live textures stay.
  void _pruneUnreferencedPaints() {
    final live = <String>{for (final a in _assignments.values) a.paintId};
    _paintsById.removeWhere((id, _) => !live.contains(id));
    // Variant picks are keyed by layer object; drop picks whose paint is
    // gone so the map cannot outgrow the catalog it memoizes.
    if (_variants.isNotEmpty) {
      final liveLayers = <SevenTvImagePaintLayer>{
        for (final paint in _paintsById.values)
          for (final layer in paint.layers)
            if (layer is SevenTvImagePaintLayer) layer,
      };
      _variants.removeWhere((layer, _) => !liveLayers.contains(layer));
      if (_variants.length > 1024) _variants.clear();
    }
    if (_paintsById.length > _maxCachedPaints) {
      _staticShaders.clear();
      _variants.clear();
    }
  }

  final _pendingUsers = <String>{};
  Timer? _flushTimer;
  bool _resolvingBatch = false;

  final _userNotifiers = <String, ValueNotifier<SevenTvPaint?>>{};

  static const _maxCachedPaintImages = 50;
  final _images = <String, _PaintTexture>{};

  /// Picked texture per image layer, so a repaint skips ranking 24 variants.
  final _variants = <SevenTvImagePaintLayer, SevenTvPaintImage?>{};

  /// Paint catalog entries are bounded: a refreshed catalog replaces layer
  /// objects and drops picks, so idle growth stops here.
  static const _maxCachedPaints = 5000;

  /// Static shaders shared across names. Keyed by paint id and pixel size;
  /// they hold no image reference, so a replaced painter never dangles.
  /// Never caches null; cleared with the catalog. Image shaders stay
  /// per-painter: they reference the live decoded frame.
  final _staticShaders = <String, Shader>{};

  String _staticKey(String paintId, Size size) =>
      '$paintId ${size.width.toStringAsFixed(1)}x${size.height.toStringAsFixed(1)}';

  StreamSubscription<SevenTvEntitlementEvent>? _entitlementSub;

  SevenTvPaintService({
    Future<Map<String, dynamic>?> Function(String query)? gqlQuery,
    http.Client? client,
    EmoteImages? images,
    DateTime Function()? now,
    this._db,
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null,
       _emoteImages = images,
       _now = now ?? DateTime.now {
    _gqlQuery = gqlQuery ?? ((q) => _defaultGqlQuery(_client, q));
  }

  static Future<Map<String, dynamic>?> _defaultGqlQuery(http.Client client, String query) async {
    try {
      final res = await client
          .post(Uri.parse(_gqlUrl), headers: {'Content-Type': 'application/json'}, body: jsonEncode({'query': query}))
          .timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) return null;
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      return body['data'] as Map<String, dynamic>?;
    } catch (e) {
      logDebug('7TV paints gql error: $e');
      return null;
    }
  }

  /// Live entitlement updates bypass the lookup TTL.
  void bindSevenTvEvents(SevenTvEventClient client) {
    _entitlementSub?.cancel();
    _entitlementSub = client.onEntitlement.listen((event) {
      if (!_enabled || event.cosmeticKind != 'PAINT') return;
      if (event.kind == 'entitlement.create') {
        for (final userId in event.twitchUserIds) {
          _pendingDeletes.remove(userId)?.cancel();
          _assignments[userId] = (paintId: event.cosmeticId, at: _now());
          _backoffUntil.remove(userId);
          _refreshUserNotifier(userId);
          _saveUser(userId);
        }
        if (_enabled) {
          unawaited(_ensurePaint(event.cosmeticId));
          notifyListeners();
        }
      } else if (event.kind == 'entitlement.delete') {
        for (final userId in event.twitchUserIds) {
          if (_assignments[userId]?.paintId != event.cosmeticId) continue;
          _pendingDeletes[userId]?.cancel();
          _pendingDeletes[userId] = Timer(_deleteGrace, () {
            _pendingDeletes.remove(userId);
            if (_assignments[userId]?.paintId != event.cosmeticId) return;
            _assignments.remove(userId);
            _refreshUserNotifier(userId);
            _saveUser(userId);
            if (_enabled) notifyListeners();
          });
        }
      }
    });
  }

  // 7TV re-sends a chatter's entitlements as a delete and a create when they
  // chat; a delete waits this long so the paint never blinks off between.
  static const _deleteGrace = Duration(seconds: 3);
  final _pendingDeletes = <String, Timer>{};

  // ---- Disk cache ----------------------------------------------------------

  // The catalog and known user paints persist so a cold start paints names
  // from the first row instead of flicking them over once 7TV answers.
  static const _usersSaveDelay = Duration(seconds: 10);

  /// Stored assignments past the newest this many drop at the next start.
  static const _maxStoredUsers = 20000;

  /// Null keeps everything in memory (tests).
  final CacheDb? _db;
  bool _restored = false;
  Timer? _usersSaveTimer;

  /// Users whose assignment changed since the last save.
  final _unsavedUsers = <String>{};

  Future<void> _restore() async {
    final db = _db;
    if (_restored || db == null) return;
    _restored = true;
    try {
      final catalog = await db.paints();
      if (catalog.isNotEmpty && _paintsById.isEmpty) {
        // Decoding and parsing a megabyte of catalog leave the UI thread.
        final paints = await Isolate.run(() => _parsePaints([for (final data in catalog) jsonDecode(data)]));
        _addCatalog(paints);
      }
      final users = await db.paintUsers(
        beforeMs: _now().subtract(_assignmentKeep).millisecondsSinceEpoch,
        keep: _maxStoredUsers,
      );
      for (final row in users) {
        _assignments.putIfAbsent(
          row.userId,
          () => (paintId: row.paintId, at: DateTime.fromMillisecondsSinceEpoch(row.at)),
        );
      }
      if (users.isNotEmpty) _refreshAllUserNotifiers();
    } catch (e) {
      logDebug('7TV paint cache restore failed: $e');
    }
  }

  /// Queues [userId]'s assignment, or its removal, for the next save.
  void _saveUser(String userId) {
    if (_db == null || _disposed) return;
    _unsavedUsers.add(userId);
    _usersSaveTimer ??= Timer(_usersSaveDelay, () {
      _usersSaveTimer = null;
      unawaited(_writeUnsavedUsers());
    });
  }

  Future<void> _writeUnsavedUsers() async {
    final db = _db;
    if (db == null || _unsavedUsers.isEmpty) return;
    final rows = <PaintUserRow>[];
    final removed = <String>[];
    for (final id in _unsavedUsers) {
      final assignment = _assignments[id];
      if (assignment == null) {
        removed.add(id);
      } else {
        rows.add((userId: id, paintId: assignment.paintId, at: assignment.at.millisecondsSinceEpoch));
      }
    }
    _unsavedUsers.clear();
    await db.writePaintUsers(rows, removed);
  }

  /// Stores fetched paint items as single rows, encoded off the UI thread.
  /// [all] marks the whole catalog, which replaces the stored one.
  Future<void> _savePaints(List<dynamic> items, {bool all = false}) async {
    final db = _db;
    if (db == null) return;
    final rows = await Isolate.run(
      () => [
        for (final item in items)
          if (item is Map<String, dynamic> && item['id'] is String) (item['id'] as String, jsonEncode(item)),
      ],
    );
    await db.writePaints(rows, replace: all);
  }

  /// Loads the disk copy, then downloads the catalog only when that copy is
  /// stale or [force] is set. Failures allow retry.
  Future<void> ensureCatalog({bool force = false}) {
    final existing = _catalogFuture;
    if (existing != null) return existing;
    return _catalogFuture = _restore().then((_) async {
      if (!force && !await _catalogStale()) return;
      await _fetchCatalog();
    });
  }

  Future<bool> _catalogStale() async {
    final db = _db;
    if (db == null || _paintsById.isEmpty) return true;
    final at = await db.paintCatalogAt();
    if (at <= 0) return true;
    final age = _now().difference(DateTime.fromMillisecondsSinceEpoch(at));
    return age > _catalogTtl;
  }

  void _addCatalog(List<SevenTvPaint> paints) {
    // A refreshed catalog brings new layer objects; drop the old picks.
    _variants.clear();
    _staticShaders.clear();
    for (final paint in paints) {
      _paintsById[paint.id] = paint;
    }
    notifyListeners();
    _refreshAllUserNotifiers();
  }

  Future<void> _fetchCatalog() async {
    try {
      final data = await _gqlQuery('{ paints { paints { $_paintFields } } }');
      final root = data?['paints'] as Map<String, dynamic>?;
      final list = root?['paints'] as List<dynamic>?;
      if (list == null) return;
      final paints = await Isolate.run(() => _parsePaints(list));
      if (_disposed) return;
      _addCatalog(paints);
      await _savePaints(list, all: true);
      await _db?.setPaintCatalogAt(_now().millisecondsSinceEpoch);
    } catch (e) {
      logDebug('7TV paint catalog fetch failed: $e');
      _catalogFuture = null;
    }
  }

  /// Sync render-time lookup. Enqueues unknown/expired users; returns null
  /// until resolved.
  SevenTvPaint? lookup(String? userId) {
    if (!_enabled || userId == null || userId.isEmpty) return null;
    final now = _now();
    _pruneStaleUserMaps(now);
    final backoff = _backoffUntil[userId];
    final backedOff = backoff != null && now.isBefore(backoff);
    final assignment = _assignments[userId];
    if (assignment != null) {
      final paint = _paintsById[assignment.paintId];
      if (paint == null) unawaited(_ensurePaint(assignment.paintId));
      // A stale paint keeps showing while it refreshes, so a restored cold
      // start never drops back to a plain name.
      if (now.difference(assignment.at) > _userTtl && !backedOff) {
        requestUser(userId);
      }
      return paint;
    }
    if (_pendingUsers.contains(userId)) return null;
    final negAt = _negative[userId];
    if (negAt != null) {
      if (now.difference(negAt) <= _negativeTtl) return null;
      _negative.remove(userId);
    }
    if (backedOff) return null;
    requestUser(userId);
    return null;
  }

  /// Queues a user for paint resolution. While idle the batch flushes after
  /// the current frame, so a new chatter paints one round trip after their
  /// first row; requests during a lookup wait [_batchDelay] behind it.
  void requestUser(String userId) {
    if (userId.isEmpty || _pendingUsers.contains(userId)) return;
    _pendingUsers.add(userId);
    _scheduleFlush(_resolvingBatch ? _batchDelay : Duration.zero);
  }

  void _scheduleFlush([Duration delay = _batchDelay]) {
    if (_disposed || _resolvingBatch) return;
    _flushTimer ??= Timer(delay, () {
      _flushTimer = null;
      unawaited(_flush());
    });
  }

  Future<void> _flush() async {
    if (_resolvingBatch || !_enabled || _pendingUsers.isEmpty) return;
    // Newest requests first: the chatters on screen now, not the backlog a
    // join's history queued.
    final ids = _pendingUsers.toList().reversed.take(_maxBatchSize).toList();
    for (final id in ids) {
      _pendingUsers.remove(id);
    }
    _resolvingBatch = true;
    try {
      final aliases = <String, String>{for (var i = 0; i < ids.length; i++) 'u$i': ids[i]};
      final selections = aliases.entries
          .map(
            (e) =>
                '${e.key}: userByConnection(platform: TWITCH, platformId: '
                '"${e.value}") { style { activePaint { id } } }',
          )
          .join(' ');
      final data = await _gqlQuery('{ users { $selections } }');
      if (_disposed) return;
      final users = data?['users'] as Map<String, dynamic>?;
      if (users == null) {
        // Back off to prevent hot-loop; users retry on next lookup.
        final until = _now().add(_failureBackoff);
        for (final id in ids) {
          _backoffUntil[id] = until;
        }
        return;
      }
      final now = _now();
      var changed = false;
      for (final entry in aliases.entries) {
        final node = users[entry.key] as Map<String, dynamic>? ?? {};
        final style = node['style'] as Map<String, dynamic>?;
        final paintId = (style?['activePaint'] as Map<String, dynamic>?)?['id'] as String?;
        if (paintId == null || paintId.isEmpty) {
          _negative[entry.value] = now;
          _backoffUntil.remove(entry.value);
          if (_assignments.remove(entry.value) != null) {
            changed = true;
            _saveUser(entry.value);
          }
        } else {
          _negative.remove(entry.value);
          _backoffUntil.remove(entry.value);
          _assignments[entry.value] = (paintId: paintId, at: now);
          unawaited(_ensurePaint(paintId));
          changed = true;
          _saveUser(entry.value);
        }
        _refreshUserNotifier(entry.value);
      }
      if (changed) notifyListeners();
    } finally {
      _resolvingBatch = false;
      if (_pendingUsers.isNotEmpty) _scheduleFlush();
    }
  }

  // Missing paints fetched individually; failures back off.
  final _paintFetches = <String>{};
  final _paintBackoff = <String, DateTime>{};

  Future<void> _ensurePaint(String paintId) async {
    if (_paintsById.containsKey(paintId) || _paintFetches.contains(paintId)) {
      return;
    }
    final backoff = _paintBackoff[paintId];
    if (backoff != null && _now().isBefore(backoff)) return;
    _paintFetches.add(paintId);
    try {
      final data = await _gqlQuery('{ paints { paint(id: "$paintId") { $_paintFields } } }');
      if (_disposed) return;
      final root = data?['paints'] as Map<String, dynamic>?;
      final item = root?['paint'];
      if (item is Map<String, dynamic>) {
        final paint = _parsePaint(item);
        if (paint != null) {
          _paintsById[paint.id] = paint;
          unawaited(_savePaints([item]));
          for (final userId in List.of(_userNotifiers.keys)) {
            if (_assignments[userId]?.paintId == paint.id) {
              _refreshUserNotifier(userId);
            }
          }
          if (_enabled) notifyListeners();
        }
      }
      // Unknown id: the catalog refresh will cover it or it never existed.
      if (item is! Map<String, dynamic>) {
        _paintBackoff[paintId] = _now().add(_failureBackoff);
      }
    } finally {
      _paintFetches.remove(paintId);
    }
  }

  /// Parses raw catalog items, off the UI thread during restore and fetch.
  static List<SevenTvPaint> _parsePaints(List<dynamic> items) {
    final paints = <SevenTvPaint>[];
    for (final item in items) {
      if (item is! Map<String, dynamic>) continue;
      final paint = _parsePaint(item);
      if (paint != null) paints.add(paint);
    }
    return paints;
  }

  static SevenTvPaint? _parsePaint(Map<String, dynamic> item) {
    final id = item['id'] as String?;
    final name = item['name'] as String? ?? '';
    if (id == null || id.isEmpty) return null;
    final data = item['data'] as Map<String, dynamic>? ?? {};
    final layers = <SevenTvPaintLayer>[];
    for (final raw in data['layers'] as List<dynamic>? ?? []) {
      final layer = _parseLayer(raw as Map<String, dynamic>);
      if (layer != null) layers.add(layer);
    }
    final shadows = <SevenTvPaintShadow>[];
    for (final raw in data['shadows'] as List<dynamic>? ?? []) {
      final shadow = _parseShadow(raw as Map<String, dynamic>);
      if (shadow != null) shadows.add(shadow);
    }
    return SevenTvPaint(id: id, name: name, layers: layers, shadows: shadows);
  }

  static SevenTvPaintLayer? _parseLayer(Map<String, dynamic> raw) {
    final opacity = (raw['opacity'] as num?)?.toDouble() ?? 1.0;
    final ty = raw['ty'] as Map<String, dynamic>?;
    if (ty == null) return null;
    final stops = _parseStops(ty['stops'] as List<dynamic>?);
    switch (ty['__typename']) {
      case 'PaintLayerTypeSingleColor':
        final color = _parseHex(ty['color']?['hex'] as String?);
        if (color == null) return null;
        return SevenTvSolidColorLayer(color: color, opacity: opacity);
      case 'PaintLayerTypeLinearGradient':
        if (stops.isEmpty) return null;
        return SevenTvLinearGradientLayer(
          stops: stops,
          angleDegrees: (ty['angle'] as num?)?.toInt() ?? 0,
          repeating: ty['repeating'] as bool? ?? false,
          opacity: opacity,
        );
      case 'PaintLayerTypeRadialGradient':
        if (stops.isEmpty) return null;
        return SevenTvRadialGradientLayer(
          stops: stops,
          repeating: ty['repeating'] as bool? ?? false,
          isCircle: ty['shape'] == 'CIRCLE',
          opacity: opacity,
        );
      case 'PaintLayerTypeImage':
        final images = <SevenTvPaintImage>[];
        for (final img in ty['images'] as List<dynamic>? ?? []) {
          final m = img as Map<String, dynamic>;
          final url = m['url'] as String?;
          if (url == null || url.isEmpty) continue;
          images.add(
            SevenTvPaintImage(
              url: url,
              width: (m['width'] as num?)?.toInt() ?? 0,
              height: (m['height'] as num?)?.toInt() ?? 0,
              scale: (m['scale'] as num?)?.toInt() ?? 1,
            ),
          );
        }
        if (images.isEmpty) return null;
        return SevenTvImagePaintLayer(images: images, opacity: opacity);
    }
    return null;
  }

  static List<SevenTvPaintStop> _parseStops(List<dynamic>? raw) {
    final stops = <SevenTvPaintStop>[];
    var previous = 0.0;
    for (final entry in raw ?? const []) {
      final m = entry as Map<String, dynamic>;
      final color = _parseHex(m['color']?['hex'] as String?);
      final at = (m['at'] as num?)?.toDouble();
      if (color == null || at == null) continue;
      // CSS gradient fixup: an out-of-order stop holds the largest position
      // before it, where the colors then switch abruptly.
      final fixed = at.clamp(previous, 1.0);
      previous = fixed;
      stops.add(SevenTvPaintStop(at: fixed, color: color));
    }
    return stops;
  }

  static SevenTvPaintShadow? _parseShadow(Map<String, dynamic> raw) {
    final color = _parseHex(raw['color']?['hex'] as String?);
    if (color == null) return null;
    return SevenTvPaintShadow(
      color: color,
      offsetX: (raw['offsetX'] as num?)?.toDouble() ?? 0,
      offsetY: (raw['offsetY'] as num?)?.toDouble() ?? 0,
      blur: (raw['blur'] as num?)?.toDouble() ?? 0,
    );
  }

  static Color? _parseHex(String? hex) {
    if (hex == null) return null;
    final value = hex.replaceFirst('#', '');
    // v4 colors arrive as RRGGBBAA.
    final packed = switch (value.length) {
      8 => int.tryParse(value.substring(4, 8) + value.substring(0, 6), radix: 16),
      6 => int.tryParse('ff$value', radix: 16),
      _ => null,
    };
    if (packed == null) return null;
    return Color(packed);
  }

  _PaintTexture? _textureFor(SevenTvImagePaintLayer layer) {
    final variant = _variants.putIfAbsent(layer, layer.pickVariant);
    final images = _emoteImages;
    if (variant == null || images == null || _disposed) return null;
    final url = variant.url;
    final cached = _images.remove(url);
    if (cached != null) {
      _images[url] = cached;
      return cached;
    }
    final texture = _PaintTexture(EmoteUrlProvider(url, images: images, exactTiming: true));
    _images[url] = texture;
    scheduleMicrotask(texture.start);
    // Oldest first, skipping textures on screen.
    for (final key in _images.keys.toList()) {
      if (_images.length <= _maxCachedPaintImages) break;
      final oldest = _images[key]!;
      if (oldest.inUse || identical(oldest, texture)) continue;
      _images.remove(key);
      oldest.release();
    }
    return texture;
  }

  /// Resolved texture (current frame) for an image layer. Null until loaded.
  ui.Image? imageFor(SevenTvImagePaintLayer layer) => _textureFor(layer)?.current;

  /// Notifies when [paint]'s image advances a frame; null for non-image
  /// paints. A still notifies once, when it lands.
  ValueListenable<ui.Image?>? frameTicker(SevenTvPaint paint) {
    final layer = paint.layers.firstOrNull;
    if (layer is! SevenTvImagePaintLayer) return null;
    return _textureFor(layer);
  }

  /// Builds the fill shader for [paint] across [size]. Null when not ready.
  /// Static paints share one cached shader per paint and size; image paints
  /// build per frame from the live decoded image.
  Shader? shaderFor(SevenTvPaint paint, Size size) {
    final layer = paint.layers.firstOrNull;
    if (layer == null || size.isEmpty) return null;
    final shared = layer is! SevenTvImagePaintLayer;
    final key = shared ? _staticKey(paint.id, size) : null;
    if (key != null) {
      final cached = _staticShaders[key];
      if (cached != null) return cached;
    }
    final built = _buildShader(paint, layer, size);
    if (key != null && built != null) {
      if (_staticShaders.length >= 512) _staticShaders.clear();
      _staticShaders[key] = built;
    }
    return built;
  }

  Shader? _buildShader(SevenTvPaint paint, SevenTvPaintLayer layer, Size size) {
    final center = Offset(size.width / 2, size.height / 2);

    switch (layer) {
      case SevenTvLinearGradientLayer linear:
        final (colors, stops) = _stopLists(linear.stops, linear.opacity);
        // CSS gradient-line geometry: 0deg points up, clockwise positive.
        final theta = linear.angleDegrees * math.pi / 180.0;
        final dx = math.sin(theta);
        final dy = -math.cos(theta);
        final length = (size.width * dx.abs() + size.height * dy.abs()).abs();
        if (length <= 0) return null;
        final dir = Offset(dx, dy);
        final start = center - dir * length / 2;
        final period = _period(stops);
        if (linear.repeating && period != null) {
          // CSS repeats every (last - first) stop, not the whole line: span
          // the shader across one period and let the tile mode repeat it.
          final (first, last) = period;
          return ui.Gradient.linear(start + dir * length * first, start + dir * length * last, colors, [
            for (final s in stops) (s - first) / (last - first),
          ], ui.TileMode.repeated);
        }
        return ui.Gradient.linear(start, start + dir * length, colors, stops, ui.TileMode.clamp);

      case SevenTvRadialGradientLayer radial:
        final (colors, stops) = _stopLists(radial.stops, radial.opacity);
        // CSS default size is farthest-corner: a circle reaches the corner,
        // an ellipse keeps the box's aspect and passes through the corner.
        final halfW = size.width / 2;
        final halfH = size.height / 2;
        final double radius;
        Float64List? matrix;
        if (radial.isCircle) {
          radius = math.sqrt(halfW * halfW + halfH * halfH);
        } else {
          radius = halfW * math.sqrt2;
          if (halfW > 0 && halfH != halfW) {
            // Squash the circle to the ellipse around the center.
            matrix =
                (Matrix4.identity()
                      ..translateByDouble(center.dx, center.dy, 0, 1)
                      ..scaleByDouble(1, halfH / halfW, 1, 1)
                      ..translateByDouble(-center.dx, -center.dy, 0, 1))
                    .storage;
          }
        }
        if (radius <= 0) return null;
        final period = _period(stops);
        if (radial.repeating && period != null) {
          // The gradient always starts at the center, so one period spans
          // the radius and the stops rotate by the first stop's offset.
          final (first, last) = period;
          final span = last - first;
          final (shiftedColors, shiftedStops) = _rotateStops(colors, [
            for (final s in stops) (s - first) / span,
          ], (first / span) % 1);
          return ui.Gradient.radial(center, radius * span, shiftedColors, shiftedStops, ui.TileMode.repeated, matrix);
        }
        return ui.Gradient.radial(center, radius, colors, stops, ui.TileMode.clamp, matrix);

      case SevenTvSolidColorLayer solid:
        final color = solid.color.withValues(alpha: solid.opacity);
        return ui.Gradient.linear(center, center, [color, color]);

      case SevenTvImagePaintLayer image:
        final texture = _textureFor(image);
        if (texture == null) return null;
        // 7TV stretches the texture to the name's box (background-size:
        // 100% 100%), so both axes scale independently and never repeat.
        // Cached per texture, size and frame: N names share one build.
        return texture.cachedShader(
          size,
          (decoded) => ui.ImageShader(
            decoded,
            ui.TileMode.clamp,
            ui.TileMode.clamp,
            Matrix4.diagonal3Values(size.width / decoded.width, size.height / decoded.height, 1).storage,
            filterQuality: ui.FilterQuality.low,
          ),
        );
    }
  }

  (List<Color>, List<double>) _stopLists(List<SevenTvPaintStop> stops, double opacity) {
    final colors = [for (final stop in stops) stop.color.withValues(alpha: stop.color.a * opacity)];
    final positions = [for (final stop in stops) stop.at];
    // Duplicate stops produce hard edges, matching CSS behavior.
    return (colors, positions);
  }

  /// First and last stop of a repeating gradient's period, or null when the
  /// stops collapse to one point (CSS then paints the average color; the
  /// plain gradient is close enough).
  static (double, double)? _period(List<double> stops) {
    if (stops.length < 2) return null;
    final first = stops.first;
    final last = stops.last;
    if (last - first <= 1e-6) return null;
    return (first, last);
  }

  /// Shifts normalized stops by [phase] around the 0..1 cycle, so the color
  /// at t is the original color at (t - phase). Stops past 1 wrap to the
  /// front, and both ends get the interpolated wrap color.
  static (List<Color>, List<double>) _rotateStops(List<Color> colors, List<double> stops, double phase) {
    if (phase <= 1e-6 || phase >= 1 - 1e-6) return (colors, stops);
    final edge = _colorAt(colors, stops, 1 - phase);
    final wrappedColors = <Color>[];
    final wrappedStops = <double>[];
    final restColors = <Color>[];
    final restStops = <double>[];
    for (var i = 0; i < stops.length; i++) {
      final q = stops[i] + phase;
      if (q >= 1) {
        wrappedColors.add(colors[i]);
        wrappedStops.add(q - 1);
      } else {
        restColors.add(colors[i]);
        restStops.add(q);
      }
    }
    return ([edge, ...wrappedColors, ...restColors, edge], [0, ...wrappedStops, ...restStops, 1]);
  }

  /// Color of sorted [stops] at [t], interpolated, clamped at the ends.
  static Color _colorAt(List<Color> colors, List<double> stops, double t) {
    if (t <= stops.first) return colors.first;
    for (var i = 1; i < stops.length; i++) {
      if (t <= stops[i]) {
        final span = stops[i] - stops[i - 1];
        if (span <= 0) return colors[i];
        return Color.lerp(colors[i - 1], colors[i], (t - stops[i - 1]) / span)!;
      }
    }
    return colors.last;
  }

  @visibleForTesting
  Future<void> flushForTesting() => _flush();

  @visibleForTesting
  Future<void> saveUsersForTesting() => _writeUnsavedUsers();

  @visibleForTesting
  void addPaintForTesting(SevenTvPaint paint) => _paintsById[paint.id] = paint;

  @visibleForTesting
  void assignForTesting(String userId, String paintId) {
    _assignments[userId] = (paintId: paintId, at: _now());
  }

  // Fetches still in flight at dispose land after it.
  bool _disposed = false;

  @override
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  /// Pixels held by the cached paint textures at authored size, for the perf
  /// probe. Shader handles and the frame holder around each texture are not
  /// counted, so this is the lower bound of the paint texture footprint.
  int get cachedTextureBytes {
    var bytes = 0;
    for (final texture in _images.values) {
      bytes += texture.pixels;
    }
    return bytes;
  }

  /// Cached paint textures, for the perf probe.
  int get cachedTextureCount => _images.length;

  @override
  void dispose() {
    _disposed = true;
    _flushTimer?.cancel();
    _entitlementSub?.cancel();
    for (final timer in _pendingDeletes.values) {
      timer.cancel();
    }
    _pendingDeletes.clear();
    _usersSaveTimer?.cancel();
    _userNotifiers.clear();
    for (final texture in _images.values) {
      texture.release();
    }
    _images.clear();
    _variants.clear();
    _staticShaders.clear();
    _paintBackoff.clear();
    if (_ownsClient) _client.close();
    super.dispose();
  }
}
