import 'package:material_ui/material_ui.dart';

import '../../l10n/l10n.dart';
import '../../services/twitch_api.dart';
import '../../services/twitch_auth.dart';
import '../../services/twitch_oauth.dart';
import '../../twitch_config.dart';
import '../../util/log.dart';
import '../../widgets/app_snack.dart';
import '../../widgets/dialogs.dart';
import 'settings_page.dart';
import 'twitch_login_page.dart';

enum _AuthState { idle, waiting, success, error, needsSetup }

class AccountScreen extends StatefulWidget {
  final TwitchAuth twitchAuth;
  final OAuthStarter? oAuthStarter;
  final TwitchApi? twitchApi;

  /// Runs after the shared WebView session changed, so a live player can
  /// pick it up.
  final VoidCallback? onWebSessionChanged;

  const AccountScreen({
    super.key,
    required this.twitchAuth,
    this.oAuthStarter,
    this.twitchApi,
    this.onWebSessionChanged,
  });

  @override
  State<AccountScreen> createState() => _AccountScreenState();
}

class _AccountScreenState extends State<AccountScreen> {
  _AuthState _authState = _AuthState.idle;
  String? _authError;
  String? _connectedLogin;
  // Credential [_connectedLogin] was resolved for; a new token drops it.
  String? _connectedToken;
  TwitchApi? _ownApi;
  TwitchApi get _twitchApi => _ownApi ??= widget.twitchApi ?? TwitchApi();

  @override
  void initState() {
    super.initState();
    if (widget.twitchAuth.isConfigured) {
      _authState = _AuthState.success;
      _loadConnectedLogin();
    }
  }

  Future<void> _loadConnectedLogin() async {
    final sw = Stopwatch()..start();
    final auth = widget.twitchAuth;
    if (!auth.isConfigured) return;
    // Attribute the resolution to the credential it was made with so a slow
    // result landing after an account switch is discarded.
    final tokenAtStart = auth.accessToken;
    String? login;
    try {
      final user = await _twitchApi.getCurrentUser(auth);
      logDebug('[account] resolve current user=${sw.elapsedMilliseconds}ms', persist: false);
      // Credential replaced mid-lookup: the answer belongs to another account.
      if (auth.accessToken != tokenAtStart) return;
      login = user?['login'];
      if (login != null && login.isNotEmpty) {
        // Keep the saved account's avatar fresh on every resolution.
        auth.setUser(login, user?['id'], profileImageUrl: user?['profile_image_url'], resolvedWithToken: tokenAtStart);
      }
    } catch (_) {
      login = null;
    }
    if (!mounted || auth.accessToken != tokenAtStart) return;
    setState(() {
      _connectedLogin = login;
      _connectedToken = tokenAtStart;
    });
  }

  @override
  void dispose() {
    if (widget.twitchApi == null) _ownApi?.close();
    super.dispose();
  }

  /// [adding] signs in another account, so the jar starts empty. A re-login
  /// keeps the active account's live session, or seeds its saved one when the
  /// jar is empty, so Twitch redirects straight back with a fresh token.
  Future<void> _startOAuth({bool adding = false}) async {
    final sw = Stopwatch()..start();
    setState(() {
      _authState = _AuthState.waiting;
      _authError = null;
    });

    if (!TwitchConfig.isConfigured) {
      setState(() => _authState = _AuthState.needsSetup);
      return;
    }

    final l = context.l10n;
    String? cookies;
    final present = TwitchLoginPage.presenter(context, onCookies: (c) => cookies = c);
    final target = adding ? null : widget.twitchAuth.activeAccount;
    final starter = widget.oAuthStarter;
    final saved = target?.webCookies;
    // Captured before an add clears the jar, so cancelling puts the active
    // account's session back instead of leaving the player signed out.
    final restore = adding && starter == null ? await _captureActiveSession() : null;
    var live = false;
    if (starter == null) {
      try {
        if (adding || target == null) {
          // A new account, or a first login with no target: start empty so
          // the user picks the account instead of inheriting the jar.
          await TwitchLoginPage.clearSession();
        } else {
          // Leave a live jar alone, it is fresher than the snapshot. Seed the
          // saved session only when the jar is empty.
          live = await TwitchLoginPage.captureSession() != null;
          if (!live) {
            if (saved != null) {
              await TwitchLoginPage.useSession(saved);
            } else {
              await TwitchLoginPage.clearSession();
            }
          }
        }
      } catch (e) {
        logDebug('[Account] web session prepare failed: $e');
      }
    }
    logDebug('[account] oauth prepare webview=${sw.elapsedMilliseconds}ms', persist: false);
    final token = starter != null
        ? await starter()
        : await TwitchOAuth.startFlow(
            present: present,
            // A live or saved session redirects straight back, so a re-login
            // needs no page. Without one the page is required anyway.
            forceVerify: !live && saved == null,
            l: l,
          );
    logDebug('[account] oauth flow done=${sw.elapsedMilliseconds}ms (includes user time in webview)', persist: false);
    final signedIn = token != null && token.isNotEmpty;
    // A cancelled or failed add hands the jar back to the active account.
    if (adding && !signedIn && starter == null) {
      try {
        if (restore != null) {
          await TwitchLoginPage.useSession(restore);
        } else {
          await TwitchLoginPage.clearSession();
        }
      } catch (e) {
        logDebug('[Account] web session restore failed: $e');
      }
    }

    await _finishNativeOAuth(
      token,
      cookies: cookies,
      // TwitchOAuth's own flow treats a closed login as a cancel, not an error.
      cancelledIsCancel: starter == null,
      target: target?.login,
    );
  }

  /// Settles what the native flow came back with: a token signs the account
  /// in, a closed login returns to where the user was, anything else shows
  /// why it failed.
  Future<void> _finishNativeOAuth(
    String? token, {
    required String? cookies,
    required bool cancelledIsCancel,
    required String? target,
  }) async {
    if (!mounted) return;
    // Read strings before the awaits so no lookup follows them.
    final l = context.l10n;

    if (token != null && token.isNotEmpty) {
      // A silent redirect returns whichever account the jar holds. Check it
      // before committing, so a stale or crossed session never signs in as
      // someone else.
      if (target != null) {
        final actual = await _tokenLogin(token);
        if (!mounted) return;
        if (actual == null) {
          setState(() {
            _authState = _AuthState.error;
            _authError = l.loginVerifyFailed;
          });
          return;
        }
        if (actual.toLowerCase() != target.toLowerCase()) {
          await _rejectWrongAccount(target, actual);
          return;
        }
      }
      widget.twitchAuth.setCredentials(accessToken: token, webCookies: cookies);
      widget.onWebSessionChanged?.call();
      setState(() => _authState = _AuthState.success);
      _loadConnectedLogin();
      return;
    }

    if (cancelledIsCancel && TwitchOAuth.lastCancelled) {
      // Closing the login is not an error: back to where the user was.
      setState(() {
        _authState = widget.twitchAuth.isConfigured ? _AuthState.success : _AuthState.idle;
      });
      return;
    }

    setState(() {
      _authState = _AuthState.error;
      _authError = TwitchOAuth.lastError ?? l.loginFailed;
    });
  }

  /// The token's own login, or null when validate cannot tell (offline).
  Future<String?> _tokenLogin(String token) async {
    final sw = Stopwatch()..start();
    final v = await _twitchApi.validateToken(widget.twitchAuth, token: token);
    logDebug('[account] validate token=${sw.elapsedMilliseconds}ms', persist: false);
    final login = v?.login.trim() ?? '';
    return login.isEmpty ? null : login;
  }

  /// Drops a saved session that proved to belong to another account, so the
  /// retry asks for credentials instead of restoring it again.
  Future<void> _rejectWrongAccount(String expected, String actual) async {
    // Read strings before the awaits so no lookup follows them.
    final l = context.l10n;
    await widget.twitchAuth.clearWebCookies(expected);
    try {
      await TwitchLoginPage.clearSession();
    } catch (e) {
      logDebug('[Account] web session clear failed: $e');
    }
    if (!mounted) return;
    setState(() {
      _authState = _AuthState.error;
      _authError = l.loginWrongAccount(actual, expected);
    });
  }

  /// Saves the live jar over [account]'s snapshot (the active account by
  /// default). Returns the session to put back after a cancelled add, or that
  /// account's saved one when the jar is empty.
  Future<String?> _captureActiveSession([TwitchAccount? account]) async {
    final sw = Stopwatch()..start();
    final target = account ?? widget.twitchAuth.activeAccount;
    if (target == null) return null;
    try {
      final live = await TwitchLoginPage.captureSession().timeout(const Duration(seconds: 3), onTimeout: () => null);
      logDebug('[account] capture session=${sw.elapsedMilliseconds}ms hit=${live != null}', persist: false);
      if (live != null) {
        await widget.twitchAuth.setWebCookies(target.login, live);
        logDebug('[account] capture save total=${sw.elapsedMilliseconds}ms', persist: false);
        return live;
      }
    } catch (e) {
      logDebug('[Account] web session capture failed: $e');
    }
    return target.webCookies;
  }

  // Puts the active account's web session in the WebView jar once the
  // active account changed from [left]. An account without a saved one gets
  // an empty jar rather than the previous account's session.
  Future<void> _followSession(String? left) async {
    final active = widget.twitchAuth.activeAccount;
    if (active?.login == left) return;
    final next = active?.webCookies;
    try {
      if (next != null) {
        await TwitchLoginPage.useSession(next);
      } else {
        await TwitchLoginPage.clearSession();
      }
    } catch (e) {
      // A jar that fails to change must not stop the switch itself.
      logDebug('[Account] web session swap failed: $e');
    }
    widget.onWebSessionChanged?.call();
  }

  /// Points the screen back at whatever auth now holds: the state, the error
  /// and the resolved login all follow it. With multiple saved accounts,
  /// dropping the active one falls back to the next instead of logging out.
  void _syncToAuth() {
    final configured = widget.twitchAuth.isConfigured;
    setState(() {
      _authState = configured ? _AuthState.success : _AuthState.idle;
      _authError = null;
      _connectedLogin = null;
      _connectedToken = null;
    });
    if (configured) {
      _loadConnectedLogin();
    }
  }

  Future<void> _clearCredentials() async {
    final left = widget.twitchAuth.activeAccount?.login;
    await widget.twitchAuth.clear();
    await _followSession(left);
    if (!mounted) return;
    _syncToAuth();
  }

  @override
  Widget build(BuildContext context) {
    return SettingsPage(
      title: Text(context.l10n.pageAccount),
      body: ListView(children: [_buildAccountSection(), _buildBody()]),
    );
  }

  // Account switcher, always visible: saved accounts plus an Anonymous row
  // at the bottom. Tap to switch; Disconnect removes the active account.
  Widget _buildAccountSection() {
    final auth = widget.twitchAuth;
    return ListenableBuilder(
      listenable: auth,
      builder: (context, _) {
        final accounts = auth.accounts;
        final theme = Theme.of(context);
        // One lookup per rebuild; tiles reuse it.
        final l = context.l10n;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Text(
                l.accounts,
                style: theme.textTheme.titleSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            ),
            for (final account in accounts) _accountTile(auth, account, theme, l),
            _anonymousTile(auth, theme, l),
          ],
        );
      },
    );
  }

  /// One saved account row; an expired account is dimmed.
  Widget _accountTile(TwitchAuth auth, TwitchAccount account, ThemeData theme, AppLocalizations l) {
    final isActive = account.login.toLowerCase() == auth.login?.toLowerCase();
    final isExpired = account.expired;
    final needsReauth = isActive && !isExpired && auth.scopeStale;
    final tile = ListTile(
      leading: _AccountAvatar(account: account),
      title: Text(account.login),
      subtitle: isExpired
          ? Text(l.accountExpired)
          : needsReauth
          ? Text(l.accountNewPermissions)
          : isActive
          ? Text(l.accountActive)
          : null,
      trailing: isActive && !isExpired ? Icon(Icons.check, color: theme.colorScheme.primary) : null,
      onTap: () => _switchAccount(() => auth.switchTo(account.login)),
    );
    return isExpired ? Opacity(opacity: 0.5, child: tile) : tile;
  }

  /// The signed-out row at the bottom of the switcher.
  Widget _anonymousTile(TwitchAuth auth, ThemeData theme, AppLocalizations l) {
    final isActive = auth.isAnonymous;
    return ListTile(
      leading: CircleAvatar(
        radius: 18,
        backgroundColor: theme.colorScheme.surfaceContainerHighest,
        child: Icon(Icons.person_outline, color: theme.colorScheme.onSurfaceVariant),
      ),
      title: Text(l.anonymous),
      subtitle: isActive ? Text(l.accountActive) : null,
      trailing: isActive ? Icon(Icons.check, color: theme.colorScheme.primary) : null,
      onTap: () => _switchAccount(auth.switchToAnonymous),
    );
  }

  // Account/anonymous taps leave a stale _authState behind (e.g. success UI
  // while anonymous), so sync it back to the auth state when no login flow
  // is in progress.
  Future<void> _switchAccount(Future<void> Function() switchOp) async {
    // Capture the leaving account up front: the active account is the new one
    // once the optimistic switch lands. Strings come first so no lookup
    // follows an await.
    final l = context.l10n;
    final left = widget.twitchAuth.activeAccount;
    try {
      await switchOp();
    } catch (_) {
      // The save failed after the optimistic apply; auth already reverted
      // to the stored account, so re-sync the screen and say so. The jar is
      // left alone, the leaving account keeps its saved session.
      if (!mounted) return;
      if (_settled) {
        _syncToAuth();
      } else if (widget.twitchAuth.isConfigured) {
        _loadConnectedLogin();
      }
      AppSnack.showError(context, l.accountSwitchFailed);
      return;
    }
    if (!mounted) return;
    final target = widget.twitchAuth.activeAccount?.login;
    // The tap changed nothing (already-active account): skip the session
    // swap and the re-resolve below.
    if (target == left?.login) return;
    // Let the new account paint before the jar reads block the main thread.
    // The shared jar still holds the leaving account's cookies here.
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || widget.twitchAuth.activeAccount?.login != target) return;
    if (left != null) await _captureActiveSession(left);
    if (!mounted) return;
    await _followSession(left?.login);
    if (!mounted) return;
    if (_settled) {
      _syncToAuth();
    } else if (widget.twitchAuth.isConfigured) {
      // An open login flow owns the screen; the login still resolves.
      _loadConnectedLogin();
    }
  }

  /// States that describe the settled account, not an open login flow.
  bool get _settled =>
      _authState == _AuthState.idle || _authState == _AuthState.success || _authState == _AuthState.error;

  /// Disconnect forgets the active account, so it confirms first.
  Future<void> _disconnect() async {
    final active = widget.twitchAuth.activeAccount;
    if (active == null) {
      final confirmed = await confirmDialog(
        context,
        title: context.l10n.disconnectTitle,
        message: context.l10n.disconnectMessage,
        confirmLabel: context.l10n.disconnect,
      );
      if (confirmed && mounted) await _clearCredentials();
      return;
    }
    return _confirmRemove(active);
  }

  Future<void> _confirmRemove(TwitchAccount account) async {
    final confirmed = await confirmDialog(
      context,
      title: context.l10n.removeAccountTitle,
      message: context.l10n.removeAccountMessage(account.login),
      confirmLabel: context.l10n.remove,
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    final left = widget.twitchAuth.activeAccount?.login;
    await widget.twitchAuth.removeAccount(account.login);
    await _followSession(left);
    if (!mounted) return;
    _syncToAuth();
  }

  Widget _buildBody() => switch (_authState) {
    _AuthState.idle => _idleBody(),
    _AuthState.needsSetup => _needsSetupBody(),
    _AuthState.waiting => _waitingBody(),
    _AuthState.success => _successBody(),
    _AuthState.error => _errorBody(),
  };

  /// A single Log in button; the switcher above already shows the accounts.
  Widget _idleBody() => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: FilledButton.icon(onPressed: _startOAuth, icon: const Icon(Icons.login), label: Text(context.l10n.logIn)),
    ),
  );

  /// TwitchConfig still has its placeholder client id, so login cannot run.
  Widget _needsSetupBody() {
    // One lookup per rebuild.
    final l = context.l10n;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.info_outline, size: 48),
            const SizedBox(height: 16),
            Text(l.setupClientIdMessage, textAlign: TextAlign.center),
            const SizedBox(height: 8),
            Text(l.setupConsoleHint, style: Theme.of(context).textTheme.bodySmall, textAlign: TextAlign.center),
            const SizedBox(height: 24),
            FilledButton.icon(onPressed: _startOAuth, icon: const Icon(Icons.refresh), label: Text(l.tryAgain)),
          ],
        ),
      ),
    );
  }

  Widget _waitingBody() => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(context.l10n.openingTwitchLogin),
          const SizedBox(height: 16),
          const CircularProgressIndicator(),
        ],
      ),
    ),
  );

  Widget _successBody() => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.check_circle, size: 40, color: Colors.green),
          const SizedBox(height: 8),
          // Follows auth changes so switching accounts updates the header
          // immediately; _connectedLogin is only a fallback until the active
          // account's identity is resolved.
          ListenableBuilder(
            listenable: widget.twitchAuth,
            builder: (context, _) {
              final auth = widget.twitchAuth;
              // The active identity always wins; the resolved fallback only
              // applies while it still belongs to the active credential.
              final fallback = auth.accessToken != null && _connectedToken == auth.accessToken ? _connectedLogin : null;
              final login = auth.login ?? fallback;
              final l = context.l10n;
              return Text(login != null ? l.connectedAs(login) : l.connected);
            },
          ),
          ListenableBuilder(
            listenable: widget.twitchAuth,
            builder: (context, _) {
              if (!widget.twitchAuth.scopeStale) {
                return const SizedBox.shrink();
              }
              final l = context.l10n;
              return Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  l.modScopesStale,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              );
            },
          ),
          const SizedBox(height: 16),
          OverflowBar(
            spacing: 12,
            overflowSpacing: 8,
            alignment: MainAxisAlignment.center,
            children: [
              ListenableBuilder(
                listenable: widget.twitchAuth,
                builder: (context, _) {
                  final auth = widget.twitchAuth;
                  final needsLogin = auth.scopeStale || auth.isActiveExpired;
                  final l = context.l10n;
                  return OutlinedButton.icon(
                    // Stale scopes and expired tokens re-login the active
                    // account.
                    onPressed: () => _startOAuth(adding: !needsLogin),
                    icon: Icon(needsLogin ? Icons.login : Icons.person_add),
                    label: Text(needsLogin ? l.logInAgain : l.addAccount),
                  );
                },
              ),
              TextButton.icon(
                onPressed: _disconnect,
                icon: const Icon(Icons.logout),
                label: Text(context.l10n.disconnect),
              ),
            ],
          ),
        ],
      ),
    ),
  );

  Widget _errorBody() {
    // One lookup per rebuild.
    final l = context.l10n;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error, size: 48, color: Colors.red),
            const SizedBox(height: 16),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(_authError ?? l.unknownError, textAlign: TextAlign.center),
            ),
            const SizedBox(height: 24),
            FilledButton.icon(onPressed: _startOAuth, icon: const Icon(Icons.refresh), label: Text(l.tryAgain)),
          ],
        ),
      ),
    );
  }
}

// Account avatar: the saved profile picture when available, otherwise the
// first letter of the login.
class _AccountAvatar extends StatelessWidget {
  final TwitchAccount account;

  const _AccountAvatar({required this.account});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final letter = Text(
      account.login.isEmpty ? '?' : account.login[0].toUpperCase(),
      style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
    );
    final url = account.profileImageUrl;
    if (url == null || url.isEmpty) {
      return CircleAvatar(radius: 18, backgroundColor: theme.colorScheme.surfaceContainerHighest, child: letter);
    }
    return CircleAvatar(
      radius: 18,
      backgroundColor: theme.colorScheme.surfaceContainerHighest,
      foregroundImage: NetworkImage(url),
      onForegroundImageError: (_, _) {},
      child: letter,
    );
  }
}
