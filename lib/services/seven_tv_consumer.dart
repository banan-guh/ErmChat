import 'dart:async';

import '../l10n/l10n.dart';
import '../emotes/emote.dart';
import '../util/log.dart';
import 'emote_manager.dart';
import 'emote_providers/seven_tv_emotes.dart';
import 'seven_tv_event_client.dart';

/// Applies 7TV socket events to the emote manager: live emote-set edits,
/// active-set switches, and foreign personal-set tracking.
class SevenTvConsumer {
  SevenTvConsumer({
    required this.emoteManager,
    required this.sevenTvClient,
    required this.onSystemMessage,
    this.strings = englishStrings,
  });

  final AppLocalizations Function() strings;

  final EmoteManager emoteManager;
  final SevenTvEventClient? sevenTvClient;
  final void Function(String channel, String text) onSystemMessage;

  bool _disposed = false;
  final _subscriptions = <StreamSubscription>[];

  /// Subscribes the three 7TV streams and returns the subscriptions.
  /// Re-attaching cancels the previous subscriptions first. A null client
  /// subscribes nothing.
  List<StreamSubscription> attach() {
    for (final sub in _subscriptions) {
      sub.cancel();
    }
    _subscriptions.clear();
    final client = sevenTvClient;
    if (client == null) return List.unmodifiable(_subscriptions);
    _subscriptions
      ..add(client.onEmoteSetUpdate.listen(_onEmoteSetUpdate))
      ..add(client.onUserUpdate.listen(_onUserUpdate))
      ..add(client.onGapEvidence.listen((_) => _onGapEvidence()))
      ..add(
        client.onPersonalSet.listen((event) {
          if (_disposed) return;
          // Sender scoped: the set's edits arrive on the channel feed, so the
          // mapping and one content fill are all this path needs.
          emoteManager.trackForeignPersonalSet(event.setId);
        }),
      );
    return List.unmodifiable(_subscriptions);
  }

  void dispose() {
    _disposed = true;
    for (final sub in _subscriptions) {
      sub.cancel();
    }
    _subscriptions.clear();
  }

  void _onEmoteSetUpdate(SevenTvEmoteUpdateEvent event) {
    if (_disposed) return;
    final renamedBaseNames = {for (final r in event.renamed) r.id: r.baseName};
    if (emoteManager.isViewerPersonalSet(event.emoteSetId)) {
      emoteManager.applyViewerPersonalSetUpdate(
        setId: event.emoteSetId,
        added: event.added
            .map(
              (e) =>
                  SevenTvEmoteProvider.parseSingleEmote(e.raw, personal: true),
            )
            .whereType<Emote>()
            .toList(),
        removedIds: event.removed.map((e) => e.id).toList(),
        renamed: {for (final r in event.renamed) r.id: r.newName},
        renamedBaseNames: renamedBaseNames,
      );
      JankLog.note('7tv personal');
      return;
    }
    final channel = emoteManager.getChannelForSevenTvEmoteSet(event.emoteSetId);
    if (channel == null) {
      // Foreign personal set (or untracked): contents only matter with a
      // grant mapping, which the manager checks before applying.
      emoteManager.applyForeignPersonalSetUpdate(
        setId: event.emoteSetId,
        added: event.added
            .map(
              (e) =>
                  SevenTvEmoteProvider.parseSingleEmote(e.raw, personal: true),
            )
            .whereType<Emote>()
            .toList(),
        removedIds: event.removed.map((e) => e.id).toList(),
        renamed: {for (final r in event.renamed) r.id: r.newName},
        renamedBaseNames: renamedBaseNames,
      );
      JankLog.note('7tv personal');
      return;
    }

    final added = event.added
        .map((e) => SevenTvEmoteProvider.parseSingleEmote(e.raw, channel: true))
        .whereType<Emote>()
        .toList();
    final removedIds = event.removed.map((e) => e.id).toList();
    final renamed = <String, ({String newName, String oldName})>{};
    for (final r in event.renamed) {
      renamed[r.id] = (newName: r.newName, oldName: r.oldName);
    }

    emoteManager.updateSevenTvEmotes(
      channel,
      added: added,
      removedIds: removedIds,
      renamed: renamed,
      renamedBaseNames: renamedBaseNames,
    );
    if (debugLogEnabled) JankLog.note('7tv emotes $channel');

    final l = strings();
    final actor = event.actor ?? l.sevenTvSomeUser;
    for (final e in event.added) {
      onSystemMessage(channel, l.sevenTvEmoteAdded(actor, e.name));
    }
    for (final e in event.removed) {
      onSystemMessage(channel, l.sevenTvEmoteRemoved(actor, e.name));
    }
    for (final e in event.renamed) {
      onSystemMessage(
        channel,
        l.sevenTvEmoteRenamed(actor, e.oldName, e.newName),
      );
    }
  }

  // A missed-event gap on the socket: interrupted sets may have skipped
  // edits, so reconcile each affected channel against REST. Drains both
  // verdicts; the reconcile is a no-op for unknown channels.
  void _onGapEvidence() {
    if (_disposed) return;
    final client = sevenTvClient;
    if (client == null) return;
    final interrupted = client.takeInterruptedEmoteSetIds();
    client.takeMissedEventGap();
    for (final setId in interrupted) {
      final channel = emoteManager.getChannelForSevenTvEmoteSet(setId);
      if (channel != null) {
        unawaited(emoteManager.reconcileSevenTvChannel(channel));
      }
    }
  }

  void _onUserUpdate(SevenTvUserUpdate event) {
    if (_disposed) return;
    // An empty old set id (no set before) resolves through the user id.
    final channel =
        emoteManager.getChannelForSevenTvEmoteSet(event.oldEmoteSetId) ??
        emoteManager.getChannelForSevenTvUser(event.userId);
    if (channel == null) return;
    // The active set is per connection. A switch on another platform belongs
    // to the same 7TV user but not this Twitch channel.
    final connection = emoteManager.getSevenTvConnectionIndex(channel);
    if (connection != null &&
        event.connectionIndex >= 0 &&
        event.connectionIndex != connection) {
      logDebug(
        '7TV: ignored set switch on connection ${event.connectionIndex} '
        'for $channel',
      );
      return;
    }
    final owner = SevenTvEmoteSetOwner.channel(channel);
    if (event.oldEmoteSetId.isNotEmpty) {
      sevenTvClient?.unsubscribeEmoteSet(event.oldEmoteSetId, owner: owner);
    }
    sevenTvClient?.subscribeEmoteSet(event.newEmoteSetId, owner: owner);
    emoteManager.setSevenTvEmoteSetId(channel, event.newEmoteSetId);
    // Pull the new set's contents: subscribing alone leaves the old set
    // rendering until restart.
    unawaited(emoteManager.reconcileSevenTvChannel(channel));
    if (debugLogEnabled) JankLog.note('7tv switch $channel');

    final l = strings();
    onSystemMessage(
      channel,
      l.sevenTvSetSwitched(event.actor ?? l.sevenTvSomeUser),
    );
  }
}
