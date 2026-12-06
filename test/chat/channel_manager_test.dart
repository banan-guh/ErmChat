import 'package:ermchat/channels/channel_manager.dart';
import 'package:ermchat/channels/channel_session.dart';
import 'package:ermchat/composer/composer_controller.dart';
import 'package:ermchat/panels/threads.dart';
import 'package:ermchat/services/notification_service.dart';
import 'package:ermchat/widgets/broadcast_widgets.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

mixin _Unimplemented {
  @override
  Never noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('$runtimeType.${invocation.memberName}');
}

class _FakeSession extends ChangeNotifier
    with _Unimplemented
    implements ChannelSession {
  _FakeSession({required List<String> names, this._selected})
    : _names = List.of(names);

  List<String> _names;
  String? _selected;

  @override
  List<String> get channelNames => List.unmodifiable(_names);

  @override
  String? Function() get selectedChannel =>
      () => _selected;

  void reorder(List<String> names) => _names = List.of(names);

  void select(String? channel) => _selected = channel;

  void emit() => notifyListeners();

  @override
  int? selectChannel(String channel) {
    if (_selected == channel) return null;
    _selected = channel;
    return 0;
  }

  @override
  void focusChannel(String channel) {}

  @override
  Future<bool> addChannel(String channelName, {bool focus = true}) async {
    final name = channelName.trim().toLowerCase();
    if (name.isEmpty || _names.contains(name)) return false;
    _names.add(name);
    _selected = name;
    notifyListeners();
    await Future<void>.value();
    notifyListeners();
    return true;
  }
}

class _FakeComposer with _Unimplemented implements ComposerController {
  int focuses = 0;

  @override
  void focus() => focuses++;

  @override
  void refreshCooldown() {}

  @override
  void onChannelChanged() {}
}

class _FakeThreads with _Unimplemented implements ThreadPanels {
  @override
  void clearOpenThread() {}
}

class _FakeBroadcastWidgets with _Unimplemented implements BroadcastWidgets {}

class _FakeNotifications with _Unimplemented implements NotificationService {}

void main() {
  group('ChannelManager shell dirtying', () {
    test(
      'membership, order, selection and add focus dirty the shell',
      () async {
        final session = _FakeSession(
          names: const ['one', 'two'],
          selected: 'one',
        );
        final composer = _FakeComposer();
        final channelNotifier = ValueNotifier<List<String>>(['one', 'two']);
        final selectedTabIndex = ValueNotifier(0);
        final atBottom = <String, ValueNotifier<bool>>{};
        var dirty = 0;
        final manager = ChannelManager(
          session: session,
          composer: composer,
          threads: _FakeThreads(),
          broadcastWidgets: _FakeBroadcastWidgets(),
          tileCache: {},
          channelNotifier: channelNotifier,
          selectedTabIndex: selectedTabIndex,
          isMounted: () => true,
          markDirty: () => dirty++,
          mutate: (fn) => fn(),
          closePanel: () async {},
          atBottomNotifier: (channel) =>
              atBottom.putIfAbsent(channel, () => ValueNotifier(true)),
          disposeChannelNotifiers: (_) {},
          forgetAtBottomNotifier: (_) {},
          forgetSearch: (_) {},
          invalidateCaches: () {},
          notificationService: _FakeNotifications(),
          mentionPush: () => false,
        );
        addTearDown(() {
          manager.dispose();
          session.dispose();
          channelNotifier.dispose();
          selectedTabIndex.dispose();
          for (final notifier in atBottom.values) {
            notifier.dispose();
          }
        });
        // Content-only notifies repaint rows without rebuilding the strip.
        session.emit();
        session.emit();
        expect(dirty, 0);
        expect(channelNotifier.value, ['one', 'two']);
        expect(selectedTabIndex.value, 0);
        expect(composer.focuses, 0);

        session.reorder(['two', 'one']);
        session.emit();
        expect(dirty, 1);
        expect(channelNotifier.value, ['two', 'one']);
        expect(selectedTabIndex.value, 1);

        session.select('two');
        session.emit();
        expect(dirty, 2);
        expect(selectedTabIndex.value, 0);

        await manager.addChannel('three');
        expect(dirty, 3);
        expect(channelNotifier.value, ['two', 'one', 'three']);
        expect(selectedTabIndex.value, 2);
        expect(atBottom['three']?.value, isTrue);
        expect(composer.focuses, 1);

        session.emit();
        expect(dirty, 3, reason: 'the post-subscribe notify is content-only');

        manager.commitChannelSelection(0, rebuild: false);
        session.emit();
        expect(dirty, 3, reason: 'selection already committed its own UI path');

        await manager.addChannel('', focus: true);
        session.emit();
        expect(dirty, 3);
        expect(
          composer.focuses,
          1,
          reason: 'a failed add must not retain focus',
        );
      },
    );
  });
}
