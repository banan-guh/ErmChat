// ignore_for_file: deprecated_member_use

import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart'
    show LicenseEntry, LicenseEntryWithLineBreaks, LicenseRegistry, kProfileMode, kReleaseMode;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'l10n/l10n.dart';
import 'providers/app_providers.dart';
import 'providers/feature_providers.dart';
import 'providers/ui_state_providers.dart';
import 'irc/proxy_config.dart';
import 'screens/home_screen.dart';
import 'services/pip_service.dart';
import 'services/twitch_auth.dart';
import 'eventsub/transport/connection.dart';
import 'irc/transport/read.dart';
import 'irc/transport/write.dart';
import 'services/archive.dart';
import 'services/recent_messages.dart';
import 'services/twitch_badge_service.dart';
import 'widgets/seven_tv_paint_service.dart';
import 'theme_colors.dart';
import 'util/insets.dart';
import 'util/layout_density.dart';
import 'util/log.dart';
import 'util/perf_probe.dart';
import 'util/prefs.dart';
import 'util/settings.dart';
import 'util/crash_report.dart';
import 'util/data_usage.dart';
import 'widgets/app_snack.dart';
import 'widgets/emote_frame_rate.dart';
import 'widgets/emote_url_provider.dart';
import 'widgets/stream_player_view.dart';
import 'widgets/tabbed_layout.dart';

// The binding initializes inside the same guarded zone that runs the app,
// so zone-bound callbacks and error reporting agree on one zone.
void main() => runZonedGuarded(_boot, reportError, zoneSpecification: PerfProbe.zoneSpec);

/// Dev-only adb portal: `--es perf start|stop` runs an on-demand capture.
const _devChannel = MethodChannel('ermchat/dev');

void _applyPerfArgs(Object? args) {
  final map = args as Map?;
  final action = map?['action'] as String?;
  final seconds = map?['seconds'] as int? ?? 30;
  final paintFps = map?['paintFps'] as int?;
  if (paintFps != null) SevenTvPaintService.paintFrameRate = paintFps;
  if (action == 'paint') return;
  if (action == 'stop') {
    PerfProbe.stopCapture();
  } else {
    PerfProbe.startCapture(duration: seconds <= 0 ? null : Duration(seconds: seconds));
  }
}

/// The projects ErmChat adapts code from (THIRD_PARTY_LICENSES), for the
/// licenses page, each named by its repository.
Stream<LicenseEntry> _thirdPartyLicenses() async* {
  final text = await rootBundle.loadString('THIRD_PARTY_LICENSES');
  final repo = RegExp(r'github\.com/[^/]+/([^/)\s]+)');
  for (final part in text.split(RegExp(r'^---$', multiLine: true))) {
    final name = repo.firstMatch(part)?[1];
    if (name != null) yield LicenseEntryWithLineBreaks([name], part.trim());
  }
}

Future<void> _boot() async {
  PerfProbe.markBoot('main');
  WidgetsFlutterBinding.ensureInitialized();
  _devChannel.setMethodCallHandler((call) async {
    if (call.method != 'perf') return;
    _applyPerfArgs(call.arguments);
  });
  unawaited(_logAppVersion());
  // Decoded-image memory budget. The image cache accounts every displayed
  // frame at true size (width x height x 4) and evicts least-recently-used
  // entries past either cap; eviction disposes our emote completers, which
  // free their codec, compositor canvas, seed, and frames. Some GPUs pad
  // each texture to 64KB, so the count cap binds first for tiny emotes.
  final imageCache = PaintingBinding.instance.imageCache;
  imageCache.maximumSize = 250;
  imageCache.maximumSizeBytes = 50 << 20;
  if (Platform.isAndroid) unawaited(_applyMemoryBudget(imageCache));
  // Edge-to-edge: draw behind the system bars and take manual ownership
  // of insets (bars via viewPadding, keyboard via viewInsets). The engine
  // flips the window flags; themes declare transparent bars + icon style.
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  // Surface framework and async errors in release instead of silently
  // dropping them; a backend can be plugged via [crashReporter]. Details the
  // framework flagged silent (expected, already handled) are skipped.
  FlutterError.onError = (details) {
    if (details.silent) return;
    reportError(details.exception, details.stack);
  };
  // Badges/avatars (CachedNetworkImage) use the library's default cache manager,
  // not EmoteCacheManager. EmoteCacheManager enforces a small, emote-only disk
  // cap and throws when full; routing badges through it made them vanish once
  // the emote cache filled (and permanently at cap 0). Emote images fetch via
  // EmoteCacheManager directly, so they are unaffected by this decoupling.

  LicenseRegistry.addLicense(_thirdPartyLicenses);
  unawaited(DataUsageStats.I.load());
  unawaited(_warmHistory());
  PerfProbe.init();
  PerfProbe.gauge('live', () => EmoteUrlProvider.liveCount);
  PerfProbe.gauge('stream', () => EmoteUrlProvider.streamingCount);
  PerfProbe.gauge('array', () => EmoteUrlProvider.arrayCount);
  PerfProbe.gauge('frames', () => EmoteUrlProvider.retainedFrames.frames);
  PerfProbe.gauge('frameMB', () => EmoteUrlProvider.retainedFrames.bytes ~/ (1024 * 1024));
  PerfProbe.gauge('imgN', () => PaintingBinding.instance.imageCache.currentSize);
  PerfProbe.gauge('imgMB', () => PaintingBinding.instance.imageCache.currentSizeBytes ~/ (1024 * 1024));
  runApp(const TwitchChatApp());
  WidgetsBinding.instance.addPostFrameCallback((_) => PerfProbe.markBoot('firstFrame'));
}

/// Names the running build in the log. The dev version name carries the
/// commit, so a report points at the exact code.
Future<void> _logAppVersion() async {
  try {
    final info = await PackageInfo.fromPlatform();
    final mode = kReleaseMode
        ? 'release'
        : kProfileMode
        ? 'profile'
        : 'debug';
    logDebug('[app] ${info.version}+${info.buildNumber} ($mode)');
  } catch (e) {
    logDebug('[app] version unknown: $e');
  }
}

/// Decoded-image budgets by installed RAM. Android reports less than the
/// marketed size (a 4GB phone reads about 3.7GiB), so the cuts sit at 3.5GiB
/// and 7GiB. Runs off the boot path; the defaults hold until it lands.
Future<void> _applyMemoryBudget(ImageCache imageCache) async {
  try {
    final total = await const MethodChannel('ermchat/device').invokeMethod<int>('totalMemBytes');
    if (total == null) return;
    if (total >= 7 << 30) {
      MaxMessagesNotifier.memoryTierCap = 500;
      return;
    }
    // The 4-6GB class, where a full 100MB cache of frames sits for hours:
    // memory pressure callbacks do not fire while the app is in front.
    if (total >= 7 << 29) {
      imageCache.maximumSize = 125;
      imageCache.maximumSizeBytes = 24 << 20;
      EmoteUrlProvider.maxCapturedEmotes = 10;
      EmoteUrlProvider.maxCapturedFrames = 240;
      MaxMessagesNotifier.memoryTierCap = 300;
      return;
    }
    imageCache.maximumSize = 80;
    imageCache.maximumSizeBytes = 16 << 20;
    EmoteUrlProvider.maxCapturedEmotes = 8;
    EmoteUrlProvider.maxCapturedFrames = 160;
    MaxMessagesNotifier.memoryTierCap = 200;
  } catch (_) {
    // Unknown device: keep the defaults.
  }
}

/// Pre-warms the archive store and the launch channel's history during boot,
/// concurrent with the first frame and the account load. Other saved channels
/// warm nothing: their backfill fetches on its own.
Future<void> _warmHistory() async {
  try {
    final prefs = await Prefs.load();
    if (Platform.isAndroid) {
      try {
        final pendingPerf = await _devChannel.invokeMethod<Map>('takePendingPerf');
        if (pendingPerf != null) _applyPerfArgs(pendingPerf);
      } catch (_) {
        // Portal unavailable: tests, desktop, older installs.
      }
    }
    // The store open is the slow half of the first history paint. Start it
    // now so it overlaps the first frame and account load; the archive
    // provider adopts the open instead of opening again.
    if (Settings.archiveEnabled.value) Archive.warmDefault();
    final channels = prefs.channels;
    if (channels.isEmpty) return;
    // The same channel ChannelSession.loadChannels selects for its backfill.
    final last = prefs.lastChannel;
    final launch = Settings.reopenLastChannel.value && last != null && channels.contains(last) ? last : channels.first;
    RecentMessagesService.warm(
      [launch],
      limit: Settings.historyFetchLimit,
      config: RecentMessagesConfig.fromPrefs(prefs),
    );
  } catch (_) {
    // Prefs unavailable: HomeScreen fetches normally later.
  }
}

ThemeData buildLightTheme({Color seedColor = Colors.blue}) => ThemeData(
  colorScheme: ColorScheme.fromSeed(seedColor: seedColor),
  useMaterial3: true,
  sliderTheme: const SliderThemeData(year2023: false),
  snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
);

ThemeData buildDarkTheme({bool trueDark = false, Color seedColor = Colors.blue}) {
  final base = ColorScheme.fromSeed(seedColor: seedColor, brightness: Brightness.dark);
  // True dark keeps raised surfaces a step above black, at half their grey,
  // so sheets and menus still read as layers over the chat.
  Color half(Color c) => Color.lerp(Colors.black, c, 0.5)!;
  return ThemeData(
    colorScheme: trueDark
        ? base.copyWith(
            surface: Colors.black,
            onSurface: Colors.white,
            surfaceContainerLowest: Colors.black,
            surfaceContainerLow: half(base.surfaceContainerLow),
            surfaceContainer: half(base.surfaceContainer),
            surfaceContainerHigh: half(base.surfaceContainerHigh),
            surfaceContainerHighest: half(base.surfaceContainerHighest),
          )
        : base,
    useMaterial3: true,
    sliderTheme: const SliderThemeData(year2023: false),
    snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
  );
}

Widget _edgeExclusionWrapper(BuildContext context, Widget? child) {
  // Granular subscription: gesture insets never move with the keyboard,
  // so this app-root wrapper stops rebuilding on every inset tick.
  final insets = MediaQuery.systemGestureInsetsOf(context);
  final left = insets.left;
  final right = insets.right;
  // Bar icon contrast follows the resolved theme; transparent bars let
  // content show through underneath. Rebuilt with the app on theme change.
  final dark = Theme.of(context).brightness == Brightness.dark;
  final overlay = SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    systemNavigationBarColor: Colors.transparent,
    statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
    statusBarBrightness: dark ? Brightness.dark : Brightness.light,
    systemNavigationBarIconBrightness: dark ? Brightness.light : Brightness.dark,
  );
  // Transparency ancestor for the overlay child.
  final content = Material(type: MaterialType.transparency, child: child!);
  return StatusBarScope(
    top: MediaQuery.viewPaddingOf(context).top,
    child: AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlay,
      child: left > 0 || right > 0
          ? Stack(
              children: [
                content,
                if (left > 0) Positioned(left: 0, top: 0, bottom: 0, width: left, child: const EdgeExclusionZone()),
                if (right > 0) Positioned(right: 0, top: 0, bottom: 0, width: right, child: const EdgeExclusionZone()),
              ],
            )
          : content,
    ),
  );
}

class TwitchChatApp extends StatefulWidget {
  final EventSubService? eventSubService;
  final IrcService? ircService;
  final IrcReadService? ircReadService;
  final RecentMessagesService? recentMessagesService;
  final TwitchBadgeService? badgeService;
  final PipService? pipService;
  final String? initialCurrentUserLogin;

  const TwitchChatApp({
    super.key,
    this.eventSubService,
    this.ircService,
    this.ircReadService,
    this.recentMessagesService,
    this.badgeService,
    this.pipService,
    this.initialCurrentUserLogin,
  });

  @override
  State<TwitchChatApp> createState() => _TwitchChatAppState();
}

class _TwitchChatAppState extends State<TwitchChatApp> {
  ThemeMode get _themeMode => Settings.themeMode.value;

  /// Chosen app language; null follows the system.
  Locale? get _locale => parseLocalePref(Settings.locale.value);
  bool get _trueDark => Settings.trueDark.value;
  LayoutDensity get _layoutDensity => Settings.layoutDensity.value;
  LayoutOverrides get _layoutOverrides => LayoutOverrides(
    enabled: Settings.customLayoutEnabled.value,
    tightComposer: Settings.overrideTightComposer.value,
    sheetActionRow: Settings.overrideSheetActionRow.value,
    compactDensity: Settings.overrideCompactDensity.value,
  );
  ProxyConfig get _proxyConfig => ProxyConfig(enabled: Settings.proxyEnabled.value, url: Settings.proxyUrl.value);
  Color get _seedColor => kAccentPresets[Settings.accentColor.value] ?? kAccentPresets[kDefaultAccent]!;

  /// Settings the app root builds from.
  final _rootSettings = Listenable.merge([
    Settings.themeMode,
    Settings.locale,
    Settings.trueDark,
    Settings.accentColor,
    Settings.layoutDensity,
    Settings.customLayoutEnabled,
    Settings.overrideTightComposer,
    Settings.overrideSheetActionRow,
    Settings.overrideCompactDensity,
    Settings.proxyEnabled,
    Settings.proxyUrl,
  ]);
  final _emoteFpsSettings = Listenable.merge([
    Settings.adaptiveEmoteFps,
    Settings.idleEmoteFps,
    Settings.freezePaintsIdle,
  ]);
  final _twitchAuth = TwitchAuth();
  bool _loaded = false;
  Future<void>? _accountsLoad;

  /// The shell needs a store, so the splash retries a failing bind; after
  /// [maxPrefAttempts] it stops and says so instead of spinning forever.
  static const maxPrefAttempts = 10;
  int _prefAttempts = 0;
  bool _prefsFailed = false;
  final _snackPopObserver = SnackPopObserver();
  final _routeObserver = RouteObserver<ModalRoute<Object?>>();
  final _emoteFrameRate = EmoteFrameRatePolicy();

  // Memoized themes; fromSeed reruns only when the seed or trueDark changes.
  Color? _lightSeed;
  ThemeData? _lightTheme;
  Color? _darkSeed;
  bool? _darkTrueDark;
  ThemeData? _darkTheme;

  ThemeData get _lightThemeData {
    final seed = _seedColor;
    if (_lightTheme == null || _lightSeed != seed) {
      _lightSeed = seed;
      _lightTheme = buildLightTheme(seedColor: seed);
    }
    return _lightTheme!;
  }

  ThemeData get _darkThemeData {
    final seed = _seedColor;
    if (_darkTheme == null || _darkSeed != seed || _darkTrueDark != _trueDark) {
      _darkSeed = seed;
      _darkTrueDark = _trueDark;
      _darkTheme = buildDarkTheme(trueDark: _trueDark, seedColor: seed);
    }
    return _darkTheme!;
  }

  @override
  void initState() {
    super.initState();
    _rootSettings.addListener(_rebuild);
    Settings.keepScreenOn.addListener(_applyKeepScreenOn);
    _emoteFpsSettings.addListener(_applyEmoteFps);
    _emoteFrameRate.start();
    _loadPreferences();
  }

  Future<void> _loadPreferences() async {
    // The account registry reads secure storage, which can take a few hundred
    // milliseconds on a cold keystore. The shell paints without it; the
    // pipeline waits for TwitchAuth.ready. A failed load still reports ready
    // and falls back to anonymous.
    _accountsLoad ??= _twitchAuth.load().then((_) {}, onError: (Object e) => logDebug('Failed to load accounts: $e'));
    try {
      await Prefs.load();
    } catch (e) {
      logDebug('Failed to load preferences: $e');
      // Never build the shell without a store. A failed plugin bind can be
      // transient after a hot restart, so retry behind the splash.
      if (Prefs.loaded == null) {
        if (!mounted) return;
        _prefAttempts++;
        if (_prefAttempts >= maxPrefAttempts) {
          setState(() => _prefsFailed = true);
          return;
        }
        await Future<void>.delayed(const Duration(seconds: 1));
        if (mounted) unawaited(_loadPreferences());
        return;
      }
    }
    _applyKeepScreenOn();
    _applyEmoteFps();
    if (mounted) setState(() => _loaded = true);
  }

  void _rebuild() => setState(() {});

  void _applyKeepScreenOn() => WakelockPlus.toggle(enable: Settings.keepScreenOn.value).ignore();

  void _applyEmoteFps() => _emoteFrameRate
    ..adaptive = Settings.adaptiveEmoteFps.value
    ..idleFps = Settings.idleEmoteFps.value
    ..freezePaintsWhileIdle = Settings.freezePaintsIdle.value;

  Widget _appRoot(BuildContext context, Widget? child) => compactLayoutRoot(
    context,
    density: _layoutDensity,
    overrides: _layoutOverrides,
    child: _edgeExclusionWrapper(
      context,
      Consumer(
        builder: (context, ref, _) {
          final streamPlayer = ref.watch(streamPlayerProvider);
          return ListenableBuilder(
            listenable: streamPlayer,
            child: child,
            builder: (context, navigator) {
              final channel = streamPlayer.currentChannel;
              if (!streamPlayer.isInPip || channel == null) return navigator!;
              // PiP shows the whole activity; draw the player above every route
              // so settings, sheets and dialogs never appear in the window. The
              // key matches the home screen's, so the WebView moves with it.
              return Stack(
                children: [
                  navigator!,
                  Positioned.fill(
                    child: ColoredBox(
                      color: Colors.black,
                      child: StreamPlayerView(
                        key: StreamPlayerView.keyFor(streamPlayer, channel),
                        controller: streamPlayer,
                        channel: channel,
                        showControls: false,
                      ),
                    ),
                  ),
                ],
              );
            },
          );
        },
      ),
    ),
  );

  @override
  void dispose() {
    _rootSettings.removeListener(_rebuild);
    Settings.keepScreenOn.removeListener(_applyKeepScreenOn);
    _emoteFpsSettings.removeListener(_applyEmoteFps);
    _emoteFrameRate.dispose();
    super.dispose();
  }

  /// Test seams: a non-null widget field swaps the matching provider for the
  /// supplied fake so widget tests wire the app without real sockets.
  List<Override> get _providerOverrides => [
    twitchAuthProvider.overrideWithValue(_twitchAuth),
    proxyConfigProvider.overrideWithValue(_proxyConfig),
    if (widget.eventSubService != null) eventSubServiceProvider.overrideWithValue(widget.eventSubService!),
    if (widget.ircService != null) ircServiceProvider.overrideWithValue(widget.ircService!),
    if (widget.ircReadService != null) ircReadServiceProvider.overrideWithValue(widget.ircReadService!),
    if (widget.recentMessagesService != null)
      recentMessagesServiceProvider.overrideWithValue(widget.recentMessagesService!),
    if (widget.badgeService != null) badgeServiceProvider.overrideWithValue(widget.badgeService!),
    if (widget.pipService != null) pipServiceProvider.overrideWithValue(widget.pipService!),
  ];

  @override
  Widget build(BuildContext context) {
    if (!_loaded) {
      return ProviderScope(
        overrides: _providerOverrides,
        child: MaterialApp(
          locale: _locale,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          themeMode: _themeMode,
          theme: _lightThemeData,
          darkTheme: _darkThemeData,
          builder: _appRoot,
          scaffoldMessengerKey: rootScaffoldMessengerKey,
          navigatorObservers: [_snackPopObserver],
          home: _prefsFailed
              ? Scaffold(
                  body: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Builder(
                        builder: (context) => Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(context.l10n.errorGeneric),
                            const SizedBox(height: 16),
                            FilledButton(
                              onPressed: () {
                                _prefAttempts = 0;
                                setState(() => _prefsFailed = false);
                                unawaited(_loadPreferences());
                              },
                              child: Text(context.l10n.tryAgain),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                )
              : const Scaffold(),
        ),
      );
    }

    return ProviderScope(
      overrides: _providerOverrides,
      child: MaterialApp(
        title: 'ErmChat',
        locale: _locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        themeMode: _themeMode,
        theme: _lightThemeData,
        darkTheme: _darkThemeData,
        builder: _appRoot,
        scaffoldMessengerKey: rootScaffoldMessengerKey,
        navigatorObservers: [_snackPopObserver, _routeObserver],
        home: HomeScreen(initialCurrentUserLogin: widget.initialCurrentUserLogin, routeObserver: _routeObserver),
      ),
    );
  }
}
