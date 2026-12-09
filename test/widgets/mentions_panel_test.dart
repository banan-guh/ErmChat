import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/client/session.dart';
import 'package:ermchat/composer/composer_controller.dart';
import 'package:ermchat/l10n/app_localizations.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/panels/mentions.dart';
import 'package:ermchat/services/archive_reader.dart';
import 'package:ermchat/services/archive_store.dart';
import 'package:ermchat/services/chat_connection_manager.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/services/ping_manager.dart';
import 'package:ermchat/services/third_party_badge_service.dart';
import 'package:ermchat/services/twitch_auth.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/sheets/message_menu.dart';
import 'package:ermchat/sheets/user_sheet.dart';
import 'package:ermchat/widgets/message_builder.dart';
import 'package:ermchat/widgets/panel_manager.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

mixin _Unimplemented {
  @override
  Never noSuchMethod(Invocation invocation) => throw UnimplementedError('$runtimeType.${invocation.memberName}');
}

class _FakeConn with _Unimplemented implements ChatConnectionManager {}

class _FakeAuth with _Unimplemented implements TwitchAuth {}

class _FakeComposer implements ComposerController {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeUserSheets implements UserSheets {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Counts archive searches, so a closed panel opening one shows up.
class _CountingArchive extends ArchiveReader {
  _CountingArchive() : super(Future<ArchiveStore?>.value(null));

  int finds = 0;

  @override
  Future<List<TwitchMessage>> find(
    ArchiveTerms terms,
    bool Function(TwitchMessage m) test, {
    List<String>? channels,
    int limit = 100,
    DateTime? before,
    DateTime? after,
  }) async {
    finds++;
    return const [];
  }
}

void main() {
  testWidgets('a closed mentions panel opens no archive search', (tester) async {
    final chat = Chat();
    addTearDown(chat.dispose);
    final archive = _CountingArchive();
    final dirty = ValueNotifier(0);
    addTearDown(dirty.dispose);
    final panelManager = PanelManager(vsync: const TestVSync(), markDirty: () => dirty.value++, isMounted: () => true);
    addTearDown(panelManager.dispose);
    final tab = TabController(length: 2, vsync: const TestVSync());
    addTearDown(tab.dispose);
    final emotes = EmoteManager();
    addTearDown(emotes.dispose);
    final builder = MessageBuilder(
      emoteSource: emotes,
      badgeService: TwitchBadgeService(),
      thirdPartyBadgeService: ThirdPartyBadgeService(),
      onShowEmoteSheet: (_) {},
    );
    final panels = MentionsPanels(
      panelManager: panelManager,
      chat: chat,
      session: Session(),
      chatConn: _FakeConn(),
      twitchAuth: _FakeAuth(),
      mentionsTab: () => tab,
      composer: _FakeComposer(),
      messageBuilder: builder,
      userSheets: _FakeUserSheets(),
      menus: const MessageMenus(
        findThreadRoot: _noRoot,
        showThreadView: _noThread,
        startReply: _noop,
        canModerate: _never,
        pinMessage: _noContext,
        deleteMessage: _noContext,
      ),
      mentionsChannel: '@mentions',
      isMounted: () => true,
      markDirty: () => dirty.value++,
      maxMessages: () => 100,
      notifyWhisper: (_) {},
      showTimestamps: () => false,
      timestampFormat: () => 'HH:mm',
      chatFontSize: () => 14,
      checkeredMessages: () => false,
      highlightOpacity: () => 0.6,
      lineSeparator: () => false,
      sharedChatMode: () => 'spotlight',
      copyMessage: (_) {},
      goToMessage: (_) {},
      namePaintService: () => null,
      pingManager: PingManager(),
      archiveReader: archive,
    );
    addTearDown(panels.dispose);

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ValueListenableBuilder<int>(
            valueListenable: dirty,
            builder: (context, _, _) => panels.mentionsPanel(context, overlaySheet: _sheet, closePanel: () {}),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(archive.finds, 0, reason: 'a closed panel must not search the archive');

    await panels.showMentionsView();
    await tester.pump();
    await tester.pump();
    expect(archive.finds, greaterThan(0), reason: 'the first open attaches the archive page');
  });
}

Widget _sheet({
  required bool offstage,
  required ValueNotifier<double> ratio,
  required Widget header,
  required Widget body,
}) => Column(
  children: [
    header,
    Expanded(child: body),
  ],
);

TwitchMessage? _noRoot(TwitchMessage msg) => null;
Future<void> _noThread(TwitchMessage root) async {}
void _noop(TwitchMessage msg) {}
bool _never(TwitchMessage msg) => false;
void _noContext(BuildContext context, TwitchMessage msg) {}
