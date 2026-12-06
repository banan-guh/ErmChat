import 'dart:async';

import 'package:flutter/foundation.dart';

import '../util/prefs.dart';
import '../util/settings.dart';
import 'pip_service.dart';

/// Per-channel Twitch stream player state (ports DankChat's StreamViewModel).
class StreamPlayerController extends ChangeNotifier {
  /// Platform PiP bridge, set by HomeScreen; null without a host.
  PipService? pipService;

  String? _currentChannel;
  bool _isAudioOnly = false;
  bool _isTheaterMode = false;
  bool _pipEnabled = false;
  bool _isInPip = false;

  /// Last observed play state (null until known); drives the PiP action icon.
  bool? _pipPlaying;
  bool? get pipPlaying => _pipPlaying;

  /// PiP window action tap (play/pause/audio) awaiting the view; single slot.
  String? _pendingPipAction;

  /// Side-by-side stream share; a drag lasts for the session.
  static const defaultSplitFraction = 0.6;
  double _splitFraction = defaultSplitFraction;

  /// Portrait player height multiple of 16:9; a drag lasts for the session.
  double _stackedScale = 1.0;
  int _generation = 0;

  String? get currentChannel => _currentChannel;
  bool get isActive => _currentChannel != null;
  bool get isAudioOnly => _isAudioOnly;
  bool get isTheaterMode => _isTheaterMode;
  bool get isInPip => _isInPip;
  double get splitFraction => _splitFraction;
  double get stackedScale => _stackedScale;
  int get generation => _generation;

  /// PiP eligibility: active video with PiP opted in; audio-only never enters.
  bool get canPip =>
      isActive && !isAudioOnly && _pipEnabled && pipService != null;

  String? _vodId;
  DateTime? _vodStart;
  Duration _vodAt = Duration.zero;

  /// Whether the player shows a past broadcast instead of the live channel.
  bool get isVod => _vodId != null;

  /// Archive time and channel of the VOD position for chat; null when no VOD plays.
  final vodPlayback = ValueNotifier<({String channel, DateTime time})?>(null);

  /// Whether the VOD channel's page shows live chat instead of the replay.
  final vodChatLive = ValueNotifier<bool>(false);

  bool replaysVod(String? channel) =>
      channel != null &&
      vodPlayback.value?.channel == channel &&
      !vodChatLive.value;

  String playerUrl(String channel) {
    final vod = _vodId;
    if (vod != null) {
      final t = _vodAt;
      return 'https://player.twitch.tv/?video=v$vod'
          '&time=${t.inHours}h${t.inMinutes.remainder(60)}m'
          '${t.inSeconds.remainder(60)}s'
          '&enableExtensions=false&muted=false&parent=twitch.tv';
    }
    final encoded = Uri.encodeComponent(channel);
    return 'https://player.twitch.tv/?channel=$encoded'
        '&enableExtensions=false&muted=false&parent=twitch.tv';
  }

  Future<void> loadPrefs() async {
    await Prefs.load();
    _pipEnabled = Settings.streamPipEnabled.value;
    notifyListeners();
  }

  /// Plays [vodId] of [channel] from [at]; [streamStart] is the archive-clock broadcast start.
  void watchVod(
    String channel,
    String vodId,
    DateTime streamStart, {
    Duration at = Duration.zero,
  }) {
    _vodId = vodId;
    _vodStart = streamStart;
    vodChatLive.value = false;
    _vodAt = at;
    _currentChannel = channel;
    _isAudioOnly = false;
    _isTheaterMode = false;
    _isInPip = false;
    onVodPosition(at);
    notifyListeners();
  }

  void onVodPosition(Duration position) {
    final start = _vodStart;
    final channel = _currentChannel;
    if (_vodId == null || start == null || channel == null) return;
    vodPlayback.value = (channel: channel, time: start.add(position));
  }

  void _clearVod() {
    _vodId = null;
    _vodStart = null;
    _vodAt = Duration.zero;
    vodPlayback.value = null;
    vodChatLive.value = false;
  }

  @override
  void dispose() {
    vodPlayback.dispose();
    vodChatLive.dispose();
    super.dispose();
  }

  void toggleStream(String channel) {
    if (_currentChannel == channel && !isVod) {
      closeStream();
      return;
    }
    _clearVod();
    _currentChannel = channel;
    _isAudioOnly = false;
    _isTheaterMode = false;
    _isInPip = false;
    notifyListeners();
  }

  void closeStream() {
    _clearVod();
    _currentChannel = null;
    _isAudioOnly = false;
    _isTheaterMode = false;
    _isInPip = false;
    notifyListeners();
  }

  void toggleAudioOnly() {
    _isAudioOnly = !_isAudioOnly;
    if (_isAudioOnly) _isTheaterMode = false;
    notifyListeners();
  }

  void toggleTheaterMode() {
    _isTheaterMode = !_isTheaterMode;
    notifyListeners();
  }

  void exitTheaterMode() {
    if (!_isTheaterMode) return;
    _isTheaterMode = false;
    notifyListeners();
  }

  void onRenderProcessGone() {
    _generation++;
    notifyListeners();
  }

  /// Rebuilds the player page, so it picks up a changed WebView session.
  void reload() {
    _generation++;
    notifyListeners();
  }

  void setPipEnabled(bool value) {
    _pipEnabled = value;
    notifyListeners();
  }

  /// Manual PiP entry; guards on [canPip] and the host reports via [setPipActive].
  Future<void> enterPip() async {
    if (!canPip) return;
    await pipService?.enterPip();
  }

  /// Host callback for OS PiP open/close; entering PiP exits theater mode.
  void setPipActive(bool value) {
    if (_isInPip == value) return;
    _isInPip = value;
    if (value) _isTheaterMode = false;
    notifyListeners();
  }

  void setPipPlaying(bool value) {
    if (_pipPlaying == value) return;
    _pipPlaying = value;
    notifyListeners();
  }

  void notifyPipAction(String action) {
    _pendingPipAction = action;
    notifyListeners();
  }

  /// Takes the queued action, if any. No notify: the consumer acts at once.
  String? takePipAction() {
    final action = _pendingPipAction;
    _pendingPipAction = null;
    return action;
  }

  /// Moves the split live during a drag without notifying; [setSplitFraction] commits.
  void dragSplitFraction(double value) =>
      _splitFraction = value.clamp(0.2, 0.8);

  void setSplitFraction(double value) {
    _splitFraction = value.clamp(0.2, 0.8);
    notifyListeners();
  }

  void dragStackedScale(double value) => _stackedScale = value.clamp(0.5, 1.0);

  void setStackedScale(double value) {
    _stackedScale = value.clamp(0.5, 1.0);
    notifyListeners();
  }
}

/// Whether closing the player clears the WebView HTTP cache: sessions past
/// [minSession] always do; shorter ones only after [clearInterval] without a clear.
bool shouldClearWebViewCache({
  required Duration openedFor,
  required Duration? sinceLastClear,
  Duration minSession = const Duration(minutes: 3),
  Duration clearInterval = const Duration(hours: 1),
}) {
  if (openedFor >= minSession) return true;
  return sinceLastClear == null || sinceLastClear >= clearInterval;
}
