import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../chat/chat.dart';
import '../client/session.dart';
import '../composer/composer_controller.dart';
import '../l10n/l10n.dart';
import '../models/twitch_message.dart';
import '../services/chat_connection_manager.dart';
import '../services/archive_history_source.dart';
import '../services/archive_reader.dart';
import '../services/link_whitelist.dart';
import '../services/ping_manager.dart';
import '../services/twitch_auth.dart';
import '../sheets/message_menu.dart';
import '../sheets/user_sheet.dart';
import '../util/constants.dart' show kWhispersChannel;
import '../util/settings.dart';
import '../widgets/tabbed_layout.dart';
import '../widgets/chat_rows.dart';
import '../widgets/chat_view.dart';
import '../widgets/history_view.dart';
import '../widgets/message_builder.dart';
import '../widgets/panel_manager.dart';
import '../widgets/seven_tv_paint_service.dart';
import '../widgets/tab_drag_focus.dart';

// Mentions/whispers inbox and its open/show verbs.
class MentionsPanels {
  MentionsPanels({
    required this.panelManager,
    required this.chat,
    required this.session,
    required this.chatConn,
    required this.twitchAuth,
    required this.mentionsTab,
    required this.composer,
    required this.messageBuilder,
    required this.userSheets,
    required this.menus,
    required this.mentionsChannel,
    required this.isMounted,
    required this.markDirty,
    required this.maxMessages,
    required this.notifyWhisper,
    required this.showTimestamps,
    required this.timestampFormat,
    required this.chatFontSize,
    required this.checkeredMessages,
    required this.highlightOpacity,
    required this.lineSeparator,
    required this.sharedChatMode,
    required this.copyMessage,
    required this.goToMessage,
    required this.namePaintService,
    required this.pingManager,
    this.archiveReader,
    this.emotesVersion,
  });

  final PanelManager panelManager;
  final Session session;
  final Chat chat;
  final ChatConnectionManager chatConn;
  final TwitchAuth twitchAuth;
  final TabController Function() mentionsTab;
  final ComposerController composer;
  final MessageBuilder messageBuilder;
  final UserSheets userSheets;
  final MessageMenus menus;
  final String mentionsChannel;
  final bool Function() isMounted;
  final VoidCallback markDirty;
  final int Function() maxMessages;
  final void Function(TwitchMessage msg) notifyWhisper;
  final bool Function() showTimestamps;
  final String Function() timestampFormat;
  final double Function() chatFontSize;
  final bool Function() checkeredMessages;
  final double Function() highlightOpacity;
  final bool Function() lineSeparator;
  final String Function() sharedChatMode;
  final void Function(TwitchMessage msg) copyMessage;
  final void Function(TwitchMessage msg) goToMessage;
  final SevenTvPaintService? Function() namePaintService;
  final PingManager pingManager;

  /// Null without an archive: the panel shows the mentions buffer only.
  final ArchiveReader? archiveReader;

  /// Emote catalog version, forwarded to the live lists for partial healing.
  final ValueListenable<int>? emotesVersion;

  final whispers = <TwitchMessage>[];
  int unreadWhispers = 0;
  String? whisperTarget;
  final mentionsAtBottom = ValueNotifier(true);
  final mentionsMsgCount = ValueNotifier(0);
  final whispersAtBottom = ValueNotifier(true);
  final whispersMsgCount = ValueNotifier(0);
  final mentionsPanelScrollCtrl = ScrollController();
  final whispersPanelScrollCtrl = ScrollController();

  /// Half-drag focus: crossings report at 50% via [_onMentionsFocus],
  /// settle syncs through [onMentionsTabChanged].
  late final tabDragFocus = TabDragFocus(
    tab: mentionsTab,
    onFocusChanged: _onMentionsFocus,
  );

  void dispose() {
    tabDragFocus.dispose();
    mentionsAtBottom.dispose();
    mentionsMsgCount.dispose();
    whispersAtBottom.dispose();
    whispersMsgCount.dispose();
    mentionsPanelScrollCtrl.dispose();
    whispersPanelScrollCtrl.dispose();
  }

  // Account switch: whispers and the mentions feed belong to the old account.
  void clearForAccountSwitch() {
    whispers.clear();
    unreadWhispers = 0;
    whisperTarget = null;
    whispersMsgCount.value++;
    mentionsMsgCount.value++;
  }

  // Bell tap: all unread counts go to zero.
  void clearUnreadWhispers() {
    unreadWhispers = 0;
    chat.touchMentions();
  }

  bool get isWhispersTabActive =>
      panelManager.activePanel == OverlayPanel.mentions &&
      tabDragFocus.effectiveIndex == 1;

  /// Panel close hook: drop a stranded drag focus.
  void onMentionsClosed() => tabDragFocus.reset();

  // Mentions branch of panel data fan-out. Whispers bump their own count.
  void refreshOnData() {
    mentionsMsgCount.value++;
  }

  Future<void> showMentionsView() async {
    await panelManager.closePanel();
    if (!isMounted()) return;
    tabDragFocus.reset();
    composer.unfocus();
    panelManager.activePanel = OverlayPanel.mentions;
    panelManager.openThreadRoot = null;
    markDirty();
    // The mentions buffer always exists on Chat; no pre-create needed.
    mentionsMsgCount.value++;
    whispersMsgCount.value++;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (isMounted()) {
        panelManager.animateRatio(
          panelManager.mentionsSheetRatio,
          0.0,
          PanelManager.fullHeightFraction,
          PanelManager.sheetAnimDuration,
        );
      }
    });
  }

  void onWhisper(TwitchMessage msg) {
    if (!isMounted()) return;
    notifyWhisper(msg);
    whispers.insert(0, msg);
    if (whispers.length > maxMessages()) {
      whispers.removeRange(maxMessages(), whispers.length);
    }
    // A draft in progress keeps its target; the unread badge announces the
    // newcomer instead of stealing the reply.
    if (composer.messageController.text.trim().isEmpty || isWhispersTabActive) {
      whisperTarget = msg.login;
    }
    whispersMsgCount.value++;
    if (!isWhispersTabActive) {
      unreadWhispers++;
      chat.noteWhisper();
    } else {
      chat.touchMentions();
    }
  }

  void addWhisperSystemMessage(String channel, String text) {
    whispers.insert(
      0,
      TwitchMessage(login: '', text: text, isSystem: true, channel: null),
    );
    if (whispers.length > maxMessages()) {
      whispers.removeRange(maxMessages(), whispers.length);
    }
    whispersMsgCount.value++;
    chat.touchMentions();
  }

  void onWhisperSent(String target, String message) {
    final login = session.login;
    if (login == null) return;
    whisperTarget = target;
    whispers.insert(
      0,
      TwitchMessage(
        login: login,
        displayName: login,
        text: message,
        channel: null,
      ),
    );
    if (whispers.length > maxMessages()) {
      whispers.removeRange(maxMessages(), whispers.length);
    }
    whispersMsgCount.value++;
    chat.touchMentions();
  }

  void onMentionsTabChanged() {
    // TabController notifies on every animation tick while a swipe is in
    // progress; the drag tracker owns crossings, this only settles.
    if (mentionsTab().indexIsChanging) return;
    tabDragFocus.syncFromController();
  }

  void _onMentionsFocus(int index) {
    if (index == 1 && unreadWhispers > 0) {
      chat.markWhispersSeen(unreadWhispers);
      unreadWhispers = 0;
    }
    // Live crossings rebuild through notifiers alone (badge, composer);
    // settle keeps the full rebuild for tab-tap parity.
    if (tabDragFocus.dragFocus.value == null) markDirty();
  }

  void showWhispersForUser(String login) {
    whisperTarget = login;
    if (panelManager.activePanel != OverlayPanel.mentions) {
      // Opening the panel unfocuses the composer, so focus after it.
      unawaited(
        showMentionsView().then((_) {
          if (isMounted()) composer.focus();
        }),
      );
    } else {
      composer.focus();
    }
    mentionsTab().animateTo(1);
    chat.markWhispersSeen(unreadWhispers);
    unreadWhispers = 0;
  }

  /// The mentions menu's jump, absent for rows with no channel to open.
  VoidCallback? _goTo(TwitchMessage msg) =>
      msg.channel == null ? null : () => goToMessage(msg);

  /// Mentions across every channel's archive, newest at the bottom, with
  /// the mentions buffer joining live. The archive narrows by the rules'
  /// words and chatters; [PingManager.evaluate] decides each row. Null
  /// without an archive.
  Widget? _archivedMentions(BuildContext context) {
    final reader = archiveReader;
    if (reader == null) return null;
    final terms = pingManager.mentionTerms();
    bool isMention(TwitchMessage m) {
      final h = pingManager.evaluate(m);
      if (h == null || !h.hasMention) return false;
      // Archived rows come back without their highlight.
      m.highlight ??= h;
      return true;
    }

    final listId =
        'mentions|${session.login}|${terms.texts.join('\u0000')}|'
        '${terms.logins.join(',')}';
    // A closed panel keeps no live subscriptions: opening it rebuilds the
    // list, which catches the view up through didUpdateWidget.
    final live = panelManager.activePanel == OverlayPanel.mentions;
    return HistoryView(
      // Changed rules or another account start a new list.
      key: ValueKey(listId),
      storageId: 'history:$listId',
      channel: mentionsChannel,
      keepAlive: true,
      source: ArchiveFindSource(
        reader,
        ArchiveTerms(
          texts: terms.texts,
          sender: terms.logins.isEmpty
              ? null
              : (login, _) => terms.logins.contains(login.toLowerCase()),
        ),
        isMention,
      ),
      emptyStretches: false,
      live: () => chat.mentions.messages.chatRows,
      liveVersion: live ? chat.mentions.version : null,
      emotesVersion: live ? emotesVersion : null,
      rows: ChatRows(
        hides: chat.filter.hides,
        channel: mentionsChannel,
        messageBuilder: messageBuilder,
        linkWhitelist: LinkWhitelist.instance,
        showTimestamp: showTimestamps(),
        timestampFormat: timestampFormat(),
        checkeredMessages: checkeredMessages(),
        highlightOpacity: highlightOpacity(),
        lineSeparator: lineSeparator(),
        sharedChatMode: sharedChatMode(),
        paintService: namePaintService(),
        onShowUserProfile: (ctx, login, userId, {displayName}) => userSheets
            .showUserProfile(ctx, login, userId, displayName: displayName),
        onShowMessageMenu: (ctx, msg) =>
            menus.showPanelMessageMenu(ctx, msg, goToMessage: _goTo(msg)),
        onCopyMessage: copyMessage,
        onInsertMention: (text) {
          composer.insertTextAtCursor(text);
          composer.focus();
        },
        showReplyIndicators: false,
        fadeDeleted: false,
        showChannel: true,
      ),
      textScale: chatFontSize() / 14.0,
      scrollFabHeroTag: 'scroll_down_mentions',
      emptyText: context.l10n.noMentionsOrWhispers,
    );
  }

  Widget mentionsPanel(
    BuildContext context, {
    required Widget Function({
      required bool offstage,
      required ValueNotifier<double> ratio,
      required Widget header,
      required Widget body,
    })
    overlaySheet,
    required VoidCallback closePanel,
  }) {
    return overlaySheet(
      offstage: panelManager.activePanel != OverlayPanel.mentions,
      ratio: panelManager.mentionsSheetRatio,
      header: panelHeader(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: context.l10n.back,
          onPressed: closePanel,
        ),
        tabs: TabBar(
          controller: mentionsTab(),
          // Offsets the leading button so the tabs center on the screen.
          padding: const EdgeInsets.only(right: 40),
          dividerHeight: 0,
          tabs: [
            Tab(text: context.l10n.sectionMentions),
            Tab(text: context.l10n.whispers),
          ],
        ),
      ),
      body: NotificationListener<ScrollNotification>(
        onNotification: tabDragFocus.onNotification,
        child: TabBarView(
          controller: mentionsTab(),
          physics: panelPagePhysics(Settings.fastChannelSnap.value),
          children: [
            _archivedMentions(context) ??
                ChatView(
                  key: const ValueKey('mentions_panel'),
                  hides: chat.filter.hides,
                  channel: mentionsChannel,
                  messages: chat.mentions.items,
                  emotesVersion: emotesVersion,
                  atBottomNotifier: mentionsAtBottom,
                  messageNotifier: mentionsMsgCount,
                  scrollController: mentionsPanelScrollCtrl,
                  messageBuilder: messageBuilder,
                  linkWhitelist: LinkWhitelist.instance,
                  showTimestamp: showTimestamps(),
                  timestampFormat: timestampFormat(),
                  chatFontScale: chatFontSize() / 14.0,
                  checkeredMessages: checkeredMessages(),
                  highlightOpacity: highlightOpacity(),
                  lineSeparator: lineSeparator(),
                  sharedChatMode: sharedChatMode(),
                  paintService: namePaintService(),
                  physics: const ClampingScrollPhysics(),
                  onShowUserProfile: (ctx, login, userId, {displayName}) =>
                      userSheets.showUserProfile(
                        ctx,
                        login,
                        userId,
                        displayName: displayName,
                      ),
                  onShowMessageMenu: (ctx, msg) => menus.showPanelMessageMenu(
                    ctx,
                    msg,
                    goToMessage: _goTo(msg),
                  ),
                  onCopyMessage: copyMessage,
                  onInsertMention: (text) {
                    composer.insertTextAtCursor(text);
                    composer.focus();
                  },
                  showReplyIndicators: false,
                  fadeDeleted: false,
                  showChannel: true,
                  emptyText: context.l10n.noMentionsOrWhispers,
                ),
            ChatView(
              key: const ValueKey('whispers_panel'),
              channel: kWhispersChannel,
              messages: whispers,
              emotesVersion: emotesVersion,
              atBottomNotifier: whispersAtBottom,
              messageNotifier: whispersMsgCount,
              scrollController: whispersPanelScrollCtrl,
              messageBuilder: messageBuilder,
              linkWhitelist: LinkWhitelist.instance,
              showTimestamp: showTimestamps(),
              timestampFormat: timestampFormat(),
              chatFontScale: chatFontSize() / 14.0,
              checkeredMessages: checkeredMessages(),
              highlightOpacity: highlightOpacity(),
              lineSeparator: lineSeparator(),
              sharedChatMode: sharedChatMode(),
              paintService: namePaintService(),
              physics: const ClampingScrollPhysics(),
              onShowUserProfile: (ctx, login, userId, {displayName}) =>
                  userSheets.showUserProfile(
                    ctx,
                    login,
                    userId,
                    displayName: displayName,
                  ),
              onShowMessageMenu: (ctx, msg) =>
                  menus.showPanelMessageMenu(ctx, msg),
              onCopyMessage: copyMessage,
              onInsertMention: (text) {
                composer.insertTextAtCursor(text);
                composer.focus();
              },
              showReplyIndicators: false,
              emptyText: context.l10n.noWhispers,
            ),
          ],
        ),
      ),
    );
  }
}
