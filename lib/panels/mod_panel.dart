import 'dart:async';

import 'package:flutter/material.dart';

import '../chat/channel/moderation.dart';
import '../chat/chat.dart';
import '../composer/composer_controller.dart';
import '../l10n/l10n.dart';
import '../services/chat_connection_manager.dart';
import '../services/mod_actions.dart';
import '../services/twitch_auth.dart';
import '../util/settings.dart';
import '../widgets/mod_view.dart';
import '../widgets/panel_manager.dart';
import '../widgets/tab_drag_focus.dart';
import '../widgets/design_tokens.dart';

// Moderation panel and its show verb.
class ModPanels {
  static const tabCount = 8;

  /// Terms tab index. The composer borrows its input while this tab is open.
  static const termsTabIndex = 6;
  ModPanels({
    required this.panelManager,
    required this.chat,
    required this.chatConn,
    required this.twitchAuth,
    required this.modActions,
    required this.modTab,
    required this.composer,
    required this.closeSearch,
    required this.selectedChannel,
    required this.isMounted,
    required this.markDirty,
    required this.showNotice,
    required this.showInput,
    required this.setShowInput,
    required this.emoteSheetOpen,
    required this.closeEmoteSheet,
    required this.clearComposerSuggestions,
    required this.composerFocusNode,
    required this.strings,
  });

  final PanelManager panelManager;
  final Chat chat;
  final ChatConnectionManager chatConn;
  final TwitchAuth twitchAuth;
  final ModActions modActions;
  final TabController Function() modTab;
  final ComposerController composer;
  final VoidCallback closeSearch;
  final String? Function() selectedChannel;
  final bool Function() isMounted;
  final VoidCallback markDirty;
  final void Function(String text) showNotice;
  final bool Function() showInput;
  final void Function(bool value) setShowInput;
  final bool Function() emoteSheetOpen;
  final Future<void> Function() closeEmoteSheet;
  final VoidCallback clearComposerSuggestions;
  final FocusNode composerFocusNode;

  /// Strings in the app language for notices raised outside a build.
  final AppLocalizations Function() strings;

  final modPanelVersion = ValueNotifier(0);

  /// In-flight mod actions across every tab, so the island can show the busy
  /// line instead of each tab drawing its own.
  final busyCount = ValueNotifier<int>(0);

  /// Panel-wide refresh: tab focus plus live ROOMSTATE changes, so mode
  /// toggles settle without a reopen.
  late final Listenable modRefresh = Listenable.merge([
    modPanelVersion,
    chatConn.roomStateVersion,
  ]);

  /// Shared blocked-term input. The Terms tab owns no field; the composer
  /// borrows this controller while the Terms tab is open (search pattern).
  final termsField = TextEditingController();
  final termsAdding = ValueNotifier<bool>(false);

  /// Bumped after a successful add so the Terms list reloads.
  final termsVersion = ValueNotifier<int>(0);

  bool _termsRestoredInput = false;
  String? _termsChannel;

  /// Unsent blocked-term text per channel, so switching channels or closing
  /// the panel keeps every draft.
  final _termsDrafts = <String, String>{};

  /// Whether the Terms tab has focus, following a drag live.
  bool _termsWasActive = false;

  /// [_termsWasActive] as of the last settle. Status-row hide and the
  /// other layout effects follow this one; the input swap is live, and
  /// resizing the composer mid-drag would feed back into the page.
  bool _termsChromeActive = false;

  /// Half-drag focus: crossings report at 50% via [_onModFocus], settle
  /// syncs through [onModTabChanged].
  late final tabDragFocus = TabDragFocus(
    tab: modTab,
    onFocusChanged: _onModFocus,
  );

  void dispose() {
    modPanelVersion.dispose();
    busyCount.dispose();
    tabDragFocus.dispose();
    termsField.dispose();
    termsAdding.dispose();
    termsVersion.dispose();
  }

  /// The dev override shows mod tools without EventSub, but only where the
  /// account owns or moderates the channel.
  bool devModViewFor(String channel) =>
      Settings.devForceModTools.value && chatConn.hasModRole(channel);

  // Mod branch of panel data fan-out.
  void refreshOnData(String? changedChannel) {
    if (panelManager.activePanel != OverlayPanel.modView) return;
    // Modes are per selected channel; background channels need no work.
    final channel = selectedChannel();
    if (changedChannel != null && changedChannel != channel) {
      return;
    }
    // Unmodded: close rather than leave an empty sheet. A dropped EventSub
    // session never marks a channel denied, so blips keep the panel.
    if (channel != null &&
        !devModViewFor(channel) &&
        chatConn.isModerationDenied(channel) &&
        !chatConn.isBroadcaster(channel)) {
      showNotice(strings().noLongerModerator(channel));
      unawaited(panelManager.closePanel());
      return;
    }
    modPanelVersion.value++;
  }

  Future<void> showModView() async {
    closeSearch();
    await panelManager.closePanel();
    if (!isMounted()) return;
    composer.unfocus();
    // Always enter on Queue so a reorder never lands on the wrong tab.
    // jumpTo (not a bare index set) so the warp swallows travel updates.
    try {
      tabDragFocus.jumpTo(0);
    } catch (_) {
      // Best effort: skip the tab reset and still open.
    }
    panelManager.activePanel = OverlayPanel.modView;
    panelManager.openThreadRoot = null;
    markDirty();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (isMounted()) {
        panelManager.animateRatio(
          panelManager.modSheetRatio,
          0.0,
          PanelManager.fullHeightFraction,
          PanelManager.sheetAnimDuration,
        );
      }
    });
  }

  /// True while the composer should morph into the blocked-term input:
  /// mod view open on the Terms tab. Tracks drags live, so the box
  /// unlocks at the 50% crossing instead of on settle.
  bool get termsInputActive =>
      panelManager.activePanel == OverlayPanel.modView &&
      selectedChannel() != null &&
      tabDragFocus.effectiveIndex == termsTabIndex;

  /// Settle path for the tab-controller listener. Crossings report live
  /// through [_onModFocus]; this only catches what the drag did not.
  /// Never grabs focus; the keyboard only comes up on user tap.
  void onModTabChanged() {
    if (modTab().indexIsChanging) return;
    tabDragFocus.syncFromController();
  }

  void _onModFocus(int index) {
    if (!isMounted()) return;
    final active =
        panelManager.activePanel == OverlayPanel.modView &&
        selectedChannel() != null &&
        index == termsTabIndex;
    _termsWasActive = active;
    // Live drag: the morph follows the finger through ComposerBar's drag
    // subscription alone, no HomeScreen rebuild; keyboard and layout
    // effects wait for settle so the viewport never shifts mid-gesture.
    if (tabDragFocus.dragFocus.value != null) return;
    // Settle path (also covers tab taps): full effects, when the settled
    // state changed.
    if (active == _termsChromeActive) return;
    _termsChromeActive = active;
    if (active) {
      final channel = selectedChannel();
      if (_termsChannel != channel) _swapTermsDraft(channel);
      if (!showInput()) {
        setShowInput(true);
        _termsRestoredInput = true;
      }
      if (emoteSheetOpen()) unawaited(closeEmoteSheet());
      clearComposerSuggestions();
      markDirty();
    } else {
      if (_termsRestoredInput) {
        _termsRestoredInput = false;
        setShowInput(false);
      }
      composerFocusNode.unfocus();
      markDirty();
    }
  }

  /// Channel switch: the old channel keeps its draft, the new one gets
  /// its own back.
  void syncTermsToSelected() {
    final channel = selectedChannel();
    if (_termsChannel == channel) return;
    _swapTermsDraft(channel);
  }

  /// Stashes the field under its channel and restores [channel]'s draft.
  void _swapTermsDraft(String? channel) {
    final current = _termsChannel;
    if (current != null) {
      final text = termsField.text;
      if (text.isEmpty) {
        _termsDrafts.remove(current);
      } else {
        _termsDrafts[current] = text;
      }
    }
    _termsChannel = channel;
    final draft = channel == null ? '' : (_termsDrafts[channel] ?? '');
    termsField.value = TextEditingValue(
      text: draft,
      selection: TextSelection.collapsed(offset: draft.length),
    );
  }

  /// Panel close hook: restore input visibility, drop the draft.
  void onPanelClosed() {
    tabDragFocus.reset();
    _termsChromeActive = false;
    final wasTerms = _termsWasActive;
    _termsWasActive = false;
    if (_termsRestoredInput) {
      _termsRestoredInput = false;
      setShowInput(false);
    }
    // The draft stays stashed under its channel instead of dropping.
    _swapTermsDraft(null);
    if (wasTerms) composerFocusNode.unfocus();
  }

  Future<void> submitTerms() async {
    final channel = selectedChannel();
    if (channel == null) return;
    final text = termsField.text.trim();
    if (text.isEmpty || termsAdding.value) return;
    if (text.length < 2 || text.length > 500) {
      showNotice(strings().termsLength);
      return;
    }
    termsAdding.value = true;
    try {
      final result = await modActions.addBlockedTerm(twitchAuth, channel, text);
      if (!isMounted()) return;
      if (result.ok) {
        termsField.clear();
        _termsDrafts.remove(channel);
        showNotice(strings().blockedTermAdded);
        termsVersion.value++;
      } else {
        showNotice(modErrorText(result, strings()));
      }
    } finally {
      // Torn down mid-request, the notifier is already disposed.
      if (isMounted()) termsAdding.value = false;
    }
  }

  Color _termsAccent(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return composerFocusNode.hasFocus
        ? scheme.primary
        : scheme.onSurfaceVariant;
  }

  // 48px prefix slot for the borrowed input: static block marker.
  Widget termsPrefixSlot() {
    return Builder(
      builder: (context) => SizedBox(
        width: 48,
        height: 48,
        child: ListenableBuilder(
          listenable: composerFocusNode,
          builder: (_, _) =>
              Icon(Icons.block_outlined, color: _termsAccent(context)),
        ),
      ),
    );
  }

  // 48px suffix slot for the borrowed input: add button with spinner.
  Widget termsSubmitSlot() {
    return Builder(
      builder: (context) => SizedBox(
        width: 48,
        height: 48,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            borderRadius: BorderRadius.circular(Radii.large),
            onTap: submitTerms,
            child: ListenableBuilder(
              listenable: Listenable.merge([termsAdding, composerFocusNode]),
              builder: (_, _) {
                if (termsAdding.value) {
                  return const Padding(
                    padding: EdgeInsets.all(14),
                    child: CircularProgressIndicator(strokeWidth: 2),
                  );
                }
                return Icon(Icons.add, color: _termsAccent(context));
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _queueTab(Moderation? moderation) {
    final l = strings();
    if (moderation == null) return Tab(text: l.modTabQueue);
    return ValueListenableBuilder<int>(
      valueListenable: moderation.heldVersion,
      builder: (_, _, _) {
        final pending = moderation.held.length;
        return Tab(
          text: pending > 0 ? l.modTabQueueCount(pending) : l.modTabQueue,
        );
      },
    );
  }

  Widget modViewPanel(
    BuildContext context, {
    required Widget Function({
      required bool offstage,
      required ValueNotifier<double> ratio,
      required Widget header,
      required Widget body,
    })
    overlaySheet,
    required VoidCallback closePanel,
    ValueChanged<String>? onShowUser,
  }) {
    // Unmount while hidden so tab states, version subscriptions, and Helix
    // loads only exist while the panel is open. Reopen mounts fresh.
    if (panelManager.activePanel != OverlayPanel.modView) {
      return overlaySheet(
        offstage: true,
        ratio: panelManager.modSheetRatio,
        header: const SizedBox.shrink(),
        body: const SizedBox.shrink(),
      );
    }
    final channel = selectedChannel() ?? '';
    return overlaySheet(
      offstage: false,
      ratio: panelManager.modSheetRatio,
      header: panelHeader(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: context.l10n.back,
          onPressed: closePanel,
        ),
        // Stream-first order: live work before people, settings last.
        // Matches ModViewPanel children in mod_view.dart; keep Queue at 0.
        tabs: SizedBox(
          // The leading back button is 48 high, so fill that height: a 40
          // strip centers in the row and leaves a gap under the indicator.
          height: 48,
          child: TabBar(
            controller: modTab(),
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            labelPadding: const EdgeInsets.symmetric(horizontal: 12),
            // Keep the focused-tab underline, drop only the grey divider.
            indicator: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: Theme.of(context).colorScheme.primary,
                  width: 2,
                ),
              ),
            ),
            dividerHeight: 0,
            indicatorSize: TabBarIndicatorSize.label,
            tabs: [
              _queueTab(chat.channelFor(channel)?.moderation),
              Tab(text: context.l10n.modTabActivity),
              Tab(text: context.l10n.modTabModes),
              Tab(text: context.l10n.modTabChannel),
              Tab(text: context.l10n.modTabUsers),
              Tab(text: context.l10n.modTabRequests),
              Tab(text: context.l10n.modTabTerms),
              Tab(text: context.l10n.modTabSetup),
            ],
          ),
        ),
      ),
      body: ModViewPanel(
        channel: channel,
        chat: chat,
        modActions: modActions,
        auth: twitchAuth,
        tabController: modTab(),
        refresh: modRefresh,
        termsVersion: termsVersion,
        busy: busyCount,
        dragFocus: tabDragFocus,
        onNotice: showNotice,
        onShowUser: onShowUser,
        isBroadcaster: channel.isNotEmpty && chatConn.isBroadcaster(channel),
        isModerationActive: (c) =>
            c.isNotEmpty &&
            (chatConn.isModerationActive(c) || devModViewFor(c)),
        isAutomodActive: (c) => c.isNotEmpty && chatConn.isAutomodActive(c),
        getRoomModes: (c) => c.isEmpty ? const {} : chatConn.roomStateTags(c),
      ),
    );
  }
}
