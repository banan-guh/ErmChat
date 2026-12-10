import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/l10n.dart';
import '../models/twitch_message.dart';
import '../util/haptics.dart';
import '../util/settings.dart';
import '../util/timestamp_formatter.dart';
import '../widgets/app_snack.dart';
import '../widgets/sheet_action_row.dart';

// Long-press menus for chat messages.
class MessageMenus {
  const MessageMenus({
    required this.findThreadRoot,
    required this.showThreadView,
    required this.startReply,
    required this.canModerate,
    required this.pinMessage,
    required this.deleteMessage,
    this.blockUser,
    this.isSelf,
  });

  final TwitchMessage? Function(TwitchMessage msg) findThreadRoot;
  final Future<void> Function(TwitchMessage root) showThreadView;
  final void Function(TwitchMessage msg) startReply;

  /// Whether the user moderates [msg]'s channel, so it can be pinned or
  /// deleted.
  final bool Function(TwitchMessage msg) canModerate;
  final void Function(BuildContext context, TwitchMessage msg) pinMessage;
  final void Function(BuildContext context, TwitchMessage msg) deleteMessage;

  /// Null hides the block action, e.g. in a harness with no account.
  final Future<void> Function(BuildContext context, TwitchMessage msg)? blockUser;

  /// Whether the message is the signed-in user's own. Safety actions do not
  /// apply to self.
  final bool Function(TwitchMessage msg)? isSelf;

  void showMessageMenu(BuildContext context, TwitchMessage msg) {
    if (!context.mounted) return;
    Haptics.press();
    final threadRoot = findThreadRoot(msg);
    _showMenu(context, [
      // Old history rows keep no message id to reply to.
      SheetMenuTile(
        icon: Icons.reply,
        label: context.l10n.replyToMessage,
        onTap: msg.messageId == null ? null : () => startReply(msg),
      ),
      if (threadRoot != null)
        SheetMenuTile(
          icon: Icons.forum,
          label: context.l10n.viewThread,
          onTap: () => unawaited(showThreadView(threadRoot)),
        ),
      _copyTile(context, msg),
      ..._safetyTiles(context, msg),
      _moreTile(context, msg),
    ], scrollable: true);
  }

  // Panels (thread, mentions, whispers): copy + more menu. No reply (the
  // input bar belongs to the main chat) and no thread navigation. Mentions
  // pass [goToMessage] to open the row's channel at its time.
  void showPanelMessageMenu(BuildContext context, TwitchMessage msg, {VoidCallback? goToMessage}) {
    if (!context.mounted) return;
    Haptics.press();
    _showMenu(context, [
      if (goToMessage != null)
        SheetMenuTile(icon: Icons.my_location, label: context.l10n.goToMessage, onTap: goToMessage),
      _copyTile(context, msg),
      ..._safetyTiles(context, msg),
      _moreTile(context, msg),
    ], scrollable: true);
  }

  void showMoreMenu(BuildContext context, TwitchMessage msg) {
    if (!context.mounted) return;
    _showMenu(context, [
      if (msg.messageId != null && !msg.isSystem && canModerate(msg))
        SheetMenuTile(
          icon: Icons.push_pin_outlined,
          label: context.l10n.pinMessage,
          onTap: () => pinMessage(context, msg),
        ),
      if (msg.messageId != null && !msg.isSystem && !msg.deleted && canModerate(msg))
        SheetMenuTile(
          icon: Icons.delete_outline,
          label: context.l10n.deleteMessage,
          onTap: () => deleteMessage(context, msg),
        ),
      SheetMenuTile(
        icon: Icons.copy_all,
        label: context.l10n.copyFullMessage,
        onTap: () {
          final ts = Settings.showTimestamps.value
              ? formatTimestamp(msg.timestamp, Settings.timestampFormat.value)
              : '';
          Clipboard.setData(
            ClipboardData(
              text:
                  '${ts.isEmpty ? '' : '$ts '}'
                  '${msg.formattedUsername}: ${msg.text}',
            ),
          );
        },
      ),
      if (msg.messageId != null)
        SheetMenuTile(
          icon: Icons.copy,
          label: context.l10n.copyMessageId,
          onTap: () => Clipboard.setData(ClipboardData(text: msg.messageId!)),
        ),
    ]);
  }

  // Report and block for user-generated content. Block stays optional so a
  // harness without an account can leave it out.
  List<Widget> _safetyTiles(BuildContext context, TwitchMessage msg) {
    if (msg.isSystem || (isSelf?.call(msg) ?? false)) return const [];
    return [
      SheetMenuTile(icon: Icons.flag_outlined, label: context.l10n.report, onTap: () => _showReportSheet(context, msg)),
      if (blockUser != null && msg.login.isNotEmpty)
        SheetMenuTile(icon: Icons.block, label: context.l10n.block, onTap: () => unawaited(blockUser!(context, msg))),
    ];
  }

  // Twitch owns reports, so the sheet opens the author's page and offers the
  // message text for Twitch's report form.
  void _showReportSheet(BuildContext context, TwitchMessage msg) {
    _showMenu(context, [
      SheetMenuTile(
        icon: Icons.open_in_new,
        label: context.l10n.reportOnTwitch,
        onTap: () async {
          final ok = await launchUrl(
            Uri.parse('https://www.twitch.tv/${msg.login}'),
            mode: LaunchMode.externalApplication,
          );
          if (!ok && context.mounted) AppSnack.show(context, context.l10n.couldNotOpenReport);
        },
      ),
      SheetMenuTile(
        icon: Icons.copy,
        label: context.l10n.copyMessageAndUser,
        onTap: () => Clipboard.setData(ClipboardData(text: '${msg.formattedUsername}: ${msg.text}')),
      ),
    ]);
  }

  SheetMenuTile _copyTile(BuildContext context, TwitchMessage msg) => SheetMenuTile(
    icon: Icons.copy,
    label: context.l10n.copyMessage,
    onTap: () => Clipboard.setData(ClipboardData(text: msg.text)),
  );

  SheetMenuTile _moreTile(BuildContext context, TwitchMessage msg) =>
      SheetMenuTile(icon: Icons.more_horiz, label: context.l10n.moreEllipsis, onTap: () => showMoreMenu(context, msg));

  /// Action sheet with the standard safe area; [scrollable] adds the scroll
  /// view the longer menus need on short screens.
  void _showMenu(BuildContext context, List<Widget> children, {bool scrollable = false}) {
    showModalBottomSheet<void>(
      context: context,
      builder: (_) {
        final column = Column(mainAxisSize: MainAxisSize.min, children: children);
        return SafeArea(child: scrollable ? SingleChildScrollView(child: column) : column);
      },
    );
  }
}
