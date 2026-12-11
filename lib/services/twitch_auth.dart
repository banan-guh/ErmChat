import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../twitch_config.dart';
import '../util/log.dart';

/// A saved Twitch account: login, OAuth credentials, optional profile
/// image, and its twitch.tv web session.
class TwitchAccount {
  final String login;
  final String? userId;
  final String accessToken;
  final String? profileImageUrl;
  final bool expired;

  /// The account's twitch.tv cookies (`document.cookie` form), captured at
  /// login so the WebViews can switch sessions with the account. Never
  /// leaves the device.
  final String? webCookies;

  const TwitchAccount({
    required this.login,
    this.userId,
    required this.accessToken,
    this.profileImageUrl,
    this.expired = false,
    this.webCookies,
  });

  TwitchAccount copyWith({
    String? login,
    String? userId,
    String? accessToken,
    String? profileImageUrl,
    bool? expired,
    String? webCookies,
    bool clearWebCookies = false,
  }) => TwitchAccount(
    login: login ?? this.login,
    userId: userId ?? this.userId,
    accessToken: accessToken ?? this.accessToken,
    profileImageUrl: profileImageUrl ?? this.profileImageUrl,
    expired: expired ?? this.expired,
    webCookies: clearWebCookies ? null : webCookies ?? this.webCookies,
  );

  Map<String, dynamic> toJson() => {
    'login': login,
    if (userId != null) 'user_id': userId,
    'access_token': accessToken,
    if (profileImageUrl != null) 'profile_image_url': profileImageUrl,
    if (expired) 'expired': true,
    if (webCookies != null) 'web_cookies': webCookies,
  };

  factory TwitchAccount.fromJson(Map<String, dynamic> json) => TwitchAccount(
    login: json['login'] as String? ?? '',
    userId: json['user_id'] as String?,
    accessToken: json['access_token'] as String? ?? '',
    profileImageUrl: json['profile_image_url'] as String?,
    expired: json['expired'] == true,
    webCookies: json['web_cookies'] as String?,
  );
}

/// In-memory identity snapshot for reverting a failed optimistic switch.
class _IdentitySnapshot {
  _IdentitySnapshot({
    required this.accessToken,
    required this.login,
    required this.userId,
    required this.profileImageUrl,
    required this.expired,
    required this.scopeStale,
    required this.pendingCookies,
  });

  factory _IdentitySnapshot.of(TwitchAuth auth) => _IdentitySnapshot(
    accessToken: auth.accessToken,
    login: auth.login,
    userId: auth.userId,
    profileImageUrl: auth.profileImageUrl,
    expired: auth.isActiveExpired,
    scopeStale: auth.scopeStale,
    pendingCookies: auth._pendingCookies,
  );

  final String? accessToken;
  final String? login;
  final String? userId;
  final String? profileImageUrl;
  final bool expired;
  final bool scopeStale;
  final String? pendingCookies;

  void applyTo(TwitchAuth auth) {
    auth.accessToken = accessToken;
    auth.login = login;
    auth.userId = userId;
    auth.profileImageUrl = profileImageUrl;
    auth._activeExpired = expired;
    auth._scopeStale = scopeStale;
    auth._pendingCookies = pendingCookies;
  }
}

class TwitchAuth extends ChangeNotifier {
  static const _kAccounts = 'accounts';

  /// Backup for a registry that failed to parse: the next save would persist
  /// [] over the damaged payload, so it is stashed first.
  static const _kAccountsBackup = 'accounts_corrupt_backup';
  static const _kActiveLogin = 'active_login';
  // Stored as the active login when the user picks Anonymous. It must not
  // collide with a real Twitch login (alphanumerics/underscores only).
  static const _kAnonymousLogin = '__anonymous__';
  static const _kPendingToken = 'pending_token';

  /// Active account credentials. login/userId stay null until resolved.
  String? accessToken;
  String? login;
  String? userId;
  String? profileImageUrl;
  bool _activeExpired = false;
  // Memory-only: set when validate shows the grant predates requiredScopes.
  // Recomputed on every validation; never persisted.
  bool _scopeStale = false;

  /// True when the token is confirmed dead (401 / IRC NOTICE). Cleared by
  /// [setCredentials] / [setUser].
  bool get isActiveExpired => _activeExpired;

  /// True when the active grant lacks scopes added after login. The user
  /// stays logged in; the account screen prompts a re-login instead.
  bool get scopeStale => _scopeStale;

  /// All saved accounts. The active one is what [accessToken]/[login] expose.
  List<TwitchAccount> accounts = [];

  final FlutterSecureStorage _storage;
  // Serialized storage queue to prevent read/write races.
  Future<void> _storageQueue = Future<void>.value();

  /// Whether [load] has finished, successfully or not. The shell can paint
  /// before the secure-storage read; the pipeline waits for [ready].
  bool get isLoaded => _loaded;
  bool _loaded = false;

  final Completer<void> _ready = Completer<void>();

  /// Completes once [load] has applied the registry (or failed). One-shot.
  Future<void> get ready => _ready.future;

  TwitchAuth({FlutterSecureStorage? storage}) : _storage = storage ?? const FlutterSecureStorage();

  bool get isConfigured => TwitchConfig.isConfigured && accessToken != null;

  /// True when no account is active (read-only mode). Anonymous keeps the
  /// saved registry; only the active credentials are cleared.
  bool get isAnonymous => accessToken == null;

  TwitchAccount? get activeAccount {
    final active = login;
    if (active == null) return null;
    return _byLogin(active);
  }

  Future<T> _enqueue<T>(Future<T> Function() op) {
    final result = _storageQueue.then((_) => op());
    _storageQueue = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<void> _writeKey(String key, String value) => _enqueue(() => _storage.write(key: key, value: value));

  Future<void> _deleteKey(String key) => _enqueue(() => _storage.delete(key: key));

  TwitchAccount? _byLogin(String login) {
    final needle = login.toLowerCase();
    for (final account in accounts) {
      if (account.login.toLowerCase() == needle) return account;
    }
    return null;
  }

  List<TwitchAccount> _decodeAccounts(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        // A non-list payload is as unusable as a corrupt one.
        unawaited(_writeKey(_kAccountsBackup, raw));
        return [];
      }
      return [
        for (final entry in decoded)
          if (entry is Map<String, dynamic>) TwitchAccount.fromJson(entry),
      ];
    } catch (e) {
      // A FormatException's text quotes its source, which is the registry.
      final reason = e is FormatException ? e.message : e.runtimeType;
      logDebug('[TwitchAuth] account registry unreadable: $reason');
      unawaited(_writeKey(_kAccountsBackup, raw));
      return [];
    }
  }

  Future<void> _saveAccounts() {
    return _writeKey(_kAccounts, jsonEncode([for (final account in accounts) account.toJson()]));
  }

  void _applyAccount(TwitchAccount account) {
    accessToken = account.accessToken;
    login = account.login;
    userId = account.userId;
    profileImageUrl = account.profileImageUrl;
    _activeExpired = account.expired;
    // An interrupted login's cookies belong to no saved account.
    _pendingCookies = null;
  }

  void _clearActive() {
    accessToken = null;
    login = null;
    userId = null;
    profileImageUrl = null;
    _activeExpired = false;
    _scopeStale = false;
  }

  Future<void> load() async {
    final sw = Stopwatch()..start();
    try {
      // The three reads are independent, so one batch costs one round trip
      // instead of two. Earlier writes drain first; a fresh boot has none.
      await _storageQueue;
      final queuedMs = sw.elapsedMilliseconds;
      final results = await Future.wait([
        _storage.read(key: _kAccounts),
        _storage.read(key: _kActiveLogin),
        _storage.read(key: _kPendingToken),
      ]);
      final readMs = sw.elapsedMilliseconds - queuedMs;
      accounts = _decodeAccounts(results[0]);

      if (accounts.isNotEmpty) {
        final activeLogin = results[1];
        if (activeLogin == _kAnonymousLogin) {
          // Explicit anonymous choice: stay logged out, keep the registry.
          _clearActive();
          logDebug(
            '[account] load anonymous queue=${queuedMs}ms reads=${readMs}ms total=${sw.elapsedMilliseconds}ms',
            persist: false,
          );
          return;
        }
        var active = (activeLogin != null && activeLogin.isNotEmpty) ? _byLogin(activeLogin) : null;
        active ??= accounts.first;
        _applyAccount(active);
        logDebug(
          '[account] load queue=${queuedMs}ms reads=${readMs}ms decode+apply=${sw.elapsedMilliseconds - queuedMs - readMs}ms total=${sw.elapsedMilliseconds}ms accounts=${accounts.length}',
          persist: false,
        );
        return;
      }

      // Apply pending credential if waiting for user lookup.
      if (accessToken == null) {
        final pending = results[2];
        if (pending != null && pending.isNotEmpty) {
          accessToken = pending;
          login = null;
          userId = null;
        }
      }
      logDebug(
        '[account] load no-accounts queue=${queuedMs}ms reads=${readMs}ms total=${sw.elapsedMilliseconds}ms',
        persist: false,
      );
    } finally {
      // A failed read still starts the shell, so the pipeline must not wait
      // on it: every path reports ready and announces the loaded identity.
      _loaded = true;
      if (!_ready.isCompleted) _ready.complete();
      notifyListeners();
    }
  }

  /// Web session captured with a login, held until [setUser] names its
  /// account.
  String? _pendingCookies;

  void setCredentials({required String accessToken, String? webCookies}) {
    this.accessToken = accessToken;
    _pendingCookies = webCookies;
    // New credentials may belong to a different account; drop cached user.
    login = null;
    userId = null;
    profileImageUrl = null;
    _activeExpired = false;
    _scopeStale = false;
    // Persist as pending until setUser resolves the account identity.
    _writeKey(_kPendingToken, accessToken);
    notifyListeners();
  }

  /// Resolves Helix identity for the active account. Stale results (from a
  /// different token) are discarded to prevent registry corruption.
  void setUser(String? login, String? userId, {String? profileImageUrl, String? resolvedWithToken}) {
    if (resolvedWithToken != null && resolvedWithToken != accessToken) return;
    this.login = login;
    this.userId = userId;
    this.profileImageUrl = profileImageUrl;
    final token = accessToken;
    if (login == null || token == null) {
      notifyListeners();
      return;
    }
    final existing = _byLogin(login);
    final cookies = _pendingCookies ?? existing?.webCookies;
    _pendingCookies = null;
    final account = TwitchAccount(
      login: login,
      userId: userId,
      accessToken: token,
      profileImageUrl: profileImageUrl,
      expired: _activeExpired,
      webCookies: cookies,
    );
    final changed =
        existing == null ||
        existing.userId != userId ||
        existing.accessToken != token ||
        existing.profileImageUrl != profileImageUrl ||
        existing.expired != _activeExpired ||
        existing.webCookies != cookies;
    if (existing != null) {
      accounts[accounts.indexOf(existing)] = account;
    } else {
      accounts.add(account);
    }
    _deleteKey(_kPendingToken);
    if (changed) {
      _saveAccounts();
      _writeKey(_kActiveLogin, login);
      notifyListeners();
    }
  }

  /// Replaces [login]'s saved web session with the live jar, so switching
  /// away keeps the current session instead of the one captured at login.
  /// Silent: the identity did not change.
  Future<void> setWebCookies(String login, String cookies) async {
    final account = _byLogin(login);
    if (account == null || account.webCookies == cookies) return;
    accounts[accounts.indexOf(account)] = account.copyWith(webCookies: cookies);
    await _saveAccounts();
  }

  /// Drops [login]'s saved web session once a login proved it belongs to
  /// another account. The next re-login starts without it.
  Future<void> clearWebCookies(String login) async {
    final account = _byLogin(login);
    if (account == null || account.webCookies == null) return;
    accounts[accounts.indexOf(account)] = account.copyWith(clearWebCookies: true);
    await _saveAccounts();
  }

  /// Marks the active grant stale (predates requiredScopes). The verdict
  /// belongs to the current token; cleared on credential/account change.
  /// Memory-only; validation recomputes it.
  void markScopeStale() {
    if (_scopeStale) return;
    _scopeStale = true;
    notifyListeners();
  }

  /// Marks the token expired. Persists in registry for the UI; cleared by
  /// [setCredentials] / [setUser].
  void markActiveExpired() {
    if (_activeExpired) return;
    _activeExpired = true;
    final current = login;
    if (current != null) {
      final idx = accounts.indexWhere((a) => a.login.toLowerCase() == current.toLowerCase());
      if (idx >= 0) {
        accounts[idx] = accounts[idx].copyWith(expired: true);
        _saveAccounts();
      }
    }
    notifyListeners();
  }

  Future<void> switchTo(String login) async {
    final sw = Stopwatch()..start();
    final account = _byLogin(login);
    if (account == null) return;
    if (account.login.toLowerCase() == this.login?.toLowerCase()) {
      // Already active: no writes and no fanout. Still await the queue so
      // earlier saves land before this returns, as before.
      await _storageQueue;
      logDebug('[account] switchTo $login already-active queue=${sw.elapsedMilliseconds}ms', persist: false);
      return;
    }
    // The UI and pipeline move on the notify below; the save lands after.
    // A failed save restores the snapshot instead of leaving the display
    // ahead of the store.
    final prev = _IdentitySnapshot.of(this);
    final token = account.accessToken;
    _applyAccount(account);
    _scopeStale = false;
    notifyListeners();
    try {
      await Future.wait([_writeKey(_kActiveLogin, login), _deleteKey(_kPendingToken)]);
      logDebug('[account] switchTo $login save=${sw.elapsedMilliseconds}ms', persist: false);
    } catch (e) {
      // A newer switch superseded this one; its own save covers the store.
      if (accessToken != token) {
        logDebug('[TwitchAuth] superseded switch save failed: $e');
        return;
      }
      logDebug('[TwitchAuth] account switch save failed, reverting: $e');
      await _revertSwitch(prev);
      rethrow;
    }
  }

  /// Deselects the active account without deleting saved credentials.
  Future<void> switchToAnonymous() async {
    if (accessToken == null) return;
    final prev = _IdentitySnapshot.of(this);
    _clearActive();
    notifyListeners();
    try {
      await _deleteKey(_kPendingToken);
      await _writeKey(_kActiveLogin, _kAnonymousLogin);
    } catch (e) {
      // A newer credential superseded this switch; its save covers the store.
      if (accessToken != null) {
        logDebug('[TwitchAuth] superseded anonymous switch save failed: $e');
        return;
      }
      logDebug('[TwitchAuth] anonymous switch save failed, reverting: $e');
      await _revertSwitch(prev);
      rethrow;
    }
  }

  /// Restores [prev] after its save failed: repairs the stored active
  /// pointer best-effort, then re-applies in memory and notifies.
  Future<void> _revertSwitch(_IdentitySnapshot prev) async {
    try {
      await _writeKey(_kActiveLogin, prev.login ?? _kAnonymousLogin);
      if (prev.accessToken != null && prev.login == null) {
        await _writeKey(_kPendingToken, prev.accessToken!);
      }
    } catch (e) {
      logDebug('[TwitchAuth] switch revert save failed: $e');
    }
    prev.applyTo(this);
    notifyListeners();
  }

  Future<void> removeAccount(String login) async {
    final sw = Stopwatch()..start();
    final wasActive = login.toLowerCase() == this.login?.toLowerCase();
    accounts.removeWhere((account) => account.login.toLowerCase() == login.toLowerCase());
    if (accounts.isEmpty) {
      _clearActive();
      await _writeKey(_kAccounts, '[]');
      await _deleteKey(_kActiveLogin);
      await _deleteKey(_kPendingToken);
    } else {
      if (wasActive) {
        // Fall back to the first remaining account.
        _applyAccount(accounts.first);
        _scopeStale = false;
        await Future.wait([_writeKey(_kActiveLogin, accounts.first.login), _deleteKey(_kPendingToken)]);
      }
      await _saveAccounts();
    }
    notifyListeners();
    logDebug('[account] removeAccount $login total=${sw.elapsedMilliseconds}ms', persist: false);
  }

  /// Disconnects the active account, or cancels a pending login.
  Future<void> clear() async {
    final current = login;
    if (current != null) {
      await removeAccount(current);
      return;
    }
    _clearActive();
    await Future.wait([
      _deleteKey(_kPendingToken),
      if (accounts.isEmpty) ...[
        _writeKey(_kAccounts, '[]'),
        _deleteKey(_kActiveLogin),
      ] else
        _writeKey(_kActiveLogin, _kAnonymousLogin),
    ]);
    notifyListeners();
  }
}
