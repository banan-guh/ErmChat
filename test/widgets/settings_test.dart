import 'package:ermchat/util/prefs.dart';
import 'package:http/http.dart' as http;

import 'widget_test_harness.dart';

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
    testWidgets('Channel settings reorder moves rows', (tester) async {
      SharedPreferences.setMockInitialValues({});
      List<String>? reordered;

      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          home: ChannelSettingsScreen(
            channelNotifier: ValueNotifier(['a', 'b', 'c']),
            onReorderChannels: (channels) => reordered = channels,
          ),
        ),
      );
      await tester.pump();

      final gesture = await tester.startGesture(
        tester.getCenter(find.text('a', skipOffstage: false)),
      );
      await tester.pump(const Duration(milliseconds: 700));
      // Drag down by more than one row height to trigger reorder.
      final rowHeight = tester
          .getSize(find.text('a', skipOffstage: false))
          .height;
      await gesture.moveBy(Offset(0, rowHeight * 2));
      await tester.pump();
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 300));

      expect(reordered, isNotNull, reason: 'reorder reports the new order');
      expect(
        reordered,
        isNot(equals(['a', 'b', 'c'])),
        reason: 'reorder moves the dragged row',
      );
    });

    testWidgets('Channel settings join parses entries', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final added = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          home: ChannelSettingsScreen(
            channelNotifier: ValueNotifier([]),
            onAddChannel: added.add,
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('Add channels', skipOffstage: false));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('Add channels', skipOffstage: false), findsWidgets);
      expect(find.text('Cancel', skipOffstage: false), findsOneWidget);
      expect(find.text('Add', skipOffstage: false), findsOneWidget);

      await tester.enterText(
        find.byType(TextField).last,
        'newchannel, second channel',
      );
      await tester.tap(find.text('Add', skipOffstage: false).last);
      await tester.pump(const Duration(milliseconds: 500));

      expect(added, [
        'newchannel',
        'second',
        'channel',
      ], reason: 'join splits comma and space separated entries');
    });

    testWidgets('Channel settings join enforces the cap', (tester) async {
      SharedPreferences.setMockInitialValues({});
      String? addedChannel;
      final channels = List.generate(kMaxChannels, (i) => 'ch$i');
      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          home: ChannelSettingsScreen(
            channelNotifier: ValueNotifier(channels),
            onAddChannel: (ch) => addedChannel = ch,
          ),
        ),
      );
      await tester.pump();

      // The Join button sits below the capped list, so it starts offstage.
      // Jump straight to the bottom in one drag instead of stepping
      // through every row.
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -5000));
      await tester.pump(const Duration(milliseconds: 800));

      // At the cap the Add channels button is disabled, so tapping it opens no
      // dialog and never fires onAddChannel.
      final joinFinder = find.text('Add channels', skipOffstage: false);
      expect(joinFinder, findsOneWidget, reason: 'cap keeps the join row');
      expect(
        tester
            .widget<OutlinedButton>(
              find.widgetWithText(
                OutlinedButton,
                'Add channels',
                skipOffstage: false,
              ),
            )
            .onPressed,
        isNull,
        reason: 'cap disables the join button',
      );
      await tester.tap(joinFinder, warnIfMissed: false);
      await tester.pump();
      expect(addedChannel, isNull, reason: 'cap never fires onAddChannel');
      expect(
        find.text('Cancel', skipOffstage: false),
        findsNothing,
        reason: 'cap opens no join dialog',
      );
    });

    testWidgets('Emote cache size applies only on apply and evicts on zero', (
      WidgetTester tester,
    ) async {
      {
        SharedPreferences.setMockInitialValues({});
        await Prefs.load();
        int? applied;

        await tester.pumpWidget(
          MaterialApp(
            key: UniqueKey(),
            home: EmotesSettingsScreen(
              onEmoteCacheMaxChanged: (value) => applied = value,
            ),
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

        final slider = tester.widget<Slider>(
          find.byKey(const Key('emote_cache_slider')),
        );
        slider.onChanged!(200.0);
        await tester.pump();

        expect(applied, isNull);
        var prefs = await SharedPreferences.getInstance();
        expect(prefs.getInt('emote_cache_mb'), isNull);
        // Rough estimate extrapolates from the fallback average when empty.
        expect(
          find.text('200 MB (~5120 emotes)', skipOffstage: false),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('emote_cache_apply')));
        await tester.pump();
        await tester.pump();

        expect(applied, 200);
        prefs = await SharedPreferences.getInstance();
        expect(prefs.getInt('emote_cache_mb'), 200);
      }
      {
        SharedPreferences.setMockInitialValues({
          'emote_fetch_auto': EmoteFetchAutoMode.off.index,
        });
        final repo = FakeCacheRepo();
        final t = DateTime(2026, 1, 1, 12);
        repo.seed([
          CacheObject(
            'https://example.com/a.png',
            id: 1,
            relativePath: 'a.png',
            validTill: DateTime(2030),
            touched: t,
          ),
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
        final manager = EmoteCacheManager.forTesting(
          Config('test', repo: repo, fileSystem: MemoryCacheSystem()),
        );

        await tester.pumpWidget(
          MaterialApp(
            key: UniqueKey(),
            home: EmotesSettingsScreen(
              images: EmoteImages(cacheManager: manager),
            ),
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

        final slider = tester.widget<Slider>(
          find.byKey(const Key('emote_cache_slider')),
        );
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

  Future<void> expectReLogin(
    WidgetTester tester,
    void Function(TwitchAuth auth) mark,
  ) async {
    final auth = TwitchAuth();
    auth.setCredentials(accessToken: 'old-token');
    auth.setUser('alice', '111');
    mark(auth);
    var calls = 0;
    final api = TwitchApi(
      client: MockClient((request) async {
        if (request.url.host == 'id.twitch.tv') {
          return http.Response(
            '{"login":"alice","user_id":"111","expires_in":3600,"scopes":[]}',
            200,
          );
        }
        return http.Response(
          '{"data":[{"id":"111","login":"alice","display_name":"Alice"}]}',
          200,
        );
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
            return 'new-token';
          },
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Log in again', skipOffstage: false), findsOneWidget);
    await tester.tap(find.text('Log in again', skipOffstage: false));
    await tester.pump();
    await tester.pump();
    expect(calls, 1);
    expect(auth.accessToken, 'new-token');
    expect(auth.isActiveExpired, isFalse);
    expect(auth.scopeStale, isFalse);
  }

  testWidgets('saved and anonymous account switches preserve isolation', (
    WidgetTester tester,
  ) async {
    final auth = twoAccounts();
    await tester.pumpWidget(wrapAccountScreen(auth));
    await tester.pump();
    expect(auth.login, 'bob');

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
    expect(find.byIcon(Icons.check), findsOneWidget);

    await tester.tap(find.text('Anonymous', skipOffstage: false));
    await tester.pump();
    await tester.pump();
    expect(auth.isAnonymous, isTrue);
    expect(auth.accessToken, isNull);
    // The registry is kept, so switching back restores the token.
    expect(auth.accounts.length, 2);
    expect(find.text('Active', skipOffstage: false), findsOneWidget);
    expect(find.byIcon(Icons.check), findsOneWidget);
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
    expect(find.text('Active', skipOffstage: false), findsOneWidget);
    expect(
      find.text("Couldn't switch accounts. Reverted.", skipOffstage: false),
      findsOneWidget,
    );
  });

  testWidgets('stale scopes and expired tokens offer a one-tap re-login', (
    tester,
  ) async {
    for (final mark in [
      (TwitchAuth auth) => auth.markScopeStale(),
      (TwitchAuth auth) => auth.markActiveExpired(),
    ]) {
      await expectReLogin(tester, mark);
    }
  });

  testWidgets('a re-login as another account is rejected', (tester) async {
    final auth = TwitchAuth();
    auth.setCredentials(accessToken: 'old-token', webCookies: 'auth-token=a');
    auth.setUser('alice', '111');
    auth.markActiveExpired();
    final api = TwitchApi(
      client: MockClient((request) async {
        // A silent redirect came back as bob, not the account being re-logged.
        if (request.url.host == 'id.twitch.tv') {
          return http.Response(
            '{"login":"bob","user_id":"222","expires_in":3600,"scopes":[]}',
            200,
          );
        }
        return http.Response(
          '{"data":[{"id":"111","login":"alice","display_name":"Alice"}]}',
          200,
        );
      }),
    );
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        home: AccountScreen(
          twitchAuth: auth,
          twitchApi: api,
          oAuthStarter: () async => 'wrong-token',
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Log in again', skipOffstage: false));
    await tester.pumpAndSettle();
    expect(auth.accessToken, 'old-token', reason: 'wrong token was committed');
    expect(
      auth.activeAccount?.webCookies,
      isNull,
      reason: 'the crossed session was kept',
    );
    expect(
      find.textContaining('signed in as bob', skipOffstage: false),
      findsOneWidget,
    );
  });

  testWidgets('a re-login that cannot be verified is rejected', (tester) async {
    final auth = TwitchAuth();
    auth.setCredentials(accessToken: 'old-token');
    auth.setUser('alice', '111');
    auth.markActiveExpired();
    final api = TwitchApi(
      client: MockClient((request) async {
        if (request.url.host == 'id.twitch.tv') {
          return http.Response('unavailable', 503);
        }
        return http.Response(
          '{"data":[{"id":"111","login":"alice","display_name":"Alice"}]}',
          200,
        );
      }),
    );
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        home: AccountScreen(
          twitchAuth: auth,
          twitchApi: api,
          oAuthStarter: () async => 'unverified-token',
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Log in again', skipOffstage: false));
    await tester.pumpAndSettle();
    expect(auth.accessToken, 'old-token', reason: 'unverified token committed');
    expect(
      find.textContaining("Couldn't verify", skipOffstage: false),
      findsOneWidget,
    );
  });

  testWidgets('Disconnect asks for confirmation and falls back to login', (
    WidgetTester tester,
  ) async {
    {
      final auth = twoAccounts();
      await tester.pumpWidget(wrapAccountScreen(auth));
      await tester.pump();

      await tester.tap(find.text('Disconnect', skipOffstage: false));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Remove account?', skipOffstage: false), findsOneWidget);
      expect(
        find.text('Are you sure you want to remove @bob?', skipOffstage: false),
        findsOneWidget,
      );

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
