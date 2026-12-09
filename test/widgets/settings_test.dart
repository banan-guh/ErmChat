import 'package:http/http.dart' as http;
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import 'widget_test_harness.dart';

/// Records the shared WebView jar calls and serves [_liveJar] as its content.
class _FakeCookieJar extends PlatformWebViewCookieManager {
  _FakeCookieJar(super.params) : super.implementation();

  @override
  Future<List<WebViewCookie>> getCookies(Uri url) async {
    _jarCalls.add('get ${url.host}');
    final jar = _liveJar;
    if (jar == null) return const [];
    final at = jar.indexOf('=');
    return [WebViewCookie(name: jar.substring(0, at), value: jar.substring(at + 1), domain: '.twitch.tv')];
  }

  @override
  Future<bool> clearCookies() async {
    _jarCalls.add('clear');
    return true;
  }

  @override
  Future<void> setCookie(WebViewCookie cookie) async {
    _jarCalls.add('set ${cookie.name}=${cookie.value}');
  }
}

class _FakeWebViewPlatform extends WebViewPlatform {
  @override
  PlatformWebViewCookieManager createPlatformCookieManager(PlatformWebViewCookieManagerCreationParams params) =>
      _FakeCookieJar(params);
}

final _jarCalls = <String>[];
String? _liveJar;

/// Secure storage whose writes always fail, for the failed-switch test.
/// Reads see nothing; deletes succeed.
class _FailingWriteStorage extends FlutterSecureStorage {
  const _FailingWriteStorage();

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) {
    throw StateError('no storage');
  }

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => null;

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {}
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    // Tests keep the app in a disconnected (never "online") state, so the join
    // button's loading spinner would spin forever and block the "+". Disable it
    // for the suite; the behavior itself is exercised in the real app.
    HomeScreen.disableJoinSpinner = true;
  });

  group('Settings screen', () {
    testWidgets('Emote cache size evicts on zero', (WidgetTester tester) async {
      {
        SharedPreferences.setMockInitialValues({'emote_fetch_auto': EmoteFetchAutoMode.off.index});
        final repo = FakeCacheRepo();
        final t = DateTime(2026, 1, 1, 12);
        repo.seed([
          CacheObject('https://example.com/a.png', id: 1, relativePath: 'a.png', validTill: DateTime(2030), touched: t),
          CacheObject(
            'https://example.com/b.png',
            id: 2,
            relativePath: 'b.png',
            validTill: DateTime(2030),
            touched: t.add(const Duration(hours: 1)),
          ),
          CacheObject(
            'https://example.com/c.png',
            id: 3,
            relativePath: 'c.png',
            validTill: DateTime(2030),
            touched: t.add(const Duration(hours: 2)),
          ),
        ]);
        final manager = EmoteCacheManager.forTesting(Config('test', repo: repo, fileSystem: MemoryCacheSystem()));

        await tester.pumpWidget(
          MaterialApp(
            key: UniqueKey(),
            home: EmotesSettingsScreen(images: EmoteImages(cacheManager: manager)),
          ),
        );
        await tester.pump();
        await tester.pump();
        // The Animation section pushes the cache rows below the fold.
        await tester.scrollUntilVisible(
          find.byKey(const Key('emote_cache_slider')),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pump();

        final slider = tester.widget<Slider>(find.byKey(const Key('emote_cache_slider')));
        slider.onChanged!(0);
        await tester.pump();

        await tester.tap(find.byKey(const Key('emote_cache_apply')));
        await tester.pump();
        await tester.pump();

        expect(repo.keys, isEmpty);

        // Let the cache store's one-shot cleanup timer fire so the test ends
        // without pending timers.
        await tester.pump(const Duration(seconds: 10));
      }
    });
  });

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    WebViewPlatform.instance = _FakeWebViewPlatform();
    _liveJar = null;
    _jarCalls.clear();
  });

  Widget wrapAccountScreen(TwitchAuth auth) {
    return MaterialApp(
      key: UniqueKey(),
      home: AccountScreen(twitchAuth: auth),
    );
  }

  TwitchAuth twoAccounts() {
    final auth = TwitchAuth();
    auth.setCredentials(accessToken: 'token_a');
    auth.setUser('alice', '111', profileImageUrl: 'https://example.com/a.png');
    auth.setCredentials(accessToken: 'token_b');
    auth.setUser('bob', '222');
    return auth;
  }

  Future<void> driveReLogin(
    WidgetTester tester, {
    required void Function(TwitchAuth auth) mark,
    required int validateStatus,
    required String validateBody,
    required String token,
    String? webCookies,
    required bool expectSuccess,
    String? expectMessage,
    bool expectCookiesCleared = false,
  }) async {
    final auth = TwitchAuth();
    auth.setCredentials(accessToken: 'old-token', webCookies: webCookies);
    auth.setUser('alice', '111');
    mark(auth);
    var calls = 0;
    final api = TwitchApi(
      client: MockClient((request) async {
        if (request.url.host == 'id.twitch.tv') {
          return http.Response(validateBody, validateStatus);
        }
        return http.Response('{"data":[{"id":"111","login":"alice","display_name":"Alice"}]}', 200);
      }),
    );
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        home: AccountScreen(
          twitchAuth: auth,
          twitchApi: api,
          oAuthStarter: () async {
            calls++;
            return token;
          },
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Log in again', skipOffstage: false), findsOneWidget);
    await tester.tap(find.text('Log in again', skipOffstage: false));
    await tester.pumpAndSettle();
    expect(calls, 1);
    if (expectSuccess) {
      expect(auth.accessToken, token);
      expect(auth.isActiveExpired, isFalse);
      expect(auth.scopeStale, isFalse);
    } else {
      expect(auth.accessToken, 'old-token', reason: 'rejected token was committed');
      expect(find.textContaining(expectMessage!, skipOffstage: false), findsOneWidget);
      if (expectCookiesCleared) {
        expect(auth.activeAccount?.webCookies, isNull, reason: 'the crossed session was kept');
      }
    }
  }

  testWidgets('a switch notifies before it touches the cookie jar', (tester) async {
    final auth = TwitchAuth();
    auth.setCredentials(accessToken: 'token_a', webCookies: 'auth-token=alice_saved');
    auth.setUser('alice', '111');
    auth.setCredentials(accessToken: 'token_b', webCookies: 'auth-token=bob_saved');
    auth.setUser('bob', '222');
    _liveJar = 'auth-token=bob_live';

    var notifies = 0;
    var jarCallsAtNotify = -1;
    auth.addListener(() {
      notifies++;
      jarCallsAtNotify = _jarCalls.length;
    });

    await tester.pumpWidget(wrapAccountScreen(auth));
    await tester.pump();
    _jarCalls.clear();
    notifies = 0;

    await tester.tap(find.text('alice', skipOffstage: false));
    // The switch painted nothing yet, but it must have notified with the jar
    // untouched: the cookie work waits for the frame.
    expect(notifies, 1, reason: 'the switch did not notify synchronously');
    expect(jarCallsAtNotify, 0, reason: 'the jar was read before the switch notified');
    expect(_jarCalls, isEmpty, reason: 'the jar was read before the switch frame');

    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(auth.login, 'alice');
    expect(
      auth.accounts.firstWhere((a) => a.login == 'bob').webCookies,
      'auth-token=bob_live',
      reason: 'the live jar was not saved to the leaving account',
    );
    expect(
      auth.accounts.firstWhere((a) => a.login == 'alice').webCookies,
      'auth-token=alice_saved',
      reason: 'the captured jar was saved to the new account',
    );
    expect(_jarCalls, contains('set auth-token=alice_saved'));
  });

  testWidgets('saved and anonymous account switches preserve isolation', (WidgetTester tester) async {
    final auth = twoAccounts();
    await tester.pumpWidget(wrapAccountScreen(auth));
    await tester.pump();
    expect(auth.login, 'bob');

    // Re-tapping the active account is a no-op: no jar reads or swaps.
    await tester.tap(find.text('bob', skipOffstage: false));
    await tester.pump();
    await tester.pump();
    expect(_jarCalls, isEmpty, reason: 'an active-account tap touched the jar');

    await tester.tap(find.text('alice', skipOffstage: false));
    await tester.pump();
    await tester.pump();
    expect(auth.login, 'alice');
    expect(auth.accessToken, 'token_a');

    await auth.switchTo('bob');
    await tester.pump();
    expect(auth.login, 'bob');
    expect(find.text('Anonymous', skipOffstage: false), findsOneWidget);
    expect(find.text('Active', skipOffstage: false), findsOneWidget);

    await tester.tap(find.text('Anonymous', skipOffstage: false));
    await tester.pump();
    await tester.pump();
    expect(auth.isAnonymous, isTrue);
    expect(auth.accessToken, isNull);
    // The registry is kept, so switching back restores the token.
    expect(auth.accounts.length, 2);
    expect(find.text('Active', skipOffstage: false), findsOneWidget);
    expect(find.text('Log in', skipOffstage: false), findsOneWidget);

    await tester.tap(find.text('alice', skipOffstage: false));
    await tester.pump();
    await tester.pump();
    expect(auth.login, 'alice');
    expect(auth.accessToken, 'token_a');
  });

  testWidgets('a failed switch save reverts and says so', (tester) async {
    final auth = TwitchAuth(storage: const _FailingWriteStorage());
    auth.accessToken = 'token_a';
    auth.login = 'alice';
    auth.userId = '111';
    auth.accounts = [
      TwitchAccount(login: 'alice', userId: '111', accessToken: 'token_a'),
      TwitchAccount(login: 'bob', userId: '222', accessToken: 'token_b'),
    ];
    await tester.pumpWidget(wrapAccountScreen(auth));
    await tester.pump();

    await tester.tap(find.text('bob', skipOffstage: false));
    await tester.pump();
    await tester.pump();
    expect(auth.login, 'alice', reason: 'failed save restores the account');
    expect(auth.accessToken, 'token_a');
    expect(_jarCalls, isEmpty, reason: 'a failed switch touched the leaving cookie jar');
    expect(find.text('Active', skipOffstage: false), findsOneWidget);
    expect(find.text("Couldn't switch accounts. Reverted.", skipOffstage: false), findsOneWidget);
  });

  testWidgets('re-login commits verified tokens and rejects the rest', (tester) async {
    const verifiedAlice = '{"login":"alice","user_id":"111","expires_in":3600,"scopes":[]}';
    for (final mark in [(TwitchAuth auth) => auth.markScopeStale(), (TwitchAuth auth) => auth.markActiveExpired()]) {
      await driveReLogin(
        tester,
        mark: mark,
        validateStatus: 200,
        validateBody: verifiedAlice,
        token: 'new-token',
        expectSuccess: true,
      );
    }
    // A silent redirect came back as bob, not the account being re-logged.
    await driveReLogin(
      tester,
      mark: (TwitchAuth auth) => auth.markActiveExpired(),
      validateStatus: 200,
      validateBody: '{"login":"bob","user_id":"222","expires_in":3600,"scopes":[]}',
      token: 'wrong-token',
      webCookies: 'auth-token=a',
      expectSuccess: false,
      expectMessage: 'signed in as bob',
      expectCookiesCleared: true,
    );
    await driveReLogin(
      tester,
      mark: (TwitchAuth auth) => auth.markActiveExpired(),
      validateStatus: 503,
      validateBody: 'unavailable',
      token: 'unverified-token',
      expectSuccess: false,
      expectMessage: "Couldn't verify",
    );
  });

  testWidgets('a slow identity lookup cannot name the old account', (tester) async {
    final auth = TwitchAuth();
    auth.setCredentials(accessToken: 'token_a');
    auth.setUser('alice', '111');
    final pending = Completer<http.Response>();
    final api = TwitchApi(
      client: MockClient((request) async {
        if (request.url.path == '/helix/users') return pending.future;
        return http.Response('{}', 200);
      }),
    );
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        home: AccountScreen(twitchAuth: auth, twitchApi: api),
      ),
    );
    await tester.pump();
    expect(find.text('Connected as alice', skipOffstage: false), findsOneWidget);

    // A new credential lands while the old lookup is still in flight.
    auth.setCredentials(accessToken: 'token_b');
    await tester.pump();
    pending.complete(http.Response('{"data":[{"id":"111","login":"alice"}]}', 200));
    await tester.pump();

    expect(
      find.text('Connected as alice', skipOffstage: false),
      findsNothing,
      reason: 'a lookup for the replaced token named the old account',
    );
    expect(find.text('Connected', skipOffstage: false), findsOneWidget);
    expect(auth.login, isNull, reason: 'the stale lookup was applied to the active account');
  });

  testWidgets('Disconnect asks for confirmation and falls back to login', (WidgetTester tester) async {
    {
      final auth = twoAccounts();
      await tester.pumpWidget(wrapAccountScreen(auth));
      await tester.pump();

      await tester.tap(find.text('Disconnect', skipOffstage: false));
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.text('Remove', skipOffstage: false));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(auth.accounts.length, 1);
      expect(auth.accounts.single.login, 'alice');
      expect(find.text('bob'), findsNothing);
    }
    {
      final auth = TwitchAuth();
      auth.setCredentials(accessToken: 'token_a');
      auth.setUser('alice', '111');
      await tester.pumpWidget(wrapAccountScreen(auth));
      await tester.pump();

      await tester.tap(find.text('Disconnect', skipOffstage: false));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      await tester.tap(find.text('Remove', skipOffstage: false));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();

      expect(auth.accounts, isEmpty);
      expect(find.text('Log in', skipOffstage: false), findsOneWidget);
    }
  });
}
