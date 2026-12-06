import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../l10n/l10n.dart';
import '../../services/twitch_oauth.dart';
import '../../util/log.dart';

/// Twitch's authorize page in an in-app WebView. Pops with the redirect URL
/// once Twitch hands the token back, or null when closed. The WebView keeps
/// its cookies (shared with the stream player), so a remembered Twitch
/// session makes a repeat login one tap.
class TwitchLoginPage extends StatefulWidget {
  final String authUrl;

  /// Receives the twitch.tv cookies the login left behind.
  final ValueChanged<String>? onCookies;

  const TwitchLoginPage({super.key, required this.authUrl, this.onCookies});

  /// A [LoginPresenter] that pushes this page from [context].
  static LoginPresenter presenter(
    BuildContext context, {
    ValueChanged<String>? onCookies,
  }) =>
      (url) => Navigator.of(context).push<String>(
        MaterialPageRoute(
          builder: (_) => TwitchLoginPage(authUrl: url, onCookies: onCookies),
        ),
      );

  /// Puts an account's saved twitch.tv [cookies] in the shared WebView jar,
  /// so the login page and stream player act as that account. Null leaves
  /// the jar alone: an account saved before cookies were kept has nothing
  /// to put back.
  static Future<void> useSession(String? cookies) async {
    if (cookies == null) return;
    final manager = WebViewCookieManager();
    await manager.clearCookies();
    for (final pair in cookies.split(';')) {
      final at = pair.indexOf('=');
      if (at <= 0) continue;
      await manager.setCookie(
        WebViewCookie(
          name: pair.substring(0, at).trim(),
          value: _restoreValue(pair.substring(at + 1).trim()),
          domain: '.twitch.tv',
        ),
      );
    }
  }

  /// Android percent-encodes a cookie value before storing it, so a value
  /// that is already encoded would come back double-encoded. Decode first to
  /// cancel that pass.
  static String _restoreValue(String value) {
    if (!Platform.isAndroid) return value;
    try {
      return Uri.decodeComponent(value);
    } catch (_) {
      return value;
    }
  }

  /// Empties the WebView jar so the next login signs in fresh.
  static Future<void> clearSession() => WebViewCookieManager().clearCookies();

  /// The shared jar's twitch.tv cookies, or null when it holds none. Read
  /// before a switch to keep the leaving account's session current.
  static Future<String?> captureSession() async {
    final pairs = await _readJar();
    return pairs.isEmpty ? null : _join(pairs);
  }

  static Future<Map<String, String>> _readJar() async {
    final manager = WebViewCookieManager();
    final pairs = <String, String>{};
    for (final host in const [
      'www.twitch.tv',
      'id.twitch.tv',
      'passport.twitch.tv',
      'player.twitch.tv',
    ]) {
      try {
        final cookies = await manager.getCookies(
          domain: Uri.parse('https://$host'),
        );
        for (final cookie in cookies) {
          if (cookie.name.isEmpty) continue;
          pairs.putIfAbsent(cookie.name, () => cookie.value);
        }
      } catch (e) {
        logDebug('[Login] cookie read failed for $host: $e');
      }
    }
    return pairs;
  }

  static String _join(Map<String, String> pairs) =>
      pairs.entries.map((e) => '${e.key}=${e.value}').join('; ');

  @override
  State<TwitchLoginPage> createState() => _TwitchLoginPageState();
}

class _TwitchLoginPageState extends State<TwitchLoginPage> {
  late final WebViewController _controller;
  int _progress = 0;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: _onNavigationRequest,
          onProgress: (p) {
            if (mounted) setState(() => _progress = p);
          },
        ),
      )
      ..loadRequest(Uri.parse(widget.authUrl));
  }

  // Catch the redirect before it loads, and keep app links (twitch://,
  // intent://) from leaving the WebView.
  NavigationDecision _onNavigationRequest(NavigationRequest request) {
    final url = request.url;
    if (TwitchOAuth.isRedirect(url)) {
      if (!_done) {
        _done = true;
        unawaited(_finish(url));
      }
      return NavigationDecision.prevent;
    }
    final scheme = Uri.tryParse(url)?.scheme;
    if (request.isMainFrame && scheme != 'https' && scheme != 'about') {
      return NavigationDecision.prevent;
    }
    return NavigationDecision.navigate;
  }

  // Reads the whole Twitch session from the shared cookie jar. The page's
  // own document.cookie misses HttpOnly cookies such as auth-token.
  Future<void> _finish(String url) async {
    // A wedged cookie call must not hold the login page open.
    final cookies = await _readSessionCookies().timeout(
      const Duration(seconds: 3),
      onTimeout: () => null,
    );
    if (cookies != null && cookies.isNotEmpty) widget.onCookies?.call(cookies);
    if (mounted) Navigator.of(context).pop(url);
  }

  Future<String?> _readSessionCookies() async {
    final pairs = await TwitchLoginPage._readJar();
    if (pairs.isEmpty) return _readPageCookies();
    AppLog.I.record('Login', 'session cookies: ${pairs.keys.join(', ')}');
    if (!pairs.containsKey('auth-token')) {
      AppLog.I.record('Login', 'session saved without auth-token');
    }
    return TwitchLoginPage._join(pairs);
  }

  // Fallback for a platform that cannot list its own cookie jar.
  Future<String?> _readPageCookies() async {
    try {
      final raw = await _controller.runJavaScriptReturningResult(
        'document.cookie',
      );
      // Android returns the string JSON-quoted, iOS bare.
      var cookies = raw is String ? raw : raw.toString();
      if (cookies.startsWith('"')) cookies = jsonDecode(cookies) as String;
      return cookies.isEmpty ? null : cookies;
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: const CloseButton(),
        title: Text(context.l10n.logIn),
        bottom: _progress < 100
            ? PreferredSize(
                preferredSize: const Size.fromHeight(2),
                child: LinearProgressIndicator(
                  value: _progress == 0 ? null : _progress / 100,
                  minHeight: 2,
                ),
              )
            : null,
      ),
      body: WebViewWidget(controller: _controller),
    );
  }
}
