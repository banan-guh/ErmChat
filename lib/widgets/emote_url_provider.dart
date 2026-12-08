import 'dart:async';
import 'dart:collection';
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart' show HttpExceptionWithStatus;

import '../emotes/emote.dart';
import '../util/log.dart';
import '../util/set_notifier.dart';
import '../util/webp_anim.dart';
import '../services/emote_images.dart';
import 'emote_decode.dart';

/// Engine decode timeout for animated WebP streaming. Per-frame engine decode
/// costs milliseconds, so this only fires on a stalled engine, which then
/// falls back to the pure-Dart compositor instead of sitting for seconds.
const Duration _streamFrameTimeout = Duration(seconds: 1);

/// Deterministic start stagger per URL, 0 to 50ms. Survives restarts
/// because it derives from the URL, not the restart time, so bulk
/// restarts spread stream grids instead of decoding in lockstep.
int _emotesStartStaggerUs(String url) => (url.hashCode & 0x7fffffff) % 50000;

/// Whether [emote] renders through the custom completer loop. True for
/// animated non-Twitch emotes (animated WebP streams from the engine, and
/// frozen animated emotes render a first-frame still). Everything else
/// (statics of any provider, playing Twitch GIFs) resolves through the stock
/// provider: one shared engine decode per URL with no wrapper, no extra
/// completer, no registry entry. Shared routing rule for chat, menu, sheet,
/// and panel.
bool emoteUsesCustomLoop(Emote emote, {required bool animateGifs}) =>
    emote.isAnimated && (!animateGifs || emote.type != EmoteType.twitch);

/// Per-URL memory of failed emote loads, so a dead URL is not refetched by
/// every row that builds it. A permanent failure (404, 410, undecodable bytes)
/// waits [permanentDelay]; a transient one starts at [transientBase] and
/// doubles per consecutive failure up to [transientCap]. Bounded to
/// [maxEntries], oldest first. Time comes from `package:clock`.
class EmoteLoadBackoff {
  static const permanentDelay = Duration(minutes: 30);
  static const transientBase = Duration(seconds: 45);
  static const transientCap = Duration(minutes: 10);
  static const maxEntries = 512;

  final Map<String, ({DateTime until, int strikes})> _entries = {};

  /// Whether [url] failed recently enough that it must not be fetched yet.
  bool isBlocked(String url) {
    final entry = _entries[url];
    return entry != null && clock.now().isBefore(entry.until);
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

/// Thrown instead of fetching while [EmoteLoadBackoff] blocks a URL.
class _BackedOff implements Exception {
  const _BackedOff();
}

/// ImageProvider for emote URLs. Keyed by [url] for shared decode/playback. Animated WebP streams from the engine; the pure-Dart compositor is a crash-only fallback.
class EmoteUrlProvider extends ImageProvider<EmoteUrlProvider> {
  EmoteUrlProvider(this.url, {required this.images, this.exactTiming = false});

  /// Test hook; falls back to the production fetcher when null.
  @visibleForTesting
  static Future<Uint8List> Function(String url)? debugFetchOverride;

  /// Test hook for stalled or failed engine codec opens.
  @visibleForTesting
  static Future<ui.Codec> Function(Uint8List bytes)? debugCodecOpenOverride;

  static Future<ui.Codec> _openCodec(Uint8List bytes) {
    final override = debugCodecOpenOverride;
    return override?.call(bytes) ?? ui.instantiateImageCodec(bytes);
  }

  /// Test hook: when non-negative, the animated WebP engine stream fails after
  /// this many emitted frames, exercising the lazy compositor fallback.
  @visibleForTesting
  static int debugWebpEngineFailAfter = -1;

  final String url;
  final EmoteImages images;

  /// Keeps the authored frame times instead of snapping to the shared tick.
  /// 7TV paint textures use this so their own rate is never quantized.
  final bool exactTiming;

  /// Failed loads by URL; cleared when emotes reload.
  static final EmoteLoadBackoff loadBackoff = EmoteLoadBackoff();

  @override
  Future<EmoteUrlProvider> obtainKey(ImageConfiguration configuration) => SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(EmoteUrlProvider key, ImageDecoderCallback decode) {
    // A cache miss must not start a second playback for a URL that still has
    // rows attached: hand back the playing completer so they share one clock.
    final live = _liveByUrl[key.url];
    if (live != null &&
        !live._disposed &&
        live._visible &&
        live.exactTiming == key.exactTiming &&
        identical(live.images, key.images)) {
      return live;
    }
    return _EmoteImageCompleter(url: key.url, images: key.images, engineDecode: decode, exactTiming: key.exactTiming);
  }

  /// Seeds queued by target URL for the next completer.
  static final Map<String, String> _pendingSeeds = {};

  /// Bound on queued seeds; a target that never renders drops the oldest.
  static const _maxPendingSeeds = 256;

  static void _storeSeed(String url, String sourceUrl) {
    _pendingSeeds[url] = sourceUrl;
    while (_pendingSeeds.length > _maxPendingSeeds) {
      _pendingSeeds.remove(_pendingSeeds.keys.first);
    }
  }

  /// Whether animated emotes play. False freezes at current frame. Synced
  /// from prefs.
  static bool gifsEnabled = true;

  /// Toggles emote animation, freezing/resuming live completers.
  static void applyGifsEnabled(bool enabled) {
    gifsEnabled = enabled;
    playing.value = animating;
    for (final completer in List.of(_liveByUrl.values)) {
      completer._refreshForAnimations();
    }
  }

  /// Emote frame rate cap. Every animated emote wakes on the same tick grid,
  /// so any number of them costs at most this many frames a second. 0 holds
  /// every emote on its current frame.
  static int frameRate = 60;

  /// Whether emotes advance frames: animations on and a nonzero rate.
  static bool get animating => gifsEnabled && frameRate > 0;

  /// Whether paint textures hold their current frame. Driven by the paint
  /// idle setting, separate from the emote rate.
  static bool paintsFrozen = false;

  /// Notifies paint textures when [paintsFrozen] changes.
  static final ValueNotifier<bool> paintFreeze = ValueNotifier<bool>(false);

  /// Freezes or resumes paint textures; emotes keep their own clock.
  static void applyPaintFreeze(bool frozen) {
    if (paintsFrozen == frozen) return;
    paintsFrozen = frozen;
    paintFreeze.value = frozen;
    for (final completer in List.of(_liveByUrl.values)) {
      completer._refreshForAnimations();
    }
  }

  /// [animating] as a listenable, for stock-provider emotes (playing Twitch
  /// GIFs) that pause through [TickerMode] instead of the custom loop.
  static final SetValueNotifier<bool> playing = SetValueNotifier(true);

  /// Sets [frameRate], freezing or resuming live completers when it crosses 0.
  static void applyFrameRate(int fps) {
    final was = animating;
    frameRate = fps;
    playing.value = animating;
    if (animating == was) return;
    for (final completer in List.of(_liveByUrl.values)) {
      completer._refreshForAnimations();
    }
  }

  /// Stretches [waitUs] to end on the next shared tick at [frameRate].
  @visibleForTesting
  static int alignWaitUs(int waitUs, {int? nowUs}) {
    final now = nowUs ?? DateTime.now().microsecondsSinceEpoch;
    // A frozen grid never schedules; fall back to 60 if something asks.
    final periodUs = 1000000 ~/ (frameRate > 0 ? frameRate : 60);
    final due = now + waitUs;
    return (due + periodUs - 1) ~/ periodUs * periodUs - now;
  }

  /// Pending shared ticks by due time. Every emote due on the same tick
  /// shares one [Timer], so wakeups scale with [frameRate], not emote count.
  static final Map<int, _TickBucket> _tickBuckets = {};

  /// Runs [f] on the shared tick at or after [waitUs], or at exactly [waitUs]
  /// when [align] is false (paints keep their authored frame times).
  static Timer runOnTick(int waitUs, void Function() f, {bool align = true}) {
    final now = DateTime.now().microsecondsSinceEpoch;
    final wait = align ? alignWaitUs(waitUs, nowUs: now) : waitUs;
    final due = now + wait;
    var bucket = _tickBuckets[due];
    // A bucket from another zone (a finished test) may never fire.
    if (bucket == null || !identical(bucket.zone, Zone.current)) {
      final fresh = bucket = _TickBucket(Zone.current, due);
      _tickBuckets[due] = fresh;
      fresh.timer = Timer(Duration(microseconds: wait), fresh.fire);
    }
    final handle = _TickHandle(f, bucket);
    bucket.handles.add(handle);
    return handle;
  }

  /// Runs [f] on the pending shared tick due within one period, so another
  /// frame source lands in the same frame as the emotes. Returns null when
  /// none is pending; the caller should act now.
  static Timer? joinPendingTick(void Function() f) {
    final now = DateTime.now().microsecondsSinceEpoch;
    final periodUs = 1000000 ~/ (frameRate > 0 ? frameRate : 60);
    _TickBucket? next;
    for (final bucket in _tickBuckets.values) {
      if (!identical(bucket.zone, Zone.current)) continue;
      if (bucket.due < now || bucket.due > now + periodUs) continue;
      if (next == null || bucket.due < next.due) next = bucket;
    }
    if (next == null) return null;
    final handle = _TickHandle(f, next);
    next.handles.add(handle);
    return handle;
  }

  /// One deadline timer per zone, shared by every pending engine decode.
  static final Map<Zone, _DecodeDeadlineQueue> _decodeDeadlineQueues = {};

  static Timer _runOnDecodeDeadline(Duration delay, void Function() f) {
    final zone = Zone.current;
    final queue = _decodeDeadlineQueues.putIfAbsent(zone, () => _DecodeDeadlineQueue(zone));
    return queue.add(delay, f);
  }

  /// Live custom-loop completers by URL (animated WebP, playing GIFs,
  /// frozen stills). Engine-routable bytes never enter: they resolve through
  /// the stock provider at call sites, so this map doesn't decide lifetime
  /// for the hot path. Entries leave on dispose (zero listeners).
  static final Map<String, _EmoteImageCompleter> _liveByUrl = {};

  /// Live completer count, for the growth probe.
  static int get liveCount => _liveByUrl.length;

  /// Visible completers decoding per tick, for the perf probe.
  static int get streamingCount =>
      _liveByUrl.values.where((c) => c._visible && c._frames == null && c._codec != null).length;

  /// Visible completers replaying captured frames, for the perf probe.
  static int get arrayCount => _liveByUrl.values.where((c) => c._visible && (c._frames?.frames.length ?? 0) > 1).length;

  /// Fresh completers built this session. A shared URL keeps this at one;
  /// growth means a second playback clock was created. Exposed for tests.
  @visibleForTesting
  static int debugCompleterBuilds = 0;

  // ── Chat-surfaced frame capture ─────────────────────────────────────
  /// URLs rendered by the chat surface this session. Only these are eligible
  /// for decoded-frame capture, so menu/sheet/panel animation never consumes a
  /// capture slot.
  static final Map<String, int> _chatTouched = <String, int>{};
  static int _chatSeq = 0;
  static const _maxChatUrls = 512;

  /// Marks [url] as rendered in chat, enabling capture for its completer.
  static void markChatUse(String url) {
    _chatTouched.remove(url);
    _chatTouched[url] = ++_chatSeq;
    while (_chatTouched.length > _maxChatUrls) {
      _chatTouched.remove(_chatTouched.keys.first);
    }
  }

  static bool _isChatUrl(String url) => _chatTouched.containsKey(url);

  /// Captured animated emotes ordered by last touch, oldest first. Bounded so
  /// the decoded-frame cache cannot grow without limit; low-RAM devices lower
  /// the bound at startup.
  static final Map<String, int> _capturedOrder = <String, int>{};
  static int _capturedSeq = 0;
  static int maxCapturedEmotes = 20;

  /// Frames held across every captured emote. Each frame is its own GPU
  /// texture, and some drivers round even a 64px frame up to 64KB, so the
  /// frame count bounds memory better than the emote count. An emote whose
  /// cycle exceeds a quarter of this streams instead.
  static int maxCapturedFrames = 480;

  static int _capturedFrameTotal() {
    var total = 0;
    for (final url in _capturedOrder.keys) {
      final live = _liveByUrl[url];
      if (live == null || live._disposed) continue;
      total += live._frames?.frames.length ?? live._capturedCount;
    }
    return total;
  }

  /// Records that [url] holds captured frames and trims the oldest evictable
  /// entries back to streaming. Visible emotes are never trimmed; if every
  /// entry is active the cache is allowed to overflow until something scrolls
  /// away.
  static void _touchCaptured(String url) {
    _capturedOrder.remove(url);
    _capturedOrder[url] = ++_capturedSeq;
    while (_capturedOrder.length > maxCapturedEmotes || _capturedFrameTotal() > maxCapturedFrames) {
      String? victim;
      for (final candidate in _capturedOrder.keys) {
        final live = _liveByUrl[candidate];
        if (live == null || live._disposed || !live._visible) {
          victim = candidate;
          break;
        }
      }
      if (victim == null) break;
      final live = _liveByUrl[victim];
      _capturedOrder.remove(victim);
      if (live != null && !live._disposed && !live._dropCapture()) {
        PaintingBinding.instance.imageCache.evict(
          EmoteUrlProvider(victim, images: live.images, exactTiming: live.exactTiming),
        );
      }
    }
  }

  /// Frees every captured cycle while nothing renders (app backgrounded,
  /// memory pressure). Each falls back to its open stream and re-captures
  /// on the next pass; the frame on screen stays.
  static void releaseDecodedFrames() {
    for (final url in _capturedOrder.keys.toList()) {
      _capturedOrder.remove(url);
      final live = _liveByUrl[url];
      if (live == null || live._disposed) continue;
      if (live._dropCapture() && live._visible) live._startPlayback();
    }
  }

  /// Drops one url's captured cycle after its row scrolls past the retain
  /// margin. Visible completers keep their frames; the open codec resumes
  /// warm on scroll-back, so nothing refetches.
  static void releaseUrl(String url) {
    final live = _liveByUrl[url];
    if (live == null || live._disposed || live._visible) return;
    _capturedOrder.remove(url);
    live._dropCapture();
  }

  /// Whether [url]'s completer has captured a full cycle. Exposed for tests.
  @visibleForTesting
  static bool isFullyCaptured(String url) {
    final live = _liveByUrl[url];
    return live != null && !live._disposed && live._frames != null;
  }

  /// Captured frame count for [url], or 0. Exposed for tests.
  @visibleForTesting
  static int capturedFrameCount(String url) {
    final live = _liveByUrl[url];
    if (live == null || live._disposed) return 0;
    return live._capturedCount;
  }

  /// Seeds the captured-emote LRU without decoding. Exposed for tests.
  @visibleForTesting
  static void debugSeedCaptured(String url) => _touchCaptured(url);

  /// Captured-emote urls ordered oldest first. Exposed for tests.
  @visibleForTesting
  static List<String> get debugCapturedEmotes => List<String>.unmodifiable(_capturedOrder.keys);

  /// Clears the capture registries. Exposed for tests.
  @visibleForTesting
  static void debugResetCapture() {
    _chatTouched.clear();
    _capturedOrder.clear();
  }

  /// Seeds [url]'s playback from [sourceUrl]'s current frame for in-phase swap.
  static void seedPlayback(String url, String sourceUrl) {
    if (url == sourceUrl) return;
    final live = _liveByUrl[url];
    if (live != null && !live._disposed) {
      // A stream that has not shown a frame yet can still align to a seed.
      if (live._isPlaying && (live._frames != null || live._hasStreamFrame)) {
        if (_pendingSeeds[url] == sourceUrl) _pendingSeeds.remove(url);
        if (live._seedFromUrl == sourceUrl) live._seedFromUrl = null;
        return;
      }
      if (_pendingSeeds[url] == sourceUrl && live._seedFromUrl == sourceUrl) {
        return;
      }
    }
    _storeSeed(url, sourceUrl);
    _liveByUrl[url]?.seedFrom(sourceUrl);
  }

  /// Current frame index for [url] (0 when not loaded). Exposed for tests.
  @visibleForTesting
  static int currentFrame(String url) {
    final live = _liveByUrl[url];
    if (live == null || live._disposed) return 0;
    return live.currentFrameIndex;
  }

  /// Materialized cycle for [url] (null until captured). Exposed for tests.
  @visibleForTesting
  static EmoteFrameData? debugFrames(String url) => _liveByUrl[url]?._frames;

  /// Whether [url] has a decoded frame ready. No completer creation.
  static bool hasFrames(String url) {
    final live = _liveByUrl[url];
    if (live == null || live._disposed) return false;
    final frames = live._frames;
    if (frames != null && frames.frames.isNotEmpty) return true;
    return live._hasStreamFrame;
  }

  /// Retained decoded bytes for [url] split by holder, for the residency
  /// bench. Each image counts width*height*4 (one texture per image).
  @visibleForTesting
  static ({int framesBytes, int capturedBytes, bool hasSeed}) debugRetainedBytes(String url) {
    final live = _liveByUrl[url];
    if (live == null || live._disposed) return (framesBytes: 0, capturedBytes: 0, hasSeed: false);
    var framesBytes = 0;
    final frames = live._frames;
    if (frames != null) {
      for (final f in frames.frames) {
        framesBytes += f.width * f.height * 4;
      }
    }
    var capturedBytes = 0;
    for (final c in live._captured) {
      if (c != null) capturedBytes += c.width * c.height * 4;
    }
    return (framesBytes: framesBytes, capturedBytes: capturedBytes, hasSeed: live._engineSeed != null);
  }

  /// Shared completer for [url], created on demand.
  static _EmoteImageCompleter? _completerFor(String url, EmoteImages images) {
    final live = _liveByUrl[url];
    if (live != null && !live._disposed) return live;
    final stream = EmoteUrlProvider(url, images: images).resolve(ImageConfiguration.empty);
    final completer = stream.completer;
    if (completer is _EmoteImageCompleter && !completer._disposed) {
      return completer;
    }
    return null;
  }

  @override
  bool operator ==(Object other) => other is EmoteUrlProvider && other.url == url && other.exactTiming == exactTiming;

  @override
  int get hashCode => Object.hash(url, exactTiming);

  @override
  String toString() => 'EmoteUrlProvider($url)';
}

/// Streams emote frames to listeners (one completer per URL, shared via ImageCache). Custom loop only: animated WebP, playing GIFs, frozen GIFs (still), and stray statics (still). Animated WebP streams from the engine codec; frames the engine stalls or throws on swap to the pure-Dart compositor mid-loop. Engine-routable bytes (Twitch PNG/GIF, static WebP) resolve through the stock provider at call sites and never reach this completer; if they do (probe alts, tests), they render as a single static frame with no loop, no wrapper, no extra completer.
class _EmoteImageCompleter extends ImageStreamCompleter {
  _EmoteImageCompleter({
    required this.url,
    required this.images,
    required this._engineDecode,
    this.exactTiming = false,
  }) {
    EmoteUrlProvider.debugCompleterBuilds++;
    // Pick up seed queued before this completer existed.
    final queued = EmoteUrlProvider._pendingSeeds[url];
    if (queued != null && queued != url) _seedFromUrl = queued;
    _load();
  }

  final String url;
  final EmoteImages images;
  final ImageDecoderCallback _engineDecode;

  /// Paint textures keep their authored frame times (see [EmoteUrlProvider]).
  final bool exactTiming;

  /// Whether this completer advances frames. Paints ignore the emote idle
  /// rate and freeze only through their own setting; the animate toggle gates
  /// both.
  bool get _animating =>
      exactTiming ? EmoteUrlProvider.gifsEnabled && !EmoteUrlProvider.paintsFrozen : EmoteUrlProvider.animating;

  /// Materialized frames: frozen GIF, and statics. Also the captured cycle
  /// once streaming has retained every frame.
  EmoteFrameData? _frames;
  int _frameIndex = 0;

  /// Frames retained while streaming, indexed by engine frame index. Once all
  /// are present, playback hands over to [_frames] so a replay costs no
  /// decode. The codec stays open so a trim can resume streaming from it.
  List<ui.Image?> _captured = [];
  List<Duration> _capturedDurations = [];
  int _capturedCount = 0;

  /// Frames in one cycle for the active source (engine or ANMF count). Capture
  /// only completes once this many distinct frames have been retained.
  int _expectedFrameCount = 0;

  /// Streaming codec: animated WebP and playing GIFs. One live frame.
  ui.Codec? _codec;

  /// Parsed ANMF durations for streaming WebP; null uses the engine durations.
  List<Duration>? _streamDurations;
  int _streamEmitted = 0;
  bool _hasStreamFrame = false;
  bool _streamDecoding = false;
  bool _streamIsWebp = false;

  /// Last good engine frame, retained to seed the lazy fallback on a crash.
  ui.Image? _engineSeed;

  /// Lazy compositor fallback for animated WebP the engine cannot decode.
  WebpAnimInfo? _webpMeta;
  WebpEngineCompositor? _compositor;
  int _lazyIndex = 0;

  /// Fires only to request the next app frame; never emits frames itself.
  Timer? _frameTimer;
  int? _frameCallbackId;
  bool _disposed = false;

  /// Guards one engine frame decode; cancelled on dispose so a stalled
  /// engine never holds a live deadline past the completer.
  Timer? _streamTimeoutHandle;

  /// Ideal wall time (microseconds, wall clock) the next streamed frame is
  /// due. Each window extends the previous due instead of the emit time, so
  /// timer, vsync, and decode overhead never compounds into slow playback.
  /// Negative means unanchored: the next emission starts a fresh grid.
  int _streamDueUs = -1;

  /// Cycle position at last tick. Kept across pause/resume.
  Duration _cyclePosition = Duration.zero;

  /// True for animated GIFs (format flag).
  bool _isAnimatedGif = false;

  /// Last advanced timestamp. Null after stop (re-anchor on resume). Set during freeze (gap applied in one step).
  Duration? _shownTimestamp;

  /// Source URL for playback seed (cached smaller scale).
  String? _seedFromUrl;

  /// Bytes for [url]: the test override when set, else the owning image box.
  Future<Uint8List> _fetchBytes() {
    final override = EmoteUrlProvider.debugFetchOverride;
    if (override != null) return override(url);
    return images.bytes(url);
  }

  Future<void> _load() async {
    var fetched = false;
    try {
      if (EmoteUrlProvider.loadBackoff.isBlocked(url)) {
        // Deferred so the error reaches listeners attached after construction.
        await Future<void>.value();
        throw const _BackedOff();
      }
      final bytes = await _fetchBytes();
      fetched = true;
      if (_disposed) return;
      final format = sniffEmoteFormat(bytes);
      _isAnimatedGif = format == EmoteFormat.gif;
      if (format == EmoteFormat.webp && webpIsAnimated(bytes)) {
        final meta = parseWebpAnim(bytes);
        // Animated WebP streams from the engine, scheduled by the ANMF
        // durations the engine reports wrongly. The pure-Dart compositor is a
        // crash-only fallback installed mid-loop in _onStreamAppFrame.
        await _startStreaming(
          bytes,
          durations: [for (final f in meta.frames) Duration(milliseconds: f.durationMs)],
          isWebp: true,
        );
      } else if (format == EmoteFormat.gif) {
        await _startStreaming(bytes);
      } else {
        // Statics: one first frame, no loop. Animated emotes always stream;
        // freezing is a scheduling decision, not a load branch.
        await _loadSingleFrame(bytes);
      }
      EmoteUrlProvider.loadBackoff.forget(url);
    } on Object catch (error, stack) {
      if (error is! _BackedOff) JankLog.note('emote img fail');
      _reportQuietly(error, stack);
      if (error is! _BackedOff && (!_disposed || !fetched)) {
        // A gone URL or bytes that will not decode never recover; a stalled
        // decode, timeout, socket error or 5xx might.
        final gone = error is HttpExceptionWithStatus && (error.statusCode == 404 || error.statusCode == 410);
        final undecodable = fetched && error is! TimeoutException;
        EmoteUrlProvider.loadBackoff.record(url, permanent: gone || undecodable);
      }
      // Evict on error: ImageCache keeps stale errors forever otherwise, and
      // drop the live entry so a retry builds a fresh completer instead of
      // reusing this failed one.
      if (EmoteUrlProvider._liveByUrl[url] == this) {
        EmoteUrlProvider._liveByUrl.remove(url);
      }
      PaintingBinding.instance.imageCache.evict(EmoteUrlProvider(url, images: images, exactTiming: exactTiming));
      // Drop the seed too: a target that never loads must not pin the map.
      EmoteUrlProvider._pendingSeeds.remove(url);
    }
  }

  Future<void> _loadSingleFrame(Uint8List bytes) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    if (_disposed) {
      buffer.dispose();
      return;
    }
    final codec = await _engineDecode(buffer);
    if (_disposed) {
      codec.dispose();
      return;
    }
    final ui.FrameInfo frame;
    try {
      frame = await codec.getNextFrame();
    } finally {
      codec.dispose();
    }
    if (_disposed) {
      frame.image.dispose();
      return;
    }
    // Clone before disposing the frame so the image outlives it.
    final image = frame.image.clone();
    frame.image.dispose();
    _frames = EmoteFrameData(frames: [image], durations: [frame.duration]);
    JankLog.note('emote still');
    _emitFrame(0);
  }

  /// Opens a codec and streams its frames one at a time. [durations] overrides
  /// the engine frame durations (used for animated WebP, whose are unreliable).
  Future<void> _startStreaming(Uint8List bytes, {List<Duration>? durations, bool isWebp = false}) async {
    final ui.Codec codec;
    try {
      codec = await _withDecodeTimeout(EmoteUrlProvider._openCodec(bytes));
    } on Object catch (error) {
      if (_disposed) return;
      if (isWebp) {
        logDebug('[emote] engine WebP open stall, lazy fallback: $url ($error)');
        await _switchToLazyWebp(bytes: bytes);
        return;
      }
      rethrow;
    }
    if (_disposed) {
      codec.dispose();
      return;
    }
    _codec = codec;
    _streamDurations = durations;
    _streamIsWebp = isWebp;
    if (codec.frameCount > 0) _expectedFrameCount = codec.frameCount;
    if (isWebp && durations != null && codec.frameCount > 1 && durations.length != codec.frameCount) {
      // Engine frame count disagrees with the ANMF count: scheduling stays on
      // ANMF durations, but the mismatch is worth seeing in logs.
      logDebug(
        '[emote] WebP frame count mismatch: $url '
        'engine=${codec.frameCount} anmf=${durations.length}',
      );
    }
    // A sequential codec cannot seek; a WebP seed instead aligns the first
    // decode's grid (see _alignStreamToSeed). Engine GIF durations are unknown
    // up front, so their seed is dropped.
    if (!isWebp) {
      _seedFromUrl = null;
      EmoteUrlProvider._pendingSeeds.remove(url);
    }
    if (hasListeners) _startPlayback();
  }

  /// Notifies error listeners only. Silent details never dump through
  /// FlutterError.onError; late listeners still receive [_currentError].
  void _reportQuietly(Object error, StackTrace? stack) {
    reportError(exception: error, stack: stack, silent: true);
  }

  /// Seeds from [sourceUrl]'s current frame. Applied when frames land; ignored
  /// if already playing or streaming (a sequential codec cannot seek).
  void seedFrom(String? sourceUrl) {
    if (_disposed || sourceUrl == null || sourceUrl == url) return;
    if (_isPlaying && (_frames != null || _hasStreamFrame)) return;
    if (_frames == null && _hasStreamFrame) return;
    _seedFromUrl = sourceUrl;
    if (_frames != null) _applySeed();
  }

  void _applySeed() {
    if (_disposed) return;
    if (_isPlaying) return;
    final frames = _frames;
    if (frames == null || frames.frames.isEmpty) return;
    final sourceUrl = _seedFromUrl;
    if (sourceUrl == null) return;
    final source = EmoteUrlProvider._completerFor(sourceUrl, images);
    if (source == null) return;
    _seedFromUrl = null;
    EmoteUrlProvider._pendingSeeds.remove(url);
    // Copy the source's position inside its cycle so the swap happens in
    // phase (the modulo also maps it correctly when frame durations differ).
    final totalUs = frames.totalDuration.inMicroseconds;
    if (totalUs <= 0) return;
    if (source._frames != null) {
      _cyclePosition = Duration(microseconds: source._cyclePosition.inMicroseconds % totalUs);
      _frameIndex = _frameForOffset(frames, _cyclePosition.inMicroseconds);
    } else {
      // Streaming source: mirror its frame index. Seed at the END of that
      // frame's window: the source is already part way through showing it and
      // advances on its very next tick, which keeps the swap in phase.
      final sourceIndex = source.currentFrameIndex;
      if (sourceIndex <= 0) return;
      var accumulated = 0;
      for (var i = 0; i <= sourceIndex && i < frames.durations.length; i++) {
        accumulated += _safeFrameDurationUs(frames, i);
      }
      final posUs = accumulated % totalUs;
      _cyclePosition = Duration(microseconds: posUs);
      _frameIndex = _frameForOffset(frames, posUs);
    }
    _emitFrame(_frameIndex);
  }

  /// Whether a listener is attached. Visibility proxy for capture eviction.
  bool get _visible => hasListeners;

  /// Whether the playback loop is running or a pending timer will restart it.
  bool get _isPlaying =>
      _frameCallbackId != null || (_frameTimer?.isActive ?? false) || _awaitingSlot || _streamDecoding;

  /// Current frame index (self-driven, 0 when not loaded).
  int get currentFrameIndex {
    if (_frames != null || _hasStreamFrame) return _frameIndex;
    return 0;
  }

  /// Emits frame [index] as a clone. [setImage] clones again per listener and
  /// disposes the previous source, so the original must stay in [_frames].
  /// Returns false when nothing was emitted. A failed clone stops playback.
  bool _emitFrame(int index) {
    if (_disposed) return false;
    final frames = _frames;
    if (frames == null || frames.frames.isEmpty) return false;
    _frameIndex = index;
    final ui.Image clone;
    try {
      clone = frames.frames[index].clone();
    } on StateError {
      // Frame disposed prematurely: freeze on the last good frame.
      _stopPlayback();
      return false;
    }
    setImage(ImageInfo(image: clone, scale: 1.0, debugLabel: 'emote-$url'));
    return true;
  }

  /// Retains a clone of a decoded frame while streaming, so a completed cycle
  /// replays from memory instead of re-decoding. Chat-surfaced urls only. The
  /// clone is a refcount share, not a pixel copy.
  void _captureFrame(int index, ui.Image image, Duration duration) {
    if (_frames != null) return;
    if (!EmoteUrlProvider._isChatUrl(url)) return;
    if (_expectedFrameCount > EmoteUrlProvider.maxCapturedFrames ~/ 4) return;
    while (_captured.length <= index) {
      _captured.add(null);
      _capturedDurations.add(Duration.zero);
    }
    if (_captured[index] != null) return;
    _captured[index] = image.clone();
    _capturedDurations[index] = duration;
    _capturedCount++;
    EmoteUrlProvider._touchCaptured(url);
  }

  /// Switches to array playback once every captured frame is present. Returns
  /// true when it took over, so the caller stops touching the codec.
  bool _completeCaptureIfReady() {
    if (_frames != null) return false;
    final expected = _expectedFrameCount;
    if (expected <= 0) return false;
    // Require at least one full cycle to have streamed and every slot filled,
    // so a lazily grown prefix is not mistaken for a complete cycle.
    if (_streamEmitted < expected) return false;
    if (_captured.length < expected || _capturedCount < expected) return false;
    final frames = <ui.Image>[];
    final durations = <Duration>[];
    for (var i = 0; i < expected; i++) {
      final frame = _captured[i];
      if (frame == null) return false;
      frames.add(frame);
      final d = _capturedDurations[i];
      durations.add(d > Duration.zero ? d : const Duration(microseconds: 16000));
    }
    _frames = EmoteFrameData(frames: frames, durations: durations);
    _captured.clear();
    _capturedDurations.clear();
    _capturedCount = 0;
    _expectedFrameCount = 0;
    // Pause the stream and hand the elapsed-time clock the materialized set.
    _frameTimer?.cancel();
    _frameTimer = null;
    final seed = _engineSeed;
    _engineSeed = null;
    seed?.dispose();
    _streamDueUs = -1;
    _seedFromUrl = null;
    EmoteUrlProvider._pendingSeeds.remove(url);
    // Continue from the frame that was just shown, not the next one: the last
    // decoded frame is already on screen, so seek to its window start.
    final totalUs = _frames!.totalDuration.inMicroseconds;
    if (totalUs > 0 && _streamEmitted > 0) {
      var posUs = 0;
      for (var i = 0; i < _streamEmitted - 1; i++) {
        posUs += _safeFrameDurationUs(_frames!, i % _frames!.frames.length);
      }
      _cyclePosition = Duration(microseconds: posUs % totalUs);
      _frameIndex = _frameForOffset(_frames!, _cyclePosition.inMicroseconds);
    }
    _shownTimestamp = null;
    _hasStreamFrame = true;
    _scheduleAppFrame();
    JankLog.note('emote captured');
    return true;
  }

  /// Drops the captured cycle and resumes streaming from the open codec, so
  /// an LRU trim frees decoded frames without making [url] cold. Returns
  /// false when there is no stream to fall back to.
  bool _dropCapture() {
    if (_codec == null && _compositor == null) return false;
    _stopPlayback();
    final frames = _frames;
    _frames = null;
    if (frames != null) {
      for (final frame in frames.frames) {
        frame.dispose();
      }
    }
    for (final frame in _captured) {
      frame?.dispose();
    }
    _captured = [];
    _capturedDurations = [];
    _capturedCount = 0;
    _expectedFrameCount = _codec?.frameCount ?? _webpMeta?.frames.length ?? 0;
    return true;
  }

  /// A decoded frame waiting for the shared tick, and its tick slot.
  ui.Image? _heldFrame;
  Timer? _heldEmit;

  /// Shows a freshly decoded frame on the next shared tick instead of the
  /// moment its decode lands. Decodes finish at scattered times, and each
  /// would otherwise cost its own app frame; held, they share the tick's.
  void _emitDecoded(ui.Image image) {
    _heldFrame?.dispose();
    _heldFrame = image;
    if (_heldEmit?.isActive ?? false) return;
    // Paints keep their own frame times; holding them for a nearby emote tick
    // would add up to a period of lag.
    if (exactTiming) {
      _releaseHeld();
      return;
    }
    _heldEmit = EmoteUrlProvider.joinPendingTick(_releaseHeld);
    if (_heldEmit == null) _releaseHeld();
  }

  void _releaseHeld() {
    _heldEmit?.cancel();
    _heldEmit = null;
    final image = _heldFrame;
    _heldFrame = null;
    if (image == null) return;
    if (_disposed) {
      image.dispose();
      return;
    }
    setImage(ImageInfo(image: image, scale: 1.0, debugLabel: 'emote-$url'));
  }

  /// Starts the playback loop. App frames drive emission; timer requests next frame.
  void _startPlayback() {
    if (_disposed || !hasListeners) return;
    if (_isPlaying) return;
    if (_frames == null && (_codec != null || _compositor != null)) {
      // Animations off: still emit the first frame, then hold it. The tick
      // scheduler below schedules nothing while off, so playback freezes.
      if (!_animating && _hasStreamFrame) return;
      _scheduleStreamAppFrame();
      return;
    }
    final frames = _frames;
    if (frames == null || frames.frames.isEmpty) return;
    if (frames.totalDuration <= Duration.zero) return;
    // Animations off: the current frame was already emitted; hold it.
    if (!_animating) return;
    _scheduleAppFrame();
  }

  /// Re-evaluates after the animations toggle flips: freezes/resumes any
  /// animated emote in place. Span rebuilds (cache key includes the toggle)
  /// move frozen Twitch GIFs between the stock and custom providers; this
  /// only pauses/resumes live loops.
  void _refreshForAnimations() {
    if (_disposed) return;
    if (!_isAnimatedGif && !_streamIsWebp && _compositor == null) return;
    if (_frames == null && _codec == null && _compositor == null) return;
    if (!hasListeners) return;
    if (!_animating) {
      if (_isPlaying) _stopPlayback();
    } else if (!_isPlaying) {
      _startPlayback();
    }
  }

  /// Pauses playback. Clears timestamp for re-anchor on resume; keeps cycle position.
  void _stopPlayback() {
    _frameTimer?.cancel();
    _frameTimer = null;
    _awaitingSlot = false;
    final id = _frameCallbackId;
    if (id != null) {
      SchedulerBinding.instance.cancelFrameCallbackWithId(id);
      _frameCallbackId = null;
    }
    _shownTimestamp = null;
    // Invalidate the stream grid so resume re-anchors instead of repaying
    // paused time as immediate back-to-back ticks.
    _streamDueUs = -1;
    _seekingSeed = false;
  }

  void _scheduleAppFrame() {
    if (_disposed || !hasListeners || _isPlaying) return;
    final frames = _frames;
    if (frames == null || frames.frames.isEmpty) return;
    _frameCallbackId = SchedulerBinding.instance.scheduleFrameCallback(_onAppFrame);
  }

  void _onAppFrame(Duration timeStamp) {
    _frameCallbackId = null;
    if (_disposed || !hasListeners) return;
    final frames = _frames;
    if (frames == null || frames.frames.isEmpty) return;
    final totalUs = frames.totalDuration.inMicroseconds;
    if (totalUs <= 0) return;

    final shown = _shownTimestamp;
    var posUs = _cyclePosition.inMicroseconds;
    if (shown != null) {
      // Apply full elapsed gap in one step (handles VM freeze jumps).
      posUs = (posUs + (timeStamp - shown).inMicroseconds) % totalUs;
      _cyclePosition = Duration(microseconds: posUs);
      final index = _frameForOffset(frames, posUs);
      if (index != _frameIndex && !_emitFrame(index)) return;
    }
    _shownTimestamp = timeStamp;

    // Schedule next tick at frame window end; frozen holds this frame.
    if (_frameTimer != null || !_animating) return;
    var remainingUs = _frameEndUs(frames, _frameIndex) - posUs;
    if (remainingUs <= 0) {
      remainingUs = 16000; // Zero-duration guard: next vsync.
    }
    _frameTimer = EmoteUrlProvider.runOnTick(remainingUs, () {
      _frameTimer = null;
      _scheduleAppFrame();
    });
  }

  /// Requests the next app frame for the streaming loop. Never decodes here:
  /// the app-frame callback decodes, so nothing is queued while paused.
  void _scheduleStreamAppFrame() {
    if (_disposed || !hasListeners) return;
    if (_frameCallbackId != null || _streamDecoding) return;
    if (_frames != null || (_codec == null && _compositor == null)) return;
    _frameCallbackId = SchedulerBinding.instance.scheduleFrameCallback(
      _animating ? _onStreamFrameRequest : _onStreamAppFrame,
    );
  }

  void _onStreamFrameRequest(Duration _) {
    _frameCallbackId = null;
    _onStreamTick();
  }

  Future<void> _onStreamAppFrame(Duration timeStamp) async {
    _frameCallbackId = null;
    if (_disposed || !hasListeners) return;
    final codec = _codec;
    if (codec == null) {
      if (_compositor != null) await _onLazyAppFrame();
      return;
    }
    if (_streamIsWebp &&
        EmoteUrlProvider.debugWebpEngineFailAfter >= 0 &&
        _streamEmitted >= EmoteUrlProvider.debugWebpEngineFailAfter) {
      await _switchToLazyWebp();
      return;
    }
    _streamDecoding = true;
    if (!_hasStreamFrame) _alignStreamToSeed();
    var skipped = 0;
    while (true) {
      final ui.FrameInfo frame;
      try {
        frame = await _nextStreamFrame(codec);
      } on Object catch (error, stack) {
        _streamDecoding = false;
        if (_disposed || !hasListeners) return;
        if (_streamIsWebp) {
          // The engine stalls or throws on some frames: swap to the pure-Dart
          // compositor and keep the same playback loop.
          logDebug('[emote] engine WebP stall, lazy fallback: $url ($error)');
          await _switchToLazyWebp();
          return;
        }
        _reportQuietly(error, stack);
        _stopPlayback();
        return;
      }
      // A dropped frame still advanced the codec, so it still counts: the
      // count picks each frame's ANMF duration and capture slot, and a skipped
      // count pairs every later frame with its neighbour's duration.
      if (_disposed || _codec != codec || !hasListeners) {
        frame.image.dispose();
        if (_codec == codec) _streamEmitted++;
        _streamDecoding = false;
        return;
      }
      if (!_animating && _hasStreamFrame) {
        // Toggled off mid-decode with a frame showing: drop and hold.
        frame.image.dispose();
        _streamEmitted++;
        _streamDecoding = false;
        return;
      }
      final durations = _streamDurations;
      final duration = durations == null || durations.isEmpty
          ? frame.duration
          : durations[_streamEmitted % durations.length];
      final index = codec.frameCount > 0 ? _streamEmitted % codec.frameCount : _streamEmitted;
      // A single frame has no loop to capture; the emitted frame is enough.
      if (codec.frameCount > 1) _captureFrame(index, frame.image, duration);
      // Drop frames whose window already elapsed so playback tracks the wall
      // clock instead of the decode rate. Bounded to one cycle per tick so a
      // background gap cannot burst-decode the whole animation.
      final nowUs = DateTime.now().microsecondsSinceEpoch;
      final windowUs = _safeStreamDuration(duration).inMicroseconds;
      final stale =
          !exactTiming &&
          (_hasStreamFrame || _seekingSeed) &&
          _streamDueUs >= 0 &&
          nowUs >= _streamDueUs + windowUs &&
          skipped < codec.frameCount;
      if (stale) {
        _streamDueUs += windowUs;
        _streamEmitted++;
        skipped++;
        frame.image.dispose();
        continue;
      }
      _frameIndex = index;
      if (!_hasStreamFrame) JankLog.note('emote stream');
      _hasStreamFrame = true;
      _seekingSeed = false;
      if (_streamIsWebp) {
        // A capture clone already holds these pixels, so keeping the raw
        // frame too doubles it until a crash that may never come. Gated
        // urls (no capture) keep the seed: it is their only canvas.
        final dup = index < _captured.length && _captured[index] != null;
        _engineSeed?.dispose();
        _engineSeed = dup ? null : frame.image;
      }
      _emitDecoded(frame.image.clone());
      if (!_streamIsWebp) frame.image.dispose();
      _streamEmitted++;
      _streamDecoding = false;
      // A single-frame codec emits once, like the materialized static path.
      if (codec.frameCount <= 1) {
        _codec = null;
        codec.dispose();
        return;
      }
      if (_completeCaptureIfReady()) return;
      _scheduleNextStreamTick(duration);
      return;
    }
  }

  /// True while the first decodes skip ahead to a seed source's phase.
  bool _seekingSeed = false;

  /// Starts a WebP stream in phase with [_seedFromUrl] (the scale it replaces).
  /// A sequential codec cannot seek, so this anchors the grid at the start of
  /// the source's current cycle and lets the stale-frame skip fast-forward:
  /// at most one cycle of decodes, and the time they take is accounted for.
  void _alignStreamToSeed() {
    final sourceUrl = _seedFromUrl;
    final durations = _streamDurations;
    if (sourceUrl == null) return;
    _seedFromUrl = null;
    EmoteUrlProvider._pendingSeeds.remove(url);
    if (!_streamIsWebp || durations == null || durations.isEmpty) return;
    final source = EmoteUrlProvider._liveByUrl[sourceUrl];
    if (source == null || source._disposed) return;
    final cycleStartUs = source._cycleStartUs();
    if (cycleStartUs == null) return;
    var totalUs = 0;
    for (final d in durations) {
      totalUs += _safeStreamDuration(d).inMicroseconds;
    }
    if (totalUs <= 0) return;
    final nowUs = DateTime.now().microsecondsSinceEpoch;
    _streamDueUs = nowUs - (nowUs - cycleStartUs) % totalUs;
    _seekingSeed = true;
  }

  /// Wall time (microseconds) the current cycle started, or null when not
  /// playing on a known grid.
  int? _cycleStartUs() {
    final nowUs = DateTime.now().microsecondsSinceEpoch;
    final frames = _frames;
    if (frames != null) {
      if (!_isPlaying) return null;
      return nowUs - _cyclePosition.inMicroseconds;
    }
    final durations = _streamDurations;
    if (!_hasStreamFrame || _streamDueUs < 0 || durations == null) return null;
    if (durations.isEmpty) return null;
    // _streamDueUs is when the frame after the shown one is due.
    var endUs = 0;
    for (var i = 0; i <= _frameIndex && i < durations.length; i++) {
      endUs += _safeStreamDuration(durations[i]).inMicroseconds;
    }
    return _streamDueUs - endUs;
  }

  /// Schedules the next streamed frame on the ideal grid: the window extends
  /// the previous due time, not the emit time, so per-tick overhead shifts
  /// individual frames but never slows the average rate. A negative wait
  /// fires immediately; the grid still advances by full windows.
  void _scheduleNextStreamTick(Duration window) {
    // Animations off: hold the already-emitted frame and schedule nothing.
    // Resume re-anchors from _stopPlayback's invalidation.
    if (!_animating) return;
    final windowUs = _safeStreamDuration(window).inMicroseconds;
    final nowUs = DateTime.now().microsecondsSinceEpoch;
    var dueUs = _streamDueUs < 0 ? nowUs + _emotesStartStaggerUs(url) : _streamDueUs;
    if (exactTiming) {
      // Paint frames decode unevenly; anchoring each one to now + its own
      // duration keeps the cadence even instead of firing a catch-up burst.
      dueUs = _streamDueUs < 0 ? nowUs + _emotesStartStaggerUs(url) : nowUs;
    } else if (dueUs < nowUs - 3 * windowUs) {
      // A stall longer than a few frames (backgrounding, VM freeze) leaves the
      // grid far behind wall clock; stepping through the backlog replays missed
      // frames back-to-back at super speed, so drop it and resume from now.
      dueUs = nowUs;
    }
    _streamDueUs = dueUs + windowUs;
    var waitUs = _streamDueUs - DateTime.now().microsecondsSinceEpoch;
    if (waitUs < 0) waitUs = 0;
    // Late frames past their window are skipped at decode, not slowed.
    _frameTimer = EmoteUrlProvider.runOnTick(waitUs, _onStreamTick, align: !exactTiming);
  }

  /// Fires when a streamed frame is due. Decodes immediately while the app is
  /// rendering, so playback tracks the wall clock instead of the render frame
  /// rate; a late tick fires again at once and catches up instead of slowing.
  /// While frames are disabled (backgrounded) it parks on a frame callback and
  /// resumes with the app, so nothing decodes offscreen.
  void _onStreamTick() {
    _frameTimer = null;
    if (_disposed || !hasListeners) return;
    if (!_animating || _streamDecoding) return;
    if (!SchedulerBinding.instance.framesEnabled) {
      _scheduleStreamAppFrame();
      return;
    }
    // Cap concurrent decodes so bulk restarts stagger instead of stacking
    // decode cost into the same frame; each emote keeps its grid phase.
    if (_inFlightDecodes >= _maxConcurrentDecodes) {
      if (!_awaitingSlot) {
        _awaitingSlot = true;
        _slotWaiters.add(this);
      }
      return;
    }
    unawaited(_countedDecode());
  }

  /// Concurrent engine decodes in flight across all completers.
  static int _inFlightDecodes = 0;
  static const _maxConcurrentDecodes = 3;

  /// Completers whose tick came due while every decode slot was busy, woken
  /// in order as slots free up.
  static final Queue<_EmoteImageCompleter> _slotWaiters = Queue();
  bool _awaitingSlot = false;

  Future<void> _countedDecode() async {
    _inFlightDecodes++;
    try {
      await _onStreamAppFrame(Duration.zero);
    } finally {
      _inFlightDecodes--;
      _wakeSlotWaiter();
    }
  }

  /// Wakes queued completers until the free slots are taken. A waker that
  /// skips its decode (paused, disposed) leaves the slot to the next one.
  static void _wakeSlotWaiter() {
    while (_slotWaiters.isNotEmpty && _inFlightDecodes < _maxConcurrentDecodes) {
      final next = _slotWaiters.removeFirst();
      if (!next._awaitingSlot) continue;
      next._awaitingSlot = false;
      next._onStreamTick();
    }
  }

  /// Awaits an engine decode, failing after [_streamFrameTimeout]. Tracks a
  /// shared deadline handle so dispose can cancel it without leaving a timer
  /// behind that outlives the completer.
  Future<T> _withDecodeTimeout<T>(Future<T> future) {
    final completer = Completer<T>();
    var timedOut = false;
    final timer = EmoteUrlProvider._runOnDecodeDeadline(_streamFrameTimeout, () {
      timedOut = true;
      if (!completer.isCompleted) {
        completer.completeError(TimeoutException('emote decode stalled', _streamFrameTimeout));
      }
    });
    _streamTimeoutHandle = timer;
    future.then(
      (value) {
        timer.cancel();
        if (identical(_streamTimeoutHandle, timer)) _streamTimeoutHandle = null;
        if (timedOut) {
          // The watchdog already failed this decode; the caller moved on, so
          // free whatever the abandoned decode produced instead of leaking it.
          _disposeLateDecode(value);
          return;
        }
        if (!completer.isCompleted) completer.complete(value);
      },
      onError: (Object error, StackTrace stack) {
        timer.cancel();
        if (identical(_streamTimeoutHandle, timer)) _streamTimeoutHandle = null;
        if (!completer.isCompleted) completer.completeError(error, stack);
      },
    );
    return completer.future;
  }

  /// Frees a decode result the watchdog abandoned before the caller saw it.
  static void _disposeLateDecode(Object? value) {
    if (value is ui.Codec) {
      value.dispose();
    } else if (value is ui.FrameInfo) {
      value.image.dispose();
    } else if (value is ui.Image) {
      value.dispose();
    }
  }

  /// Awaits the next engine frame under the decode watchdog.
  Future<ui.FrameInfo> _nextStreamFrame(ui.Codec codec) => _withDecodeTimeout(codec.getNextFrame());

  /// Cancels the engine decode watchdog so it never outlives the completer.
  void _cancelStreamDecode() {
    _streamTimeoutHandle?.cancel();
    _streamTimeoutHandle = null;
  }

  /// Replaces the failing engine WebP codec with the lazy pure-Dart compositor.
  /// Re-fetches the bytes (disk cache is warm) unless the caller already holds
  /// them, so steady-state streaming holds no file bytes. The engine's last
  /// good frame seeds the accumulated canvas.
  Future<void> _switchToLazyWebp({Uint8List? bytes}) async {
    final codec = _codec;
    _codec = null;
    codec?.dispose();
    ui.Image? seed = _engineSeed;
    _engineSeed = null;
    if (seed == null && _streamEmitted > 0 && _expectedFrameCount > 0) {
      // Move the newest capture clone into the canvas: the same pixels the
      // seed would hold. The lazy loop re-captures the slot on its wrap.
      final at = (_streamEmitted - 1) % _expectedFrameCount;
      if (at < _captured.length) {
        seed = _captured[at];
        if (seed != null) {
          _captured[at] = null;
          _capturedCount--;
        }
      }
    }
    try {
      bytes ??= await _fetchBytes();
    } on Object catch (error, stack) {
      seed?.dispose();
      if (!_disposed) {
        _reportQuietly(error, stack);
        _stopPlayback();
      }
      return;
    }
    if (_disposed) {
      seed?.dispose();
      return;
    }
    final meta = parseWebpAnim(bytes);
    if (meta.frames.isEmpty) {
      seed?.dispose();
      _stopPlayback();
      return;
    }
    final compositor = WebpEngineCompositor(meta.canvasW, meta.canvasH);
    if (seed != null) compositor.seedStream(seed);
    _webpMeta = meta;
    _compositor = compositor;
    _lazyIndex = _streamEmitted % meta.frames.length;
    _expectedFrameCount = meta.frames.length;
    _scheduleStreamAppFrame();
  }

  /// Composites one lazy frame onto the retained canvas and schedules the next
  /// at the frame's ANMF duration. The canvas is retained; emitted clones own
  /// their pixels, so a later composite never invalidates a displayed frame.
  Future<void> _onLazyAppFrame() async {
    final meta = _webpMeta;
    final compositor = _compositor;
    if (meta == null || compositor == null) return;
    if (_disposed || !hasListeners) return;
    _streamDecoding = true;
    final i = _lazyIndex;
    final frameMeta = meta.frames[i];
    ui.Codec? codec;
    ui.Image? bitmap;
    try {
      // A loop wrap starts from a blank canvas: frame 0 is not a delta over the
      // previous frame. At a crash seed, i resumes where the engine stopped.
      if (i == 0) compositor.resetStream();
      final ui.Codec newCodec = await _withDecodeTimeout(
        EmoteUrlProvider._openCodec(buildStandaloneFrameWebp(frameMeta)),
      );
      codec = newCodec;
      final hi = await _withDecodeTimeout(newCodec.getNextFrame());
      bitmap = hi.image;
      final prevMeta = i > 0 ? meta.frames[i - 1] : null;
      final out = await compositor.compositeStream(prevMeta, frameMeta, bitmap);
      bitmap.dispose();
      codec.dispose();
      bitmap = null;
      codec = null;
      if (_disposed || _compositor != compositor || !hasListeners) {
        // The compositor owns the canvas, so free it once the loop is gone.
        if (_disposed || _compositor != compositor) compositor.resetStream();
        _streamDecoding = false;
        return;
      }
      if (!_animating && _hasStreamFrame) {
        // Toggled off mid-decode with a frame showing: consume the frame
        // without emitting it, mirroring the engine path's dropped decode.
        // [out] is the compositor's retained canvas, which it frees itself.
        _lazyIndex = (i + 1) % meta.frames.length;
        _streamDecoding = false;
        return;
      }
      _frameIndex = i;
      if (!_hasStreamFrame) JankLog.note('emote stream');
      _hasStreamFrame = true;
      _captureFrame(i, out, Duration(milliseconds: frameMeta.durationMs));
      _emitDecoded(out.clone());
      // Counts toward a full cycle, so a captured set hands off to array
      // playback instead of re-decoding every frame forever.
      _streamEmitted++;
    } on Object catch (error, stack) {
      bitmap?.dispose();
      codec?.dispose();
      _streamDecoding = false;
      if (!_disposed) {
        logDebug('[emote] lazy compositor failed: $url ($error)');
        _reportQuietly(error, stack);
        _stopPlayback();
      }
      return;
    }
    _streamDecoding = false;
    _lazyIndex = (i + 1) % meta.frames.length;
    if (_completeCaptureIfReady()) return;
    _scheduleNextStreamTick(Duration(milliseconds: frameMeta.durationMs));
  }

  static Duration _safeStreamDuration(Duration duration) =>
      duration > Duration.zero ? duration : const Duration(microseconds: 16000);

  /// Frame index covering [offsetUs] in the cycle.
  static int _frameForOffset(EmoteFrameData frames, int offsetUs) {
    var accumulated = 0;
    for (var i = 0; i < frames.durations.length; i++) {
      accumulated += _safeFrameDurationUs(frames, i);
      if (offsetUs < accumulated) return i;
    }
    return frames.durations.length - 1;
  }

  /// End offset (inside the cycle) of frame [index]'s duration window.
  static int _frameEndUs(EmoteFrameData frames, int index) {
    var accumulated = 0;
    for (var i = 0; i <= index; i++) {
      accumulated += _safeFrameDurationUs(frames, i);
    }
    return accumulated;
  }

  static int _safeFrameDurationUs(EmoteFrameData frames, int index) {
    final us = frames.durations[index].inMicroseconds;
    return us > 0 ? us : 16000;
  }

  @override
  void addListener(ImageStreamListener listener) {
    super.addListener(listener);
    if (_disposed || !hasListeners) return;
    // Register only once a listener attaches: a completer created but never
    // rendered (seed lookup) must not be retained by the live map.
    EmoteUrlProvider._liveByUrl[url] = this;
    if (_frames != null || _codec != null || _compositor != null) {
      // Resume animated playback when a listener returns.
      _startPlayback();
    }
  }

  @override
  void removeListener(ImageStreamListener listener) {
    // Pause only when the last listener leaves. The decode watchdog keeps
    // running: a stalled decode must still time out and free its slot.
    super.removeListener(listener);
    if (hasListeners) return;
    _stopPlayback();
  }

  @override
  @mustCallSuper
  void onDisposed() {
    _disposed = true;
    _heldEmit?.cancel();
    _heldEmit = null;
    _heldFrame?.dispose();
    _heldFrame = null;
    // A newer completer for this URL owns the live and captured entries.
    final live = EmoteUrlProvider._liveByUrl[url] == this;
    if (live) EmoteUrlProvider._liveByUrl.remove(url);
    _stopPlayback();
    _cancelStreamDecode();
    // A disposed completer must not stay queued for a decode slot.
    _slotWaiters.remove(this);
    _seedFromUrl = null;
    EmoteUrlProvider._pendingSeeds.remove(url);
    final codec = _codec;
    _codec = null;
    codec?.dispose();
    final compositor = _compositor;
    _compositor = null;
    _webpMeta = null;
    compositor?.resetStream();
    final seed = _engineSeed;
    _engineSeed = null;
    seed?.dispose();
    final frames = _frames;
    _frames = null;
    if (frames != null) {
      for (final frame in frames.frames) {
        frame.dispose();
      }
    }
    for (final frame in _captured) {
      frame?.dispose();
    }
    _captured = [];
    _capturedDurations = [];
    _capturedCount = 0;
    _expectedFrameCount = 0;
    if (live) EmoteUrlProvider._capturedOrder.remove(url);
    super.onDisposed();
  }
}

/// Emotes sharing one tick timer, and the zone that timer lives in.
class _TickBucket {
  _TickBucket(this.zone, this.due);
  final Zone zone;
  final int due;
  late final Timer timer;
  final Set<_TickHandle> handles = {};

  void fire() {
    final map = EmoteUrlProvider._tickBuckets;
    if (identical(map[due], this)) map.remove(due);
    for (final h in handles.toList()) {
      try {
        h._fire();
      } catch (error, stack) {
        Zone.current.handleUncaughtError(error, stack);
      }
    }
    handles.clear();
  }

  /// Drops [h]; the last one out cancels the shared timer.
  void remove(_TickHandle h) {
    if (!handles.remove(h) || handles.isNotEmpty) return;
    timer.cancel();
    final map = EmoteUrlProvider._tickBuckets;
    if (identical(map[due], this)) map.remove(due);
  }
}

/// One emote's slot in a shared tick; cancelling skips only this callback.
class _TickHandle implements Timer {
  _TickHandle(this._callback, this._bucket);
  void Function()? _callback;
  final _TickBucket _bucket;

  void _fire() {
    final f = _callback;
    _callback = null;
    f?.call();
  }

  @override
  bool get isActive => _callback != null;

  @override
  int get tick => 0;

  @override
  void cancel() {
    if (_callback == null) return;
    _callback = null;
    _bucket.remove(this);
  }
}

/// Decode deadlines sharing one timer, ordered by their exact due time.
class _DecodeDeadlineQueue {
  _DecodeDeadlineQueue(this.zone);

  final Zone zone;
  final SplayTreeMap<int, Set<_DecodeDeadlineHandle>> _deadlines = SplayTreeMap<int, Set<_DecodeDeadlineHandle>>();
  Timer? _timer;
  int _dueUs = 0;
  bool _firing = false;

  _DecodeDeadlineHandle add(Duration delay, void Function() callback) {
    final dueUs = clock.now().add(delay).microsecondsSinceEpoch;
    final handle = _DecodeDeadlineHandle(callback, this, dueUs);
    (_deadlines[dueUs] ??= <_DecodeDeadlineHandle>{}).add(handle);
    if (!_firing && (_timer == null || dueUs < _dueUs)) _arm(dueUs);
    return handle;
  }

  void remove(_DecodeDeadlineHandle handle) {
    final handles = _deadlines[handle._dueUs];
    if (handles == null || !handles.remove(handle) || handles.isNotEmpty) {
      return;
    }
    _deadlines.remove(handle._dueUs);
    if (_firing || _dueUs != handle._dueUs) return;
    _armNext();
  }

  void _armNext() {
    _timer?.cancel();
    _timer = null;
    if (_deadlines.isEmpty) {
      EmoteUrlProvider._decodeDeadlineQueues.remove(zone);
      return;
    }
    _arm(_deadlines.firstKey()!);
  }

  void _arm(int dueUs) {
    _timer?.cancel();
    _dueUs = dueUs;
    zone.run(() {
      final nowUs = clock.now().microsecondsSinceEpoch;
      final waitUs = dueUs > nowUs ? dueUs - nowUs : 0;
      _timer = Timer(Duration(microseconds: waitUs), _fire);
    });
  }

  void _fire() {
    _timer = null;
    _firing = true;
    try {
      while (_deadlines.isNotEmpty && _deadlines.firstKey()! <= clock.now().microsecondsSinceEpoch) {
        final dueUs = _deadlines.firstKey()!;
        final handles = _deadlines.remove(dueUs)!.toList();
        for (final handle in handles) {
          try {
            handle._fire();
          } catch (error, stack) {
            zone.handleUncaughtError(error, stack);
          }
        }
      }
    } finally {
      _firing = false;
      _armNext();
    }
  }
}

/// One decode's slot in the shared deadline queue.
class _DecodeDeadlineHandle implements Timer {
  _DecodeDeadlineHandle(this._callback, this._queue, this._dueUs);

  void Function()? _callback;
  final _DecodeDeadlineQueue _queue;
  final int _dueUs;

  void _fire() {
    final f = _callback;
    _callback = null;
    f?.call();
  }

  @override
  bool get isActive => _callback != null;

  @override
  int get tick => 0;

  @override
  void cancel() {
    if (_callback == null) return;
    _callback = null;
    _queue.remove(this);
  }
}
