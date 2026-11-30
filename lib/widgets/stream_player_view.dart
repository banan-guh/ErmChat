import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import '../services/stream_player_controller.dart';
import '../util/log.dart';
import '../util/prefs.dart';
import '../l10n/l10n.dart';

const _blankUrl = 'about:blank';

const _allowedPrefixes = [
  _blankUrl,
  'https://id.twitch.tv/',
  'https://www.twitch.tv/passport-callback',
  'https://player.twitch.tv/',
];

class StreamPlayerView extends StatefulWidget {
  final StreamPlayerController controller;
  final String channel;
  final bool visible;

  /// Hides the overlay controls and tap catcher. Used by the PiP-only
  /// layout: the OS window is tiny and provides its own close.
  final bool showControls;

  const StreamPlayerView({
    super.key,
    required this.controller,
    required this.channel,
    this.visible = true,
    this.showControls = true,
  });

  static final _keys = Expando<GlobalKey>('streamPlayerKey');

  /// The player's identity across layout parents (stacked, split, theater,
  /// the PiP root overlay) and channel switches, so the one WebView moves
  /// instead of reloading.
  static GlobalKey keyFor(StreamPlayerController controller, String channel) =>
      _keys[controller] ??= GlobalKey();

  @override
  State<StreamPlayerView> createState() => _StreamPlayerViewState();
}

class _StreamPlayerViewState extends State<StreamPlayerView> {
  late final WebViewController _webController;
  late final DateTime _openedAt;
  bool _pageLoaded = false;
  String? _error;
  String? _lastUrl;
  int _lastGeneration = -1;
  Timer? _resumeTimer;
  Timer? _overlayTimer;
  bool _overlayVisible = false;

  @override
  void initState() {
    super.initState();
    _openedAt = DateTime.now();
    widget.controller.addListener(_consumePipAction);
    _webController =
        WebViewController.fromPlatformCreationParams(_creationParams())
          ..setJavaScriptMode(JavaScriptMode.unrestricted)
          ..setBackgroundColor(Colors.transparent)
          // The PiP window's play/pause button mirrors the video element.
          ..addJavaScriptChannel(
            'PlayState',
            onMessageReceived: (message) {
              switch (message.message) {
                case 'playing':
                  widget.controller.setPipPlaying(true);
                case 'pause':
                  widget.controller.setPipPlaying(false);
              }
            },
          )
          // A VOD's position in whole seconds, for the chat to follow.
          ..addJavaScriptChannel(
            'VodTime',
            onMessageReceived: (message) {
              final seconds = int.tryParse(message.message);
              if (seconds != null) {
                widget.controller.onVodPosition(Duration(seconds: seconds));
              }
            },
          )
          ..setNavigationDelegate(
            NavigationDelegate(
              onNavigationRequest: _onNavigationRequest,
              onPageFinished: (_) {
                if (mounted) {
                  setState(() => _pageLoaded = true);
                  _revealOverlay();
                  _hookPlayState();
                }
              },
              onWebResourceError: (error) {
                if (error.isForMainFrame != true) return;
                if (mounted) setState(() => _error = error.description);
              },
            ),
          );
    unawaited(_applyPlatformFlags().catchError((Object _) {}));
    _reload();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_consumePipAction);
    _resumeTimer?.cancel();
    _overlayTimer?.cancel();
    // The native WebView outlives this state until the controller is
    // collected, still holding the player page and its video buffers.
    unawaited(
      _webController
          .loadRequest(Uri.parse(_blankUrl))
          .catchError((Object _) {}),
    );
    // HLS segments have unique URLs that playback never reads back, so the
    // HTTP cache only grows. A closed player is safe to clear; a live one is
    // not, which a reparenting dispose can still be.
    if (!widget.controller.isActive) unawaited(_clearHttpCacheIfDue());
    super.dispose();
  }

  Future<void> _clearHttpCacheIfDue() async {
    try {
      final prefs = Prefs.loaded ?? await Prefs.load();
      final last = prefs.webViewCacheClearedAt;
      final now = DateTime.now();
      final sinceLast = last == null
          ? null
          : now.difference(DateTime.fromMillisecondsSinceEpoch(last));
      if (!shouldClearWebViewCache(
        openedFor: now.difference(_openedAt),
        sinceLastClear: sinceLast,
      )) {
        return;
      }
      await _webController.clearCache();
      await prefs.setWebViewCacheClearedAt(now.millisecondsSinceEpoch);
    } catch (e) {
      logDebug('[StreamPlayer] cache clear failed: $e');
    }
  }

  // PiP window action taps arrive via the controller (the WebView lives
  // here). Play/pause run straight against the video element; audio flips
  // the shared audio-only mode so the rest of the UI follows.
  void _consumePipAction() {
    final action = widget.controller.takePipAction();
    if (action == null || !mounted) return;
    switch (action) {
      case 'play':
        unawaited(
          _webController
              .runJavaScript("document.querySelector('video')?.play()")
              .catchError((Object _) {}),
        );
      case 'pause':
        unawaited(
          _webController
              .runJavaScript("document.querySelector('video')?.pause()")
              .catchError((Object _) {}),
        );
      case 'audio':
        widget.controller.toggleAudioOnly();
    }
  }

  PlatformWebViewControllerCreationParams _creationParams() {
    final platform = WebViewPlatform.instance;
    if (platform is WebKitWebViewPlatform) {
      return WebKitWebViewControllerCreationParams(
        allowsInlineMediaPlayback: true,
        mediaTypesRequiringUserAction: const {},
      );
    }
    return const PlatformWebViewControllerCreationParams();
  }

  Future<void> _applyPlatformFlags() async {
    final platform = _webController.platform;
    if (platform is AndroidWebViewController) {
      await platform.setMediaPlaybackRequiresUserGesture(false);
    }
  }

  void _revealOverlay() {
    _overlayTimer?.cancel();
    setState(() => _overlayVisible = true);
    _overlayTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _overlayVisible = false);
    });
  }

  void _reload() {
    _lastUrl = widget.controller.playerUrl(widget.channel);
    _lastGeneration = widget.controller.generation;
    logDebug(
      '[StreamPlayer] reload channel=${widget.channel} '
      'generation=$_lastGeneration',
    );
    setState(() {
      _pageLoaded = false;
      _error = null;
    });
    unawaited(_webController.loadRequest(Uri.parse(_lastUrl!)));
  }

  // Polls for the video element, then forwards its play state. Idempotent
  // per page load.
  void _hookPlayState() {
    unawaited(
      _webController
          .runJavaScript('''
{
  if (!window._ermPlayHook) {
    window._ermPlayHook = true;
    let tries = 0;
    const hook = setInterval(() => {
      const v = document.querySelector('video');
      if (v && !v._ermHooked) {
        v._ermHooked = true;
        clearInterval(hook);
        for (const e of ['playing', 'pause']) {
          v.addEventListener(e, () => PlayState.postMessage(e));
        }
        if (location.search.includes('video=')) {
          // The seekbar's label is the VOD position; currentTime ticks
          // smoothly but may count from where the player loaded. Each new
          // label resets the offset between them.
          let last = -1;
          let offset = 0;
          let label = '';
          v.addEventListener('timeupdate', () => {
            const el = document.querySelector(
              '[data-a-target="player-seekbar-current-time"]');
            const text = el ? el.textContent.trim() : '';
            if (text && text !== label) {
              label = text;
              const parts = text.split(':').map(Number);
              if (parts.length >= 2 && !parts.some(isNaN)) {
                const at = parts.reduce((a, b) => a * 60 + b, 0);
                const next = at - Math.floor(v.currentTime);
                if (Math.abs(next - offset) >= 2) offset = next;
              }
            }
            const s = Math.max(0, Math.floor(v.currentTime) + offset);
            if (s !== last) {
              last = s;
              VodTime.postMessage(String(s));
            }
          });
        }
      } else if (++tries > 40) {
        clearInterval(hook);
      }
    }, 500);
  }
}
''')
          .catchError((Object _) {}),
    );
  }

  @override
  void didUpdateWidget(StreamPlayerView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller != oldWidget.controller) {
      oldWidget.controller.removeListener(_consumePipAction);
      widget.controller.addListener(_consumePipAction);
    }
    final url = widget.controller.playerUrl(widget.channel);
    if (widget.channel != oldWidget.channel ||
        url != _lastUrl ||
        widget.controller.generation != _lastGeneration) {
      _reload();
    }
    // Resuming a hidden player: the web player pauses on detach.
    if (widget.visible && !oldWidget.visible && _pageLoaded) {
      _resumeTimer?.cancel();
      _resumeTimer = Timer(const Duration(milliseconds: 100), () {
        if (!mounted) return;
        unawaited(
          _webController
              .runJavaScript("document.querySelector('video')?.play()")
              .catchError((Object _) {}),
        );
      });
    }
  }

  Future<NavigationDecision> _onNavigationRequest(
    NavigationRequest request,
  ) async {
    // WebKit also asks for subframes (the player's ad and tracking iframes);
    // punting those to the browser opens Safari on every stream load.
    if (!request.isMainFrame || _allowedPrefixes.any(request.url.startsWith)) {
      return NavigationDecision.navigate;
    }
    final uri = Uri.tryParse(request.url);
    if (uri != null) {
      unawaited(
        launchUrl(
          uri,
          mode: LaunchMode.externalApplication,
        ).catchError((Object _) => false),
      );
    }
    return NavigationDecision.prevent;
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        SizedBox.expand(child: WebViewWidget(controller: _webController)),
        if (_error != null) _buildErrorOverlay(),
        if (widget.showControls &&
            _pageLoaded &&
            _error == null &&
            _overlayVisible)
          _buildOverlay(),
        if (widget.showControls &&
            _pageLoaded &&
            _error == null &&
            !_overlayVisible)
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: _revealOverlay,
              child: const SizedBox.expand(),
            ),
          ),
      ],
    );
  }

  Widget _buildErrorOverlay() {
    return Positioned.fill(
      child: ColoredBox(
        color: Theme.of(context).colorScheme.surfaceContainer,
        child: Center(
          child: TextButton.icon(
            icon: const Icon(Icons.refresh),
            label: Text(context.l10n.reloadStream),
            onPressed: () {
              widget.controller.onRenderProcessGone();
              _reload();
            },
          ),
        ),
      ),
    );
  }

  Widget _buildOverlay() {
    final controller = widget.controller;
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    return Positioned(
      top: 0,
      right: 0,
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _overlayButton(
              icon: controller.isAudioOnly ? Icons.videocam : Icons.headphones,
              tooltip: controller.isAudioOnly
                  ? context.l10n.showVideo
                  : context.l10n.audioOnly,
              onPressed: controller.toggleAudioOnly,
            ),
            const SizedBox(width: 6),
            if (Platform.isAndroid && controller.canPip)
              _overlayButton(
                icon: Icons.picture_in_picture,
                tooltip: context.l10n.settingPip,
                onPressed: () {
                  FocusScope.of(context).unfocus();
                  unawaited(controller.enterPip());
                },
              ),
            if (Platform.isAndroid && controller.canPip)
              const SizedBox(width: 6),
            if (landscape)
              _overlayButton(
                icon: controller.isTheaterMode
                    ? Icons.fullscreen_exit
                    : Icons.fullscreen,
                tooltip: controller.isTheaterMode
                    ? context.l10n.exitTheater
                    : context.l10n.theaterMode,
                onPressed: controller.toggleTheaterMode,
              ),
            if (landscape) const SizedBox(width: 6),
            _overlayButton(
              icon: Icons.close,
              tooltip: context.l10n.closeStream,
              onPressed: controller.closeStream,
            ),
          ],
        ),
      ),
    );
  }

  Widget _overlayButton({
    required IconData icon,
    required String tooltip,
    required VoidCallback onPressed,
  }) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(
          context,
        ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.75),
        shape: BoxShape.circle,
      ),
      child: IconButton(
        icon: Icon(icon, size: 20),
        tooltip: tooltip,
        onPressed: onPressed,
        style: IconButton.styleFrom(
          minimumSize: const Size(34, 34),
          padding: EdgeInsets.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ),
    );
  }
}

class StreamAudioBar extends StatelessWidget {
  final StreamPlayerController controller;
  final String channel;

  const StreamAudioBar({
    super.key,
    required this.controller,
    required this.channel,
  });

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Row(
          children: [
            const Icon(Icons.headphones, size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                context.l10n.audioChannel(channel),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            IconButton(
              icon: const Icon(Icons.videocam, size: 20),
              tooltip: context.l10n.showVideo,
              onPressed: controller.toggleAudioOnly,
            ),
            IconButton(
              icon: const Icon(Icons.close, size: 20),
              tooltip: context.l10n.closeStream,
              onPressed: controller.closeStream,
            ),
          ],
        ),
      ),
    );
  }
}
