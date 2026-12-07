// Renders the live app to PNGs for the store listing, not for asserting.
// Run: flutter test test/render/store_render.dart
// Output: build/render/store/*.png (1080x2340, real Roboto and Material icons).
// Chat lines are placeholders; swap the [chat] table for real captures.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:package_info_plus/package_info_plus.dart';

import '../widgets/widget_test_harness.dart';

Future<void> _loadFonts() async {
  final root =
      Platform.environment['FLUTTER_ROOT'] ?? File(Platform.resolvedExecutable).parent.parent.parent.parent.parent.path;
  final dir = '$root/bin/cache/artifacts/material_fonts';
  final roboto = FontLoader('Roboto');
  for (final w in ['Regular', 'Medium', 'Bold', 'Light']) {
    roboto.addFont(File('$dir/Roboto-$w.ttf').readAsBytes().then(ByteData.sublistView));
  }
  await roboto.load();
  final icons = FontLoader('MaterialIcons')
    ..addFont(File('$dir/MaterialIcons-Regular.otf').readAsBytes().then(ByteData.sublistView));
  await icons.load();
}

Future<void> _shot(WidgetTester tester, String name, {Duration settle = const Duration(milliseconds: 400)}) async {
  if (settle > Duration.zero) await tester.pump(settle);
  final element = tester.binding.rootElement!;
  await tester.runAsync(() async {
    final image = await captureImage(element);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final out = File('build/render/store/$name.png');
    await out.create(recursive: true);
    await out.writeAsBytes(bytes!.buffer.asUint8List());
  });
}

/// Placeholder chat per scene, one row per message. Swap in real captures.
const chat = [
  ('Mossbeard', '#E05A9B', 'that was so clean'),
  ('pixelwren', '#4FB3FF', 'what game is this?'),
  ('Tallgrass', '#7CD67C', 'no way she hits that first try'),
  ('quietfox', '#F2A93B', 'LMAO'),
  ('Embervale', '#B98CFF', 'chat is moving fast today'),
  ('Mossbeard', '#E05A9B', '@pixelwren it says in the title'),
  ('nightkite', '#FF6F61', 'gg'),
  ('Driftwood', '#5FD3C4', 'first time here, the vibes are great'),
  ('pixelwren', '#4FB3FF', 'oh lol thanks'),
  ('Tallgrass', '#7CD67C', 'clip that'),
  ('Saltmarsh', '#FFD166', 'hi chat'),
  ('quietfox', '#F2A93B', 'the music in this level is so good'),
];

void _feedChat(FakeIrcReadService read, String channel, List lines) {
  for (final (i, (name, color, text)) in lines.indexed) {
    final login = name.toLowerCase();
    read.emitMessage(
      TwitchMessage(login: login, displayName: name, color: color, text: text, channel: channel, messageId: 'm$i'),
    );
  }
}

/// Holds [channel]'s tab, then picks the lower pane from the stock menu.
Future<void> _splitByMenu(WidgetTester tester, String channel) async {
  await tester.longPress(find.text(channel));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Split bottom'));
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(_loadFonts);
  setUp(() {
    WidgetsApp.debugAllowBannerOverride = false;
    HomeScreen.disableJoinSpinner = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      const EventChannel('dev.fluttercommunity.plus/connectivity_status'),
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    PackageInfo.setMockInitialValues(
      appName: 'ermchat',
      packageName: 'ermchat',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
  });

  /// Boots the app with [channels] live and [chat] flowing into the last one.
  Future<FakeIrcReadService> boot(
    WidgetTester tester,
    Map<String, Object> prefs, {
    List<String> channels = const ['vedal987', 'camila'],
  }) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 2.625;
    tester.view.viewInsets = FakeViewPadding.zero;
    tester.view.viewPadding = const FakeViewPadding(top: 96, bottom: 63);
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({'access_token': 'test_token', 'themeMode': 'dark', ...prefs});
    FlutterSecureStorage.setMockInitialValues({
      'accounts': '[{"login":"me","user_id":"42","access_token":"test_token"}]',
      'active_login': 'me',
    });
    final irc = FakeIrcService();
    final read = FakeIrcReadService();
    await tester.pumpWidget(
      TwitchChatApp(
        key: UniqueKey(),
        eventSubService: FakeEventSubService(),
        recentMessagesService: FakeRecentMessagesService(),
        ircService: irc,
        ircReadService: read,
      ),
    );
    await tester.pump();
    for (final channel in channels) {
      await tester.tap(find.byTooltip('Add channels').first);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, channel);
      await tester.tap(find.text('Add', skipOffstage: false));
      await tester.pumpAndSettle();
      irc.triggerConnect();
      read.triggerConnect();
      irc.triggerJoin(channel);
      read.triggerJoin(channel);
      await tester.pump(const Duration(milliseconds: 600));
    }
    _feedChat(read, channels.last, chat);
    await tester.pump(const Duration(milliseconds: 600));
    return read;
  }

  final scenarios = <String, Map<String, Object>>{
    'dark': {},
    'dark_compact_glass': {'layout_density': 'compact', 'liquid_glass': true},
    'light': {'themeMode': 'light'},
  };
  for (final MapEntry(key: name, value: prefs) in scenarios.entries) {
    testWidgets('render store $name', (tester) async {
      await boot(tester, prefs);
      await _shot(tester, name);
      await tester.pump(const Duration(seconds: 30));
    });
  }

  testWidgets('render store dark_split', (tester) async {
    final read = await boot(tester, {});
    await _splitByMenu(tester, 'camila');
    _feedChat(read, 'vedal987', chat);
    await tester.pump(const Duration(milliseconds: 600));
    await _shot(tester, 'dark_split');
    await tester.pump(const Duration(seconds: 30));
  });
}
