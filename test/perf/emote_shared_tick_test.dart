import 'dart:async';

import 'package:ermchat/widgets/emote_url_provider.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('64 emotes due on one frame share a single tick timer', () {
    fakeAsync((async) {
      var fired = 0;
      final handles = <Timer>[];
      for (var i = 0; i < 64; i++) {
        handles.add(EmoteUrlProvider.runOnTick(1000000, () => fired++));
      }

      expect(async.pendingTimers.length, lessThanOrEqualTo(2), reason: '64 emotes must not create 64 tick timers');
      expect(handles.toSet().length, 64, reason: 'each emote gets its own handle in the shared bucket');

      async.elapse(const Duration(milliseconds: 1100));

      expect(fired, 64);
      expect(async.pendingTimers, isEmpty);
      expect(handles.where((h) => h.isActive), isEmpty, reason: 'every handle fires once on the shared tick');
    });
  });
}
