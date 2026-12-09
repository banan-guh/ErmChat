import 'dart:async';

import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/composer/composer_controller.dart';
import 'package:ermchat/l10n/app_localizations.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/panels/threads.dart';
import 'package:ermchat/services/archive_reader.dart';
import 'package:ermchat/services/archive_store.dart';
import 'package:ermchat/services/saved_threads_store.dart';
import 'package:ermchat/sheets/message_menu.dart';
import 'package:ermchat/sheets/user_sheet.dart';
import 'package:ermchat/widgets/message_builder.dart';
import 'package:ermchat/widgets/panel_manager.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

class _SlowArchive extends ArchiveReader {
  _SlowArchive() : super(Future<ArchiveStore?>.value(null));

  final rows = Completer<List<TwitchMessage>>();

  @override
  Future<List<TwitchMessage>> threadRows(String channel, String rootId) => rows.future;
}

class _RowsArchive extends ArchiveReader {
  _RowsArchive(this.rows, {this.colors = const {}}) : super(Future<ArchiveStore?>.value(null));

  final List<TwitchMessage> rows;

  /// Archived name colors by login, as the store reports them.
  final Map<String, String> colors;

  /// Color lookups, so a real root row costs none.
  var colorLookups = 0;

  @override
  Future<List<TwitchMessage>> threadRows(String channel, String rootId) async => rows;

  @override
  Future<String?> colorForLogin(String channel, String login) async {
    colorLookups++;
    return colors[login];
  }
}

class _FakeComposer implements ComposerController {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeBuilder implements MessageBuilder {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeUserSheets implements UserSheets {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

TwitchMessage _msg(String id, {String? parent, String? root, String text = '', String? color, String? replyToUser}) =>
    TwitchMessage(
      login: 'x',
      text: text.isEmpty ? id : text,
      messageId: id,
      channel: 'test',
      replyToParentId: parent,
      replyThreadRootId: root,
      replyToUser: replyToUser,
      color: color,
    );

Future<(ThreadPanels, PanelManager)> _panels(Chat chat, ArchiveReader archive) async {
  final panelManager = PanelManager(vsync: const TestVSync(), markDirty: () {}, isMounted: () => true);
  addTearDown(panelManager.dispose);
  final tab = TabController(length: 3, vsync: const TestVSync());
  addTearDown(tab.dispose);
  final panels = ThreadPanels(
    panelManager: panelManager,
    chat: chat,
    threadsTab: () => tab,
    composer: _FakeComposer(),
    messageBuilder: _FakeBuilder(),
    userSheets: _FakeUserSheets(),
    menus: MessageMenus(
      findThreadRoot: (_) => null,
      showThreadView: (_) async {},
      startReply: (_) {},
      canModerate: (_) => false,
      pinMessage: (_, _) {},
      deleteMessage: (_, _) {},
    ),
    selectedChannel: () => 'test',
    isMounted: () => true,
    markDirty: () {},
    switchChannelTo: (_) {},
    showNotice: (_) {},
    showTimestamps: () => false,
    timestampFormat: () => 'HH:mm',
    chatFontSize: () => 14,
    checkeredMessages: () => false,
    highlightOpacity: () => 0.6,
    lineSeparator: () => false,
    sharedChatMode: () => 'spotlight',
    namePaintService: () => null,
    copyMessage: (_) {},
    strings: () => lookupAppLocalizations(const Locale('en')),
    archiveReader: archive,
  );
  addTearDown(panels.dispose);
  return (panels, panelManager);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('thread rows land in the list the panel view holds', () async {
    final chat = Chat();
    addTearDown(chat.dispose);
    final channel = chat.ensure('test');
    final root = _msg('r1', text: 'root');
    final reply = _msg('c1', parent: 'r1', root: 'r1', text: 'reply');
    channel.threads.index([root, reply], lookupRoot: channel.messages.byId);

    final archive = _SlowArchive();
    final (panels, panelManager) = await _panels(chat, archive);

    // A reply landing while the panel is closed waits for the open: a closed
    // panel takes no live rows.
    channel.receive(
      _msg('c0', parent: 'r1', root: 'r1', text: 'closed'),
      maxMessages: 100,
      isSelected: true,
      ownLogin: 'me',
    );
    panels.refreshOnData('test');
    expect(panels.threadMsgCount.value, 0, reason: 'a closed panel must not follow live rows');

    await panels.showThreadView(root);
    // The list the panel's ChatView was built with.
    final openList = panelManager.threadMessages;
    expect(
      openList.map((m) => m.messageId),
      contains('c0'),
      reason: 'opening the panel catches up on the rows it skipped',
    );

    // The archive read lands after the panel frame, as a real DB read does.
    archive.rows.complete([_msg('a1', parent: 'r1', root: 'r1', text: 'old')]);
    await Future<void>.delayed(Duration.zero);

    expect(
      panelManager.threadMessages,
      same(openList),
      reason: 'the archive load must not swap the list the view holds',
    );
    expect(openList.map((m) => m.messageId), contains('a1'));

    // A live reply while the panel is open.
    channel.receive(
      _msg('c2', parent: 'r1', root: 'r1', text: 'fresh'),
      maxMessages: 100,
      isSelected: true,
      ownLogin: 'me',
    );
    panels.refreshOnData('test');

    expect(openList.map((m) => m.messageId), contains('c2'), reason: 'a live reply must reach the list the view holds');
  });

  test('a root restored from the archive keeps its color', () async {
    final chat = Chat();
    addTearDown(chat.dispose);
    final channel = chat.ensure('test');
    final reply = _msg('c1', parent: 'r1', root: 'r1', text: 'reply');
    channel.receive(reply, maxMessages: 100, isSelected: true, ownLogin: 'me');

    final archive = _RowsArchive([
      _msg('r1', text: 'root', color: '#FF0000'),
      _msg('c1', parent: 'r1', root: 'r1', text: 'reply'),
    ]);
    final (panels, panelManager) = await _panels(chat, archive);
    await panels.showThreadView(reply);
    await Future<void>.delayed(Duration.zero);

    final rootRow = panelManager.threadMessages.where((m) => m.messageId == 'r1').single;
    expect(rootRow.color, '#FF0000', reason: 'the archive root row carries the sender color');
    expect(archive.colorLookups, 0, reason: 'a real root row needs no color lookup');
  });

  test('a root known only from a reply takes the archived sender color', () async {
    final chat = Chat();
    addTearDown(chat.dispose);
    final channel = chat.ensure('test');
    final reply = _msg('c1', parent: 'r1', root: 'r1', text: 'reply', replyToUser: 'rootuser');
    channel.receive(reply, maxMessages: 100, isSelected: true, ownLogin: 'me');

    final archive = _RowsArchive([reply], colors: {'rootuser': '#123456'});
    final (panels, panelManager) = await _panels(chat, archive);
    await panels.showThreadView(reply);
    await Future<void>.delayed(Duration.zero);

    final rootRow = panelManager.threadMessages.where((m) => m.messageId == 'r1').single;
    expect(rootRow.color, '#123456', reason: 'the header borrows the root sender\'s archived color');
  });

  test('a saved thread stub takes the archived sender color', () async {
    final chat = Chat();
    addTearDown(chat.dispose);
    final archive = _RowsArchive(
      [_msg('c1', parent: 'r1', root: 'r1', text: 'reply')],
      colors: {'rootuser': '#654321'},
    );
    final (panels, panelManager) = await _panels(chat, archive);
    panels.openSavedThread(
      SavedThread(
        channel: 'test',
        rootId: 'r1',
        login: 'rootuser',
        author: 'RootUser',
        preview: 'root',
        savedAt: DateTime.utc(2026),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    final rootRow = panelManager.threadMessages.where((m) => m.messageId == 'r1').single;
    expect(rootRow.color, '#654321', reason: 'the saved stub borrows the root sender\'s archived color');
  });

  test('a root known only from a reply keeps the default color', () async {
    final chat = Chat();
    addTearDown(chat.dispose);
    final channel = chat.ensure('test');
    final reply = _msg('c1', parent: 'r1', root: 'r1', text: 'reply');
    channel.receive(reply, maxMessages: 100, isSelected: true, ownLogin: 'me');

    final archive = _RowsArchive([_msg('c1', parent: 'r1', root: 'r1', text: 'reply')]);
    final (panels, panelManager) = await _panels(chat, archive);
    await panels.showThreadView(reply);
    await Future<void>.delayed(Duration.zero);

    final rootRow = panelManager.threadMessages.where((m) => m.messageId == 'r1').single;
    expect(rootRow.color, isNull, reason: 'no invented color for an unknown sender');
  });
}
