import 'dart:async';
import 'dart:collection';
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart' show HttpExceptionWithStatus;

import '../emotes/emote.dart';
import '../util/decode_deadline.dart';
import '../util/log.dart';
import '../util/set_notifier.dart';
import '../services/emote_images.dart';
import 'emote_decode.dart';

/// Engine decode timeout for animated streaming. Per-frame engine decode
/// costs milliseconds, so this only fires on a stalled engine.
const Duration _streamFrameTimeout = Duration(seconds: 1);

/// Deterministic start stagger per URL, 0 to 50ms. Survives restarts
/// because it derives from the URL, not the restart time, so bulk
/// restarts spread stream grids instead of decoding in lockstep.
int _emotesStartStaggerUs(String url) => (url.hashCode & 0x7fffffff) % 50000;

/// Whether [emote] renders through the custom completer loop. True for
/// animated emotes of every provider: catalog metadata is exact and the
/// loop sniffs the bytes, so a Twitch animated URL plays and captures
/// under the shared budget like any other. Everything else, statics and
/// tag-fallback Twitch emotes whose animation state is unknown, resolves
/// through the stock provider: one shared engine decode per URL with no
/// wrapper, no extra completer, no registry entry. [animateGifs] no
/// longer changes the route and stays only for call compatibility.
/// Shared routing rule for chat, menu, sheet, and panel.
bool emoteUsesCustomLoop(Emote emote, {required bool animateGifs}) => emote.isAnimated;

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

/// ImageProvider for emote URLs. Keyed by [url] for shared decode/playback. Animated WebP streams from the engine; a failed or stalled frame is retried and the codec reopened once.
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

  /// Whether animated emotes play. False freezes at current frame. Synced
  /// from prefs.
  static bool gifsEnabled = true;

  /// Toggles emote animation, freezing/resuming live completers.
  static void applyGifsEnabled(bool enabled) {
    final changed = gifsEnabled != enabled;
    gifsEnabled = enabled;
    playing.value = animating;
    for (final completer in List.of(_liveByUrl.values)) {
      completer._refreshForAnimations();
    }
    if (changed) logDebug('[emote] animations=$enabled');
    _syncStallWatchdog();
  }

  /// Emote frame rate cap. Every animated emote wakes on the same tick grid,
  /// so any number of them costs at most this many frames a second. 0 holds
  /// every emote on its current frame.
  static int frameRate = 60;

  /// Paint texture decode cap. Paint completers run with exactTiming, so the
  /// emote grid never gates them; this is the provider-owned copy of the
  /// paint cap, set through SevenTvPaintService.paintFrameRate. 0 uncapped.
  static int paintFrameRate = 15;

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
    logDebug('[emote] paints frozen=$frozen', persist: false);
    _syncStallWatchdog();
  }

  /// [animating] as a listenable, for stock-provider emotes (playing Twitch
  /// GIFs) that pause through [TickerMode] instead of the custom loop.
  static final SetValueNotifier<bool> playing = SetValueNotifier(true);

  /// Sets [frameRate], freezing or resuming live completers when it crosses 0.
  static void applyFrameRate(int fps) {
    final was = animating;
    frameRate = fps;
    playing.value = animating;
    if (animating != was) {
      // Console only: the idle transition is frequent and adds nothing to the
      // on-disk trail.
      logDebug('[emote] fps=$fps animating=$animating', persist: false);
      for (final completer in List.of(_liveByUrl.values)) {
        completer._refreshForAnimations();
      }
      _syncStallWatchdog();
    }
  }

  /// Stretches [waitUs] to end on the next shared tick at [frameRate].
  @visibleForTesting
  static int alignWaitUs(int waitUs, {int? nowUs}) {
    final now = nowUs ?? debugGridNowUs();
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
    final now = debugGridNowUs();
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
    final now = debugGridNowUs();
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

  /// Live custom-loop completers by URL (animated WebP, playing GIFs,
  /// frozen stills). Engine-routable bytes never enter: they resolve through
  /// the stock provider at call sites, so this map doesn't decide lifetime
  /// for the hot path. Entries leave on dispose (zero listeners).
  static final Map<String, _EmoteImageCompleter> _liveByUrl = {};

  /// Live completer count, for the growth probe.
  static int get liveCount => _liveByUrl.length;

  /// One shared stall check for live completers: a stream can stop emitting
  /// without an error. Armed only while something plays, so a long session
  /// pays one low-frequency timer, never one per emote.
  static Timer? _stallWatchdog;

  /// No emitted frame for this long while playing counts as stalled.
  static const Duration _stallAfter = Duration(seconds: 4);

  /// A load slower than this is logged with its fetch and decode split.
  static const int slowLoadMs = 2000;

  /// How often the shared stall check runs.
  static const Duration _stallCheck = Duration(seconds: 2);

  /// Monotonic clock for stall accounting. Time spent backgrounded is
  /// subtracted, so a pause never reads as a stalled emote.
  static final Stopwatch _stallWatch = Stopwatch()..start();
  static int _stallPausedUs = 0;
  static int? _stallPausedAtUs;

  /// Raw clock reader, replaceable in tests.
  @visibleForTesting
  static int Function() debugNowUs = () => _stallWatch.elapsedMicroseconds;

  static int get _activeUs {
    final now = debugNowUs();
    final at = _stallPausedAtUs;
    return (at ?? now) - _stallPausedUs;
  }

  /// Stall clock value with background time removed, for tests.
  @visibleForTesting
  static int get debugActiveUs => _activeUs;

  /// Stops the stall clock; call when the app backgrounds.
  static void pauseStallClock() {
    _stallPausedAtUs ??= debugNowUs();
  }

  /// Restarts the stall clock, excluding the paused gap.
  static void resumeStallClock() {
    final at = _stallPausedAtUs;
    if (at == null) return;
    _stallPausedUs += debugNowUs() - at;
    _stallPausedAtUs = null;
  }

  /// Restores the real clock, for tests.
  @visibleForTesting
  static void debugResetStallClock() {
    debugNowUs = () => _stallWatch.elapsedMicroseconds;
    _stallPausedUs = 0;
    _stallPausedAtUs = null;
  }

  /// Wall clock reader for the stream schedule grid, replaceable in tests.
  /// Production reads the real clock. Tests point it at the fake clock so
  /// pumped time and grid time stay in step: firing ticks early banks lead
  /// that pushes every later tick further into the future.
  @visibleForTesting
  static int Function() debugGridNowUs = () => DateTime.now().microsecondsSinceEpoch;

  /// Restores the real grid clock, for tests.
  @visibleForTesting
  static void debugResetGridClock() {
    debugGridNowUs = () => DateTime.now().microsecondsSinceEpoch;
  }

  /// Arms or stops [EmoteUrlProvider._stallWatchdog] for the current listeners.
  static void _syncStallWatchdog() {
    final watch = _liveByUrl.values.any((c) => !c._disposed && c._visible && c._wantsFrames);
    if (!watch) {
      _stallWatchdog?.cancel();
      _stallWatchdog = null;
      return;
    }
    _stallWatchdog ??= Timer.periodic(_stallCheck, (_) => _checkStalls());
  }

  static void _checkStalls() {
    // Nothing renders while backgrounded; a parked stream is not stalled.
    if (!SchedulerBinding.instance.framesEnabled) return;
    _checkStallsAt(_activeUs);
  }

  /// Stall check at [nowUs], split out so a test can drive the clock.
  static void _checkStallsAt(int nowUs) {
    for (final completer in List.of(_liveByUrl.values)) {
      if (completer._disposed || !completer._visible || !completer._wantsFrames) continue;
      completer._noteStall(nowUs);
    }
    _notePool(nowUs);
  }

  /// Runs the stall check at [nowUs], for tests.
  @visibleForTesting
  static void debugCheckStalls(int nowUs) => _checkStallsAt(nowUs);

  /// A pool that stays full with waiters queued is the wedge that freezes every
  /// emote. Log it once, and once when it drains, so the app log names the
  /// cause even when a stuck emote never emitted a frame to stall on.
  static const Duration _poolStuckAfter = Duration(seconds: 4);
  static int _poolStuckSinceUs = 0;
  static bool _poolLogged = false;

  /// Last pool diagnostic line, for tests.
  @visibleForTesting
  static String? debugPoolLog;

  /// Last never-emitted diagnostic line, for tests.
  @visibleForTesting
  static String? debugNoFrameLog;

  /// Last slow-load diagnostic line, for tests.
  @visibleForTesting
  static String? debugSlowLoadLog;

  static void _notePool(int nowUs) {
    final inflight = _EmoteImageCompleter._inFlightDecodes;
    final waiters = _EmoteImageCompleter._slotWaiters;
    final full = inflight >= _EmoteImageCompleter._maxConcurrentDecodes && waiters.isNotEmpty;
    if (!full) {
      if (_poolLogged) {
        debugPoolLog =
            '[emote] pool ok after=${(nowUs - _poolStuckSinceUs) ~/ 1000}ms '
            'inflight=$inflight waiters=${waiters.length}';
        logDebug(debugPoolLog!);
      }
      _poolLogged = false;
      _poolStuckSinceUs = 0;
      return;
    }
    if (_poolStuckSinceUs == 0) {
      _poolStuckSinceUs = nowUs;
      return;
    }
    if (_poolLogged || nowUs - _poolStuckSinceUs < _poolStuckAfter.inMicroseconds) return;
    _poolLogged = true;
    var oldestUs = 0;
    for (final c in waiters) {
      if (c._awaitingSinceUs == 0) continue;
      if (oldestUs == 0 || c._awaitingSinceUs < oldestUs) oldestUs = c._awaitingSinceUs;
    }
    debugPoolLog =
        '[emote] pool stuck inflight=$inflight '
        'waiters=${waiters.length} '
        'oldest=${oldestUs == 0 ? 0 : (nowUs - oldestUs) ~/ 1000}ms '
        'holders=${_holderIds()}';
    logDebug(debugPoolLog!);
  }

  /// Ids of completers holding a decode slot, so a leaked slot names its codec.
  static String _holderIds() {
    final ids = [
      for (final c in _liveByUrl.values)
        if (!c._disposed && c._holdsDecodeSlot) c._id,
    ];
    return ids.isEmpty ? 'none' : ids.join(',');
  }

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
  /// cycle exceeds this streams instead.
  static int maxCapturedFrames = 2048;

  static int _capturedFrameTotal() {
    var total = 0;
    for (final url in _capturedOrder.keys) {
      final live = _liveByUrl[url];
      if (live == null || live._disposed) continue;
      total += live._frames?.frames.length ?? live._capturedCount;
    }
    return total;
  }

  /// Frames held by captured cycles at authored size: completed cycles plus
  /// any partial cycle still filling. CPU bytes only, so a GPU texture per
  /// frame sits on top. Parked completers count, so this reads the whole
  /// retained footprint, not just the visible band.
  static ({int frames, int bytes}) get retainedFrames {
    var frames = 0;
    var bytes = 0;
    for (final live in _liveByUrl.values) {
      if (live._disposed) continue;
      final data = live._frames;
      if (data != null) {
        for (final frame in data.frames) {
          frames++;
          bytes += frame.width * frame.height * 4;
        }
        continue;
      }
      for (final frame in live._captured) {
        if (frame == null) continue;
        frames++;
        bytes += frame.width * frame.height * 4;
      }
    }
    return (frames: frames, bytes: bytes);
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
  static ({int framesBytes, int capturedBytes}) debugRetainedBytes(String url) {
    final live = _liveByUrl[url];
    if (live == null || live._disposed) return (framesBytes: 0, capturedBytes: 0);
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
    return (framesBytes: framesBytes, capturedBytes: capturedBytes);
  }

  /// Streaming loop position for [url], for wedge diagnosis in the bench.
  @visibleForTesting
  static ({int emitted, int expected, bool decoding, bool hasCodec})? debugStreamState(String url) {
    final live = _liveByUrl[url];
    if (live == null || live._disposed) return null;
    return (
      emitted: live._streamEmitted,
      expected: live._expectedFrameCount,
      decoding: live._streamDecoding,
      hasCodec: live._codec != null,
    );
  }

  /// In-flight decode and waiter counts, for wedge diagnosis in the bench.
  @visibleForTesting
  static (int, int) get debugDecodeSlots =>
      (_EmoteImageCompleter._inFlightDecodes, _EmoteImageCompleter._slotWaiters.length);

  /// Urls with a decode currently in flight, for wedge diagnosis.
  @visibleForTesting
  static List<String> get debugDecodingUrls => [
    for (final e in _liveByUrl.entries)
      if (!e.value._disposed && e.value._streamDecoding) e.key,
  ];

  /// Forces the codec reopen path on [url], for wedge tests.
  @visibleForTesting
  static void debugReopen(String url) => _liveByUrl[url]?._reopenCodec();

  @override
  bool operator ==(Object other) => other is EmoteUrlProvider && other.url == url && other.exactTiming == exactTiming;

  @override
  int get hashCode => Object.hash(url, exactTiming);

  @override
  String toString() => 'EmoteUrlProvider($url)';
}

/// Streams emote frames to listeners (one completer per URL, shared via
/// ImageCache). Custom loop only: animated WebP, playing GIFs, frozen GIFs
/// (still), and stray statics (still). Animated WebP streams from the engine
/// codec; a failed or stalled frame retries, then reopens the codec once
/// instead of falling back to a pure-Dart compositor. Engine-routable bytes
/// (Twitch PNG/GIF, static WebP) resolve through the stock provider at call
/// sites and never reach this completer; if they do (probe alts, tests), they
/// render as a single static frame with no loop, no wrapper, no completer.
class _EmoteImageCompleter extends ImageStreamCompleter {
  _EmoteImageCompleter({
    required this.url,
    required this.images,
    required this._engineDecode,
    this.exactTiming = false,
  }) {
    EmoteUrlProvider.debugCompleterBuilds++;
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

  int _streamEmitted = 0;
  bool _hasStreamFrame = false;
  bool _streamDecoding = false;

  /// Fires only to request the next app frame; never emits frames itself.
  Timer? _frameTimer;
  int? _frameCallbackId;
  bool _disposed = false;

  /// Attached listeners, for the stall report only.
  int _listenerCount = 0;

  /// Wall time of the last emitted frame, and whether its stall was logged.
  int _lastEmitUs = 0;
  bool _stallLogged = false;

  /// When this attach started waiting for its first frame, for the noframe log.
  int _firstFrameSinceUs = 0;

  /// Codec reopens for this attach; a stuck engine gets one fresh codec.
  int _restarts = 0;

  /// When the current load started, for the slow-load line.
  int _loadStartUs = 0;
  int _fetchDoneUs = 0;
  bool _slowFetchLogged = false;

  /// Short URL id so logs stay one line and never dump the full URL.
  String get _id => url.hashCode.toRadixString(16);

  /// Host and emote id from [url], enough to identify a slow load without
  /// dumping the whole URL.
  static final _numericId = RegExp(r'^\d+$');
  static final _hexId = RegExp(r'^[0-9a-f]{24}$', caseSensitive: false);

  String get _where {
    final uri = Uri.tryParse(url);
    if (uri == null) return url;
    for (final segment in uri.pathSegments.reversed) {
      if (_numericId.hasMatch(segment) || _hexId.hasMatch(segment)) return '${uri.host}/$segment';
    }
    return uri.host;
  }

  /// Whether this completer is expected to advance frames right now. A
  /// single-frame still is never stalled.
  bool get _wantsFrames => _animating && (_codec != null || (_frames?.isAnimated ?? false));

  /// Records an emitted frame, logging recovery from a logged stall once.
  void _noteEmit() {
    final nowUs = EmoteUrlProvider._activeUs;
    if (_stallLogged) {
      _stallLogged = false;
      logDebug('[emote] recovered #$_id after=${_lastEmitUs == 0 ? 0 : (nowUs - _lastEmitUs) ~/ 1000}ms');
    }
    _lastEmitUs = nowUs;
    _firstFrameSinceUs = 0;
    // A healthy frame restores the reopen budget; only a reopen that never
    // emits should stay exhausted.
    _restarts = 0;
    _noteLoad(nowUs);
  }

  /// Logs one load over [EmoteUrlProvider.slowLoadMs], with the fetch and
  /// decode split so a slow network and a slow decode are told apart. Runs
  /// once per load, on the first emitted frame.
  void _noteLoad(int nowUs) {
    final start = _loadStartUs;
    if (start == 0) return;
    _loadStartUs = 0;
    final totalMs = (nowUs - start) ~/ 1000;
    if (totalMs < EmoteUrlProvider.slowLoadMs) return;
    final fetchMs = _fetchDoneUs == 0 ? 0 : (_fetchDoneUs - start) ~/ 1000;
    final decodeMs = _fetchDoneUs == 0 ? 0 : (nowUs - _fetchDoneUs) ~/ 1000;
    final line = '[emote] slow load #$_id ${totalMs}ms fetch=$fetchMs decode=$decodeMs url=$_where';
    EmoteUrlProvider.debugSlowLoadLog = line;
    logDebug(line);
  }

  /// Logs a silent stall once, then nudges playback back to life once.
  void _noteStall(int nowUs) {
    if (_stallLogged) return;
    if (_lastEmitUs == 0) {
      _noteNoFrame(nowUs);
      return;
    }
    final sinceMs = (nowUs - _lastEmitUs) ~/ 1000;
    if (sinceMs < EmoteUrlProvider._stallAfter.inMilliseconds) return;
    _stallLogged = true;
    logDebug(
      '[emote] stall #$_id ${sinceMs}ms ${_state()} '
      'format=${_isAnimatedGif ? 'gif' : 'webp'}',
    );
    _recoverStall();
  }

  /// Logs an emote that never produced a first frame, which [_noteStall]
  /// otherwise skips. An emote loading behind a full decode pool leaves this
  /// line and nothing else.
  void _noteNoFrame(int nowUs) {
    if (_firstFrameSinceUs == 0) return;
    final sinceMs = (nowUs - _firstFrameSinceUs) ~/ 1000;
    if (sinceMs < EmoteUrlProvider._stallAfter.inMilliseconds) return;
    _stallLogged = true;
    EmoteUrlProvider.debugNoFrameLog =
        '[emote] noframe #$_id ${sinceMs}ms ${_state()} '
        'format=${_isAnimatedGif ? 'gif' : 'webp'}';
    logDebug(EmoteUrlProvider.debugNoFrameLog!);
  }

  String _state() =>
      'decoding=$_streamDecoding codec=${_codec != null} '
      'frames=${_frames?.frames.length} playing=$_isPlaying '
      'timer=${_frameTimer?.isActive ?? false} callback=${_frameCallbackId != null} '
      'awaiting=$_awaitingSlot inflight=$_inFlightDecodes waiters=${_slotWaiters.length} '
      'hasFrame=$_hasStreamFrame listeners=$_listenerCount '
      'retries=$_streamRetries restarts=$_restarts';

  /// Last resort for a silent stall: re-anchor array playback, or reopen a
  /// streaming codec whose decode never returned. Bounded to once per attach.
  void _recoverStall() {
    if (_restarts >= 1 || _disposed || !hasListeners) return;
    if (_frames != null) {
      _restarts++;
      logDebug('[emote] reanchor #$_id');
      _stopPlayback();
      _startPlayback();
      return;
    }
    if (_codec == null) return;
    _restarts++;
    logDebug('[emote] reopen #$_id');
    _reopenCodec();
  }

  /// Drops the codec and starts decoding again from the cached bytes.
  void _reopenCodec() {
    final codec = _codec;
    _codec = null;
    codec?.dispose();
    _cancelStreamDecode();
    // The abandoned decode may never return now that its watchdog is gone.
    // Hand its shared slot back or three of them stall every waiting emote.
    if (_holdsDecodeSlot) {
      _holdsDecodeSlot = false;
      _inFlightDecodes--;
      scheduleMicrotask(_wakeSlotWaiter);
    }
    _streamDecoding = false;
    _streamRetries = 0;
    _streamDueUs = -1;
    _streamEmitted = 0;
    _hasStreamFrame = false;
    _expectedFrameCount = 0;
    _dropCaptured();
    _stopPlayback();
    unawaited(_reopenStream());
  }

  void _dropCaptured() {
    for (final frame in _captured) {
      frame?.dispose();
    }
    _captured = [];
    _capturedDurations = [];
    _capturedCount = 0;
  }

  Future<void> _reopenStream() async {
    try {
      final bytes = await _fetchBytes();
      if (_disposed || _codec != null) return;
      // Open even with no listeners, so a later attach resumes this completer.
      await _startStreaming(bytes);
      EmoteUrlProvider.loadBackoff.forget(url);
    } on Object catch (error, stack) {
      if (_disposed) return;
      _reportQuietly(error, stack);
      logDebug('[emote] reopen failed #$_id ${_brief(error)}');
      _stopPlayback();
      // Let the next mount build a fresh completer instead of this dead one.
      if (EmoteUrlProvider._liveByUrl[url] == this) EmoteUrlProvider._liveByUrl.remove(url);
      PaintingBinding.instance.imageCache.evict(EmoteUrlProvider(url, images: images, exactTiming: exactTiming));
    }
  }

  static String _brief(Object error) {
    final text = '$error'.split('\n').first;
    return text.length <= 80 ? text : '${text.substring(0, 80)}...';
  }

  /// Guards one engine frame decode; cancelled on dispose so a stalled
  /// engine never holds a live deadline past the completer.
  Timer? _streamTimeoutHandle;

  /// Ideal wall time (microseconds, wall clock) the next streamed frame is
  /// due. Each window extends the previous due instead of the emit time, so
  /// timer, vsync, and decode overhead never compounds into slow playback.
  /// Negative means unanchored: the next emission starts a fresh grid.
  int _streamDueUs = -1;

  /// Wall time of the last paint decode, for the provider-owned paint cap.
  /// Negative means unanchored: the next tick decodes at once.
  int _lastPaintDecodeUs = -1;

  /// Cycle position at last tick. Kept across pause/resume.
  Duration _cyclePosition = Duration.zero;

  /// True for animated GIFs (format flag).
  bool _isAnimatedGif = false;

  /// Last advanced timestamp. Null after stop (re-anchor on resume). Set during freeze (gap applied in one step).
  Duration? _shownTimestamp;

  /// Bytes for [url]: the test override when set, else the owning image box.
  Future<Uint8List> _fetchBytes() {
    final override = EmoteUrlProvider.debugFetchOverride;
    if (override != null) return override(url);
    return images.bytes(url);
  }

  Future<void> _load() async {
    var fetched = false;
    _loadStartUs = EmoteUrlProvider._activeUs;
    try {
      if (EmoteUrlProvider.loadBackoff.isBlocked(url)) {
        // Deferred so the error reaches listeners attached after construction.
        await Future<void>.value();
        throw const _BackedOff();
      }
      final bytes = await _fetchBytes();
      fetched = true;
      _fetchDoneUs = EmoteUrlProvider._activeUs;
      final fetchMs = (_fetchDoneUs - _loadStartUs) ~/ 1000;
      if (fetchMs >= EmoteUrlProvider.slowLoadMs && !_slowFetchLogged) {
        _slowFetchLogged = true;
        final line = '[emote] slow fetch #$_id ${fetchMs}ms url=$_where';
        EmoteUrlProvider.debugSlowLoadLog = line;
        logDebug(line);
      }
      if (_disposed) return;
      final format = sniffEmoteFormat(bytes);
      _isAnimatedGif = format == EmoteFormat.gif;
      final animated = format == EmoteFormat.gif || (format == EmoteFormat.webp && webpIsAnimated(bytes));
      if (animated) {
        // Animated GIF and WebP stream from the engine on its own durations.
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
      // Evict on error: ImageCache keeps stale errors forever otherwise, and
      // the next mount would reuse this failed completer instead of refetching.
      PaintingBinding.instance.imageCache.evict(EmoteUrlProvider(url, images: images, exactTiming: exactTiming));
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

  /// Opens a codec and streams its frames one at a time on engine durations.
  Future<void> _startStreaming(Uint8List bytes) async {
    final ui.Codec codec;
    try {
      codec = await _withDecodeTimeout(EmoteUrlProvider._openCodec(bytes));
    } on Object {
      if (_disposed) return;
      rethrow;
    }
    if (_disposed) {
      codec.dispose();
      return;
    }
    _codec = codec;
    if (codec.frameCount > 0) _expectedFrameCount = codec.frameCount;
    if (hasListeners) _startPlayback();
  }

  /// Notifies error listeners only. Silent details never dump through
  /// FlutterError.onError; late listeners still receive [_currentError].
  void _reportQuietly(Object error, StackTrace? stack) {
    reportError(exception: error, stack: stack, silent: true);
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
    _noteEmit();
    return true;
  }

  /// Retains a clone of a decoded frame while streaming, so a completed cycle
  /// replays from memory instead of re-decoding. Chat-surfaced urls only. The
  /// clone is a refcount share, not a pixel copy.
  void _captureFrame(int index, ui.Image image, Duration duration) {
    if (_frames != null) return;
    if (!EmoteUrlProvider._isChatUrl(url)) return;
    // Cycles past the cap stream instead of capturing. The budget now covers
    // the large animated emotes that used to stream forever.
    final cut = EmoteUrlProvider.maxCapturedFrames;
    if (_expectedFrameCount > cut) return;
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
    var expected = _expectedFrameCount;
    if (expected <= 0) {
      // The engine had not parsed its frame count when the stream opened;
      // learn it from the open codec instead of never completing. Lazy
      // fallback already sets it from the ANMF count, so this only fires
      // for the undecided engine path.
      expected = _codec?.frameCount ?? 0;
      if (expected <= 0) return false;
      _expectedFrameCount = expected;
    }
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
    // The stale-frame branch hands off mid-pass with a decode still in flight.
    // Leaving the flag set makes [_scheduleAppFrame] read as playing and skip
    // the first array frame, so the emote freezes on its last streamed frame.
    _streamDecoding = false;
    _scheduleAppFrame();
    JankLog.note('emote captured');
    return true;
  }

  /// Drops the captured cycle and resumes streaming from the open codec, so
  /// an LRU trim frees decoded frames without making [url] cold. Returns
  /// false when there is no stream to fall back to.
  bool _dropCapture() {
    if (_codec == null) return false;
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
    _expectedFrameCount = _codec?.frameCount ?? 0;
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
    _noteEmit();
  }

  /// Starts the playback loop. App frames drive emission; timer requests next frame.
  void _startPlayback() {
    if (_disposed || !hasListeners) return;
    EmoteUrlProvider._syncStallWatchdog();
    if (_lastEmitUs == 0 && _firstFrameSinceUs == 0) {
      _firstFrameSinceUs = EmoteUrlProvider._activeUs;
    }
    if (_isPlaying) return;
    // A fresh attach or resend gets its retries back.
    _streamRetries = 0;
    if (_frames == null && _codec != null) {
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
    if (!_isAnimatedGif && _codec == null) return;
    if (_frames == null && _codec == null) return;
    if (!hasListeners) return;
    if (!_animating) {
      if (_isPlaying) {
        _stopPlayback();
      }
    } else if (!_isPlaying) {
      _startPlayback();
    }
  }

  void _stopPlayback() {
    _frameTimer?.cancel();
    _frameTimer = null;
    // A thaw or re-attach decodes at once instead of waiting out an old cap.
    _lastPaintDecodeUs = -1;
    if (_awaitingSlot) {
      _awaitingSlot = false;
      _awaitingSinceUs = 0;
      _slotWaiters.remove(this);
    }
    final id = _frameCallbackId;
    if (id != null) {
      SchedulerBinding.instance.cancelFrameCallbackWithId(id);
      _frameCallbackId = null;
    }
    _shownTimestamp = null;
    // Invalidate the stream grid so resume re-anchors instead of repaying
    // paused time as immediate back-to-back ticks.
    _streamDueUs = -1;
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
    if (frames == null || frames.frames.isEmpty) {
      return;
    }
    final totalUs = frames.totalDuration.inMicroseconds;
    if (totalUs <= 0) {
      return;
    }

    final shown = _shownTimestamp;
    var posUs = _cyclePosition.inMicroseconds;
    if (shown != null) {
      // Apply full elapsed gap in one step (handles VM freeze jumps).
      posUs = (posUs + (timeStamp - shown).inMicroseconds) % totalUs;
      _cyclePosition = Duration(microseconds: posUs);
      final index = _frameForOffset(frames, posUs);
      if (index != _frameIndex && !_emitFrame(index)) {
        return;
      }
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
    if (_frames != null || _codec == null) return;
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
    if (codec == null) return;
    _streamDecoding = true;
    var skipped = 0;
    while (true) {
      final ui.FrameInfo frame;
      try {
        frame = await _nextStreamFrame(codec);
      } on Object catch (error, stack) {
        _handleStreamFailure(error, stack);
        return;
      }
      // A dropped frame still advanced the codec, so it still counts: the
      // count picks each frame's ANMF duration and capture slot, and a skipped
      // count pairs every later frame with its neighbour's duration.
      if (_disposed || _codec != codec || !hasListeners) {
        frame.image.dispose();
        // A frame from a replaced codec must not clear the new codec's flag.
        if (_codec == codec) {
          _streamEmitted++;
          _streamDecoding = false;
        }
        return;
      }
      try {
        if (!_animating && _hasStreamFrame) {
          // Toggled off mid-decode with a frame showing: drop and hold.
          frame.image.dispose();
          _streamEmitted++;
          _streamDecoding = false;
          return;
        }
        final duration = frame.duration;
        final index = codec.frameCount > 0 ? _streamEmitted % codec.frameCount : _streamEmitted;
        // A single frame has no loop to capture; the emitted frame is enough.
        if (codec.frameCount > 1) _captureFrame(index, frame.image, duration);
        // Drop frames whose window already elapsed so playback tracks the wall
        // clock instead of the decode rate. Bounded to one cycle per tick so a
        // background gap cannot burst-decode the whole animation.
        final nowUs = EmoteUrlProvider.debugGridNowUs();
        final windowUs = _safeStreamDuration(duration).inMicroseconds;
        final stale =
            !exactTiming &&
            _hasStreamFrame &&
            _streamDueUs >= 0 &&
            nowUs >= _streamDueUs + windowUs &&
            skipped < codec.frameCount;
        if (stale) {
          _streamDueUs += windowUs;
          _streamEmitted++;
          skipped++;
          frame.image.dispose();
          // A behind stream still fills capture slots above; complete as soon
          // as they do instead of waiting for an on-time frame that may never
          // come while decodes lag playback.
          if (_completeCaptureIfReady()) return;
          continue;
        }
        _frameIndex = index;
        if (!_hasStreamFrame) JankLog.note('emote stream');
        _hasStreamFrame = true;
        _emitDecoded(frame.image.clone());
        frame.image.dispose();
        _streamEmitted++;
        _streamDecoding = false;
        _streamRetries = 0;
        // A single-frame codec emits once, like the materialized static path.
        if (codec.frameCount <= 1) {
          _codec = null;
          codec.dispose();
          return;
        }
        if (_completeCaptureIfReady()) return;
        _scheduleNextStreamTick(duration);
        return;
      } on Object catch (error, stack) {
        _failStream(error, stack);
        return;
      }
    }
  }

  /// Ends a streaming pass that threw mid-frame. Resets the decoding flag,
  /// retries a bounded number of frames, then reopens the codec once before
  /// giving up. Logged once per failure, never per frame.
  void _failStream(Object error, StackTrace? stack) => _handleStreamFailure(error, stack);

  void _handleStreamFailure(Object error, StackTrace? stack) {
    _streamDecoding = false;
    if (_disposed || !hasListeners) return;
    _reportQuietly(error, stack);
    final kind = error is TimeoutException ? 'timeout' : 'error';
    final detail = 'emitted=$_streamEmitted/$_expectedFrameCount ${_brief(error)}';
    if (_retryStream()) {
      logDebug('[emote] frame $kind #$_id retry=$_streamRetries/$_maxStreamRetries $detail');
      return;
    }
    if (_restarts < 1) {
      _restarts++;
      logDebug('[emote] frame $kind #$_id reopen after=$_streamRetries retries $detail');
      _reopenCodec();
      return;
    }
    logDebug('[emote] frame $kind #$_id stop restarts=$_restarts $detail');
    _stopPlayback();
  }

  /// Consecutive failed frames for this open codec, reset by a good frame.
  int _streamRetries = 0;

  static const _maxStreamRetries = 3;

  /// Retry delay after a failed or stalled frame. The engine advances its
  /// frame index even when a decode fails, so the next attempt usually lands.
  static const _streamRetryDelay = Duration(milliseconds: 250);

  /// Reschedules one bounded retry after an engine failure. A stall or a
  /// frame the engine rejects freezes the last frame otherwise. Gives up
  /// after a few tries so a dead codec does not decode forever.
  bool _retryStream() {
    if (_streamRetries >= _maxStreamRetries) return false;
    _streamRetries++;
    _frameTimer?.cancel();
    _frameTimer = EmoteUrlProvider.runOnTick(_streamRetryDelay.inMicroseconds, _onStreamTick);
    return true;
  }

  /// Schedules the next streamed frame on the ideal grid: the window extends
  /// the previous due time, not the emit time, so per-tick overhead shifts
  /// individual frames but never slows the average rate. A negative wait
  /// fires immediately; the grid still advances by full windows.
  void _scheduleNextStreamTick(Duration window) {
    // Animations off: hold the already-emitted frame and schedule nothing.
    // Resume re-anchors from _stopPlayback's invalidation.
    if (!_animating) {
      return;
    }
    final windowUs = _safeStreamDuration(window).inMicroseconds;
    final nowUs = EmoteUrlProvider.debugGridNowUs();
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
    var waitUs = _streamDueUs - EmoteUrlProvider.debugGridNowUs();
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
    // Paint decodes are capped here, before any decode work, so the texture
    // cap below stays a safety net. The cycle's last frame always goes
    // through, or capture completion waits another whole cycle.
    if (exactTiming) {
      final capUs = EmoteUrlProvider.paintFrameRate > 0 ? 1000000 ~/ EmoteUrlProvider.paintFrameRate : 0;
      if (capUs > 0 && _lastPaintDecodeUs >= 0) {
        final codec = _codec;
        final expected = _expectedFrameCount > 0 ? _expectedFrameCount : (codec?.frameCount ?? 0);
        final nextIsLast = expected > 0 && codec != null && codec.frameCount > 0
            ? (_streamEmitted % codec.frameCount) == codec.frameCount - 1
            : false;
        if (!nextIsLast) {
          final elapsed = EmoteUrlProvider.debugGridNowUs() - _lastPaintDecodeUs;
          if (elapsed < capUs) {
            _frameTimer = EmoteUrlProvider.runOnTick(capUs - elapsed, _onStreamTick, align: false);
            return;
          }
        }
      }
    }
    // Cap concurrent decodes so bulk restarts stagger instead of stacking
    // decode cost into the same frame; each emote keeps its grid phase.
    if (_inFlightDecodes >= _maxConcurrentDecodes) {
      if (!_awaitingSlot) {
        _awaitingSlot = true;
        _awaitingSinceUs = EmoteUrlProvider._activeUs;
        _slotWaiters.add(this);
      }
      return;
    }
    if (exactTiming) _lastPaintDecodeUs = EmoteUrlProvider.debugGridNowUs();
    unawaited(_countedDecode());
  }

  /// Concurrent engine decodes in flight across all completers.
  static int _inFlightDecodes = 0;
  static const _maxConcurrentDecodes = 3;

  /// Completers whose tick came due while every decode slot was busy, woken
  /// in order as slots free up.
  static final Queue<_EmoteImageCompleter> _slotWaiters = Queue();
  bool _awaitingSlot = false;

  /// When this completer joined [_slotWaiters], for the pool diagnostic.
  int _awaitingSinceUs = 0;

  /// True while this completer holds one of the shared decode slots.
  bool _holdsDecodeSlot = false;

  Future<void> _countedDecode() async {
    _inFlightDecodes++;
    _holdsDecodeSlot = true;
    try {
      await _onStreamAppFrame(Duration.zero);
    } finally {
      if (_holdsDecodeSlot) {
        _holdsDecodeSlot = false;
        _inFlightDecodes--;
        _wakeSlotWaiter();
      }
    }
  }

  /// Wakes queued completers until the free slots are taken. A waker that
  /// skips its decode (paused, disposed) leaves the slot to the next one.
  static void _wakeSlotWaiter() {
    while (_slotWaiters.isNotEmpty && _inFlightDecodes < _maxConcurrentDecodes) {
      final next = _slotWaiters.removeFirst();
      if (!next._awaitingSlot) continue;
      next._awaitingSlot = false;
      next._awaitingSinceUs = 0;
      next._onStreamTick();
    }
  }

  /// Awaits an engine decode, failing after [_streamFrameTimeout]. Tracks a
  /// shared deadline handle so dispose can cancel it without leaving a timer
  /// behind that outlives the completer.
  Future<T> _withDecodeTimeout<T>(Future<T> future) {
    final completer = Completer<T>();
    var timedOut = false;
    final timer = DecodeDeadlines.run(_streamFrameTimeout, () {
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
    final first = !hasListeners;
    super.addListener(listener);
    _listenerCount++;
    if (_disposed || !hasListeners) return;
    if (first) {
      _restarts = 0;
      _firstFrameSinceUs = 0;
    }
    // Register only once a listener attaches: a completer created but never
    // rendered (seed lookup) must not be retained by the live map.
    EmoteUrlProvider._liveByUrl[url] = this;
    EmoteUrlProvider._syncStallWatchdog();
    if (_frames != null || _codec != null) {
      // Resume animated playback when a listener returns.
      _startPlayback();
    }
  }

  @override
  void removeListener(ImageStreamListener listener) {
    // Pause only when the last listener leaves. The decode watchdog keeps
    // running: a stalled decode must still time out and free its slot.
    super.removeListener(listener);
    if (_listenerCount > 0) _listenerCount--;
    if (hasListeners) return;
    _stopPlayback();
    EmoteUrlProvider._syncStallWatchdog();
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
    // An abandoned decode never returns (its watchdog is cancelled above), so
    // hand its shared slot back or three of them stall every emote's tick.
    if (_holdsDecodeSlot) {
      _holdsDecodeSlot = false;
      _inFlightDecodes--;
      scheduleMicrotask(_wakeSlotWaiter);
    }
    // A disposed completer must not stay queued for a decode slot.
    final codec = _codec;
    _codec = null;
    codec?.dispose();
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
    EmoteUrlProvider._syncStallWatchdog();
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
