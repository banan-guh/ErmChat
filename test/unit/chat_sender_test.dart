import 'package:ermchat/client/session.dart';
import 'package:ermchat/irc/transport/write.dart';
import 'package:ermchat/services/chat_sender.dart';
import 'package:ermchat/services/twitch_auth.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_web_socket.dart';

class _FakeIrc extends IrcService {
  bool alive = true;
  int probes = 0;
  final sent = <(String, String, String?)>[];

  @override
  bool get isConnected => true;

  @override
  void sendMessage(
    String channelName,
    String text, {
    String? replyParentMessageId,
    String? clientNonce,
  }) {
    sent.add((channelName, text, clientNonce));
  }

  @override
  Future<bool> checkAlive({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    probes++;
    return alive;
  }
}

class _LineIrc extends IrcService {
  final lines = <String>[];

  @override
  void sendLine(String message) => lines.add(message);
}

ChatSender _makeSender(_FakeIrc irc, List<String> banners) => ChatSender(
  irc: irc,
  session: Session()..seed('viewer'),
  twitchAuth: TwitchAuth()..accessToken = 'token',
  onCommand: (_, _, _) {},
  getReplyToMsg: () => null,
  setReplyToMsg: (_) {},
  onSystemMessage: (_, _) {},
  slowModeSeconds: (_) => 0,
  selfBadges: (_) => const {},
  onBanner: banners.add,
  checkAlive: () => irc.checkAlive(),
  now: () => DateTime(2026),
);

void main() {
  test('a matching nonce cancels the notice', () {
    fakeAsync((async) {
      final irc = _FakeIrc();
      final banners = <String>[];
      final sender = _makeSender(irc, banners);
      sender.send('hello', 'chan');
      async.flushMicrotasks();
      final nonce = irc.sent.single.$3;
      expect(nonce, isNotNull);
      sender.confirmSend(nonce);
      async.elapse(const Duration(seconds: 6));
      expect(banners, isEmpty);
      expect(irc.probes, 0);
    });
  });

  test('client nonce reveals no send count', () {
    fakeAsync((async) {
      final irc = _FakeIrc();
      final sender = _makeSender(irc, []);
      sender.send('one', 'chan');
      sender.send('two', 'chan');
      async.flushMicrotasks();
      final nonces = irc.sent.map((s) => s.$3).toList();
      expect(nonces, everyElement(matches(RegExp(r'^[0-9a-f]{32}$'))));
      expect(nonces.toSet(), hasLength(2));
    });
  });

  test('no ack on live sockets raises the notice once', () {
    fakeAsync((async) {
      final irc = _FakeIrc();
      final banners = <String>[];
      final sender = _makeSender(irc, banners);
      sender.send('hello', 'chan');
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 2));
      expect(irc.probes, 1);
      async.elapse(const Duration(seconds: 3));
      expect(banners, ['Message may not have been delivered']);
      async.elapse(const Duration(seconds: 10));
      expect(banners, hasLength(1));
    });
  });

  test('a dead probe keeps the notice quiet', () {
    fakeAsync((async) {
      final irc = _FakeIrc()..alive = false;
      final banners = <String>[];
      final sender = _makeSender(irc, banners);
      sender.send('hello', 'chan');
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 10));
      expect(banners, isEmpty);
    });
  });

  test('connection loss before the deadline keeps the notice quiet', () {
    fakeAsync((async) {
      final irc = _FakeIrc();
      final banners = <String>[];
      final sender = _makeSender(irc, banners);
      sender.send('hello', 'chan');
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 1));
      sender.voidPendingSends();
      async.elapse(const Duration(seconds: 10));
      expect(banners, isEmpty);
    });
  });

  test('a NOTICE drops the pending send without a notice', () {
    fakeAsync((async) {
      final irc = _FakeIrc();
      final banners = <String>[];
      final sender = _makeSender(irc, banners);
      sender.send('hello', 'chan');
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 1));
      expect(sender.rejectSend('chan'), isNotNull);
      async.elapse(const Duration(seconds: 10));
      expect(banners, isEmpty);
    });
  });

  test('PRIVMSG carries reply and nonce in one tag prefix', () {
    final irc = _LineIrc()
      ..username = 'viewer'
      ..channel = FakeWebSocketChannel();
    irc.sendMessage(
      'chan',
      'hi',
      replyParentMessageId: 'abc',
      clientNonce: '7',
    );
    expect(
      irc.lines.single,
      '@reply-parent-msg-id=abc;client-nonce=7 PRIVMSG #chan :hi',
    );
  });
}
