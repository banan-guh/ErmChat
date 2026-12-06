import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkify/linkify.dart';
import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/panels/search.dart';
import 'package:ermchat/util/chat_search.dart';
import 'package:ermchat/util/chat_text.dart';
import 'package:ermchat/util/timestamp_formatter.dart';
import 'package:ermchat/widgets/emote_text.dart';
import 'package:ermchat/widgets/link_whitelist.dart';
import 'package:ermchat/services/link_whitelist.dart';
import 'package:ermchat/util/thread_utils.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('repeated sends toggle an invisible suffix', () {
    var wire = bypassTextDuplicate('hello', null);
    expect(wire, 'hello');
    wire = bypassTextDuplicate('hello', wire);
    expect(wire, 'hello \u034F');
    wire = bypassTextDuplicate('hello', wire);
    expect(wire, 'hello');
  });

  // Fixed local time: 2026-08-06 03:05:09 in the host's local time zone.
  final pm = DateTime(2026, 8, 6, 15, 5, 9);

  group('formatTimestamp', () {
    test('tokens outside the presets keep their letters', () {
      // One pass, longest token first, so this matches the replaceAll chain
      // it replaced for imported or hand-written formats too.
      expect(formatTimestamp(pm, 'H:m'), '15:m');
      expect(formatTimestamp(pm, 'a H'), 'PM 15');
      expect(formatTimestamp(pm, 'HHH'), '1515');
      expect(formatTimestamp(pm, 'hhh'), '033');
      expect(formatTimestamp(pm, 'xHx'), 'x15x');
      expect(formatTimestamp(pm, 'M:s'), 'M:s');
      expect(formatTimestamp(pm, ''), '');
    });
  });

  group('WhitelistLinkifier split links', () {
    const options = LinkifyOptions(
      humanize: false,
      looseUrl: true,
      defaultToHttps: true,
    );

    List<LinkifyElement> runLinkifier(String text, List<String> whitelist) {
      return WhitelistLinkifier(whitelist).parse([TextElement(text)], options);
    }

    List<UrlElement> urlsOf(String text, List<String> whitelist) =>
        runLinkifier(text, whitelist).whereType<UrlElement>().toList();

    test('links split and spaced domains to one url', () {
      const cases = [
        (
          'check example .com/ out',
          ['com'],
          'https://example.com/',
          'example .com/',
        ),
        (
          'check example. com/ out',
          ['com'],
          'https://example.com/',
          'example. com/',
        ),
        ('see example. com/foo', ['com'], 'https://example.com/foo', null),
        ('see example . com / foo', ['com'], 'https://example.com/foo', null),
        ('check example .com out', ['com'], 'https://example.com', null),
        (
          'watch kappa .lol/ABCDE now',
          ['kappa.lol'],
          'https://kappa.lol/ABCDE',
          null,
        ),
        (
          'see sub .kappa.lol/x',
          ['kappa.lol'],
          'https://sub.kappa.lol/x',
          null,
        ),
        (
          'see i .nuuls .com/ ABCD',
          ['i.nuuls.com'],
          'https://i.nuuls.com/',
          null,
        ),
      ];
      for (final (text, whitelist, url, shown) in cases) {
        final urls = urlsOf(text, whitelist);
        expect(urls, hasLength(1), reason: text);
        expect(urls.single.url, url, reason: text);
        if (shown != null) expect(urls.single.text, shown, reason: text);
      }
    });

    test('join any domain skips the whitelist but needs a path', () {
      final linked = WhitelistLinkifier(
        const [],
        joinAll: true,
      ).parse([TextElement('watch kappa .lol/ABCDE now')], options);
      expect(
        linked.whereType<UrlElement>().single.url,
        'https://kappa.lol/ABCDE',
      );
      expect(
        WhitelistLinkifier(const []).parse([
          TextElement('watch kappa .lol/ABCDE now'),
        ], options).whereType<UrlElement>(),
        isEmpty,
        reason: 'off by default',
      );
      final prose = WhitelistLinkifier(
        const [],
        joinAll: true,
      ).parse([TextElement('that was cool . lol')], options);
      expect(
        prose.whereType<UrlElement>(),
        isEmpty,
        reason: 'no path, so the sentence dot stays prose',
      );
    });

    test('long TLDs link with a path or scheme', () {
      List<UrlElement> longUrls(String text) => const LongTldLinkifier()
          .parse([TextElement(text)], options)
          .whereType<UrlElement>()
          .toList();
      expect(
        longUrls('see foo.beauty/abc now').single.url,
        'https://foo.beauty/abc',
      );
      // A longer host must not be claimed as scheme + www + a long TLD.
      expect(longUrls('https://www.youtube.com/watch?v=x'), isEmpty);
      final whole = parseTextWithLinks('https://www.youtube.com/watch?v=x');
      expect(whole, hasLength(1));
      expect(
        (whole.single as TextSpan).text,
        'https://www.youtube.com/watch?v=x',
      );
      expect(
        longUrls('see https://foo.beauty/abc.png now').single.url,
        'https://foo.beauty/abc.png',
      );
      expect(
        longUrls('foo.beauty').whereType<UrlElement>(),
        isEmpty,
        reason: 'a bare long TLD without a path stays text',
      );
    });

    test('leaves non-links, emails and scheme URLs alone', () {
      const cases = [
        ('that was nice. gg guys', ['gg']),
        ('that was cool. lol', ['lol']),
        ('hello. world', ['world']),
        ('lol that was funny', ['lol']),
        ('check example. com/ out', ['net']),
        ('check example .com/ out', ['net']),
        ('check x.com out', ['net']),
        ('mail foo@gmail.com today', ['com']),
        ('mail foo@gmail.com today', ['gmail.com']),
        ('visit https://x.com/a today', ['x.com']),
        ('visit https://example.com/a today', ['com']),
      ];
      for (final (text, whitelist) in cases) {
        expect(urlsOf(text, whitelist), isEmpty, reason: text);
      }
      final empty = runLinkifier('check example. com/ out', []);
      expect(empty.single, isA<TextElement>());
      final scheme = runLinkifier('visit https://example.com/a today', ['com']);
      expect(scheme.single.text, 'visit https://example.com/a today');
    });
  });

  group('SingleCharDomainLinkifier', () {
    const options = LinkifyOptions(
      humanize: true,
      looseUrl: true,
      defaultToHttps: true,
    );

    List<UrlElement> runSingle(String text) => const SingleCharDomainLinkifier()
        .parse([TextElement(text)], options)
        .whereType<UrlElement>()
        .toList();

    test('leaves unlisted domains, longer labels, emails and subdomains', () {
      const cases = [
        'check y.com/abc out',
        'check q.net/abc out',
        'check ax.com/abc out',
        'mail foo@gmail.com today',
        'visit www.x.com/a today',
        'visit sub.x.com/a today',
      ];
      for (final text in cases) {
        expect(runSingle(text), isEmpty, reason: text);
      }
    });

    test('keeps a balanced closing paren, drops an unmatched one', () {
      expect(runSingle('x.com/a_(b)').single.text, 'x.com/a_(b)');
      expect(runSingle('(see x.com/a)').single.text, 'x.com/a');
    });

    test('claims uppercase scheme URLs whole', () {
      final elements = const SingleCharDomainLinkifier().parse([
        TextElement('visit HTTPS://X.COM/A today'),
      ], options);
      final urls = elements.whereType<UrlElement>().toList();
      expect(urls, hasLength(1));
      expect(urls.single.originText, 'HTTPS://X.COM/A');
      expect(
        elements.whereType<TextElement>().any(
          (e) => e.text.contains('HTTPS://'),
        ),
        isFalse,
      );
    });
  });

  group('SafeEmailLinkifier', () {
    const options = LinkifyOptions(
      humanize: true,
      looseUrl: true,
      defaultToHttps: true,
    );

    List<LinkifyElement> runEmail(String text) =>
        const SafeEmailLinkifier().parse([TextElement(text)], options);

    test('leaves scheme URLs with userinfo whole', () {
      const text = 'visit https://user@host.com/x now';
      final elements = runEmail(text);
      expect(elements.whereType<EmailElement>(), isEmpty);
      expect(elements.map((e) => e.text).join(), text);
    });

    test('drops duplicate-bypass marks so they cannot wrap alone', () {
      String plain(List<InlineSpan> spans) =>
          spans.map((s) => (s as TextSpan).text).join();
      // Real message: two spaces then a CGJ from a 7TV dedupe suffix.
      expect(plain(parseTextWithLinks('Bussin eat  \u034F')), 'Bussin eat ');
      expect(plain(parseTextWithLinks('hi \u{E0000}')), 'hi ');
      // Emoji ZWJ sequences keep their joiners.
      const family = '\u{1F468}\u200D\u{1F469}\u200D\u{1F467}';
      expect(plain(parseTextWithLinks('hey $family')), 'hey $family');
    });

    test('the link guard takes domains, not prose', () {
      bool links(String text) => parseTextWithLinks(
        text,
      ).whereType<TextSpan>().any((s) => s.recognizer != null);

      for (final text in [
        'example.com',
        'see example.com.',
        'sub.example.co.uk/x',
        'mail foo@example.com',
      ]) {
        expect(links(text), isTrue, reason: text);
      }
      for (final text in [
        'Wait. What. Fine.',
        'end.Next',
        'e.g. this',
        'v1.2.3',
        'a.b',
        '1.5',
      ]) {
        expect(links(text), isFalse, reason: text);
      }
    });

    test('spaced dots skip the scan while split links are off', () {
      final whitelist = LinkWhitelist.instance;
      final was = whitelist.enabled;
      whitelist.enabled = false;
      addTearDown(() => whitelist.enabled = was);
      final spans = parseTextWithLinks(
        'watch example .com/ out',
        linkWhitelist: const ['com'],
      );
      expect(
        spans.whereType<TextSpan>().any((s) => s.recognizer != null),
        isFalse,
      );
    });

    test('split links only reach the linkifier for whitelisted hosts', () {
      final state = LinkWhitelist.instance;
      final wasEnabled = state.enabled;
      final wasJoin = state.joinAll;
      state.enabled = true;
      state.joinAll = false;
      addTearDown(() {
        state.enabled = wasEnabled;
        state.joinAll = wasJoin;
      });

      bool links(String text, List<String> white) => parseTextWithLinks(
        text,
        linkWhitelist: white,
      ).whereType<TextSpan>().any((s) => s.recognizer != null);

      expect(links('watch example .com/ out', const ['com']), isTrue);
      expect(
        links('watch example .xyz/ out', const ['com']),
        isFalse,
        reason: 'an off-whitelist fracture is prose, not a link',
      );
      expect(links('well . that', const ['com']), isFalse);
      expect(links('watch kappa .lol/ABC', const ['kappa.lol']), isTrue);
    });

    test('email spans are tappable and report the address', () {
      String? tapped;
      final spans = parseTextWithLinks(
        'mail foo@gmail.com today',
        onEmailTap: (email) => tapped = email,
      );
      final emailSpan = spans.whereType<TextSpan>().firstWhere(
        (s) => s.recognizer != null,
      );
      expect(emailSpan.text, 'foo@gmail.com');
      (emailSpan.recognizer! as TapGestureRecognizer).onTap!();
      expect(tapped, 'foo@gmail.com');
    });
  });

  group('chat search matching', () {
    TwitchMessage searchMsg(
      String text, {
      String login = 'xqc',
      String? displayName,
      bool isSystem = false,
    }) => TwitchMessage(
      login: login,
      displayName: displayName ?? login,
      text: text,
      channel: 'test',
      isSystem: isSystem,
    );

    test('a longer query narrows only when its matches are a subset', () {
      bool narrows(String now, String before, [ChatSearchScope? scope]) =>
          ChatQuery.parse(
            now,
            scope ?? ChatSearchScope.messages,
          ).narrows(ChatQuery.parse(before, scope ?? ChatSearchScope.messages));
      expect(narrows('eerm', 'eer'), isTrue);
      expect(narrows('ee', 'eer'), isFalse, reason: 'deleting widens');
      expect(narrows('user:bo', 'user:b'), isTrue);
      expect(narrows('user:b hi', 'user:b'), isTrue);
      expect(
        narrows('user:b', 'user'),
        isFalse,
        reason: 'typing a keyword is a new search',
      );
      expect(narrows('hi', 'user:b hi'), isFalse);
      expect(narrows('bob', 'bo', ChatSearchScope.all), isTrue);
      expect(narrows('bo', '', ChatSearchScope.all), isFalse);
    });

    test('scopes decide whether text or sender is matched', () {
      const any = ChatSearchFilter(query: 'sys');
      expect(searchMatches(searchMsg('sys', isSystem: true), any), isFalse);

      const messages = ChatSearchFilter(
        query: 'bob',
        scope: ChatSearchScope.messages,
      );
      expect(searchMatches(searchMsg('hi bob'), messages), isTrue);
      expect(searchMatches(searchMsg('hi', login: 'bob'), messages), isFalse);

      const chatters = ChatSearchFilter(
        query: 'bob',
        scope: ChatSearchScope.chatters,
      );
      expect(searchMatches(searchMsg('hi', login: 'bob'), chatters), isTrue);
      expect(searchMatches(searchMsg('hi bob'), chatters), isFalse);

      const kappa = ChatSearchFilter(
        query: 'kappa',
        scope: ChatSearchScope.chatters,
      );
      expect(
        searchMatches(searchMsg('hi', displayName: 'KappaKid'), kappa),
        isTrue,
        reason: 'display names match case-insensitively',
      );

      final timeout = searchMsg('mod timed out bob', isSystem: true);
      expect(searchMatches(timeout, chatters), isTrue);
      expect(
        searchMatches(timeout, messages),
        isFalse,
        reason: 'only chatter searches show system rows',
      );

      const both = ChatSearchFilter(query: 'hi user:BOB there');
      expect(searchMatches(searchMsg('hi there', login: 'bob'), both), isTrue);
      expect(searchMatches(searchMsg('hi there'), both), isFalse);
      expect(searchMatches(searchMsg('hello', login: 'bob'), both), isFalse);
      expect(
        searchMatches(timeout, both),
        isFalse,
        reason: 'user: with text is a content search',
      );
      expect(
        searchMatches(timeout, const ChatSearchFilter(query: 'user:bob')),
        isTrue,
      );
    });

    test('from: is an alias for user:', () {
      const query = ChatSearchFilter(query: 'hi from:BOB there');
      expect(searchMatches(searchMsg('hi there', login: 'bob'), query), isTrue);
      expect(searchMatches(searchMsg('hi there'), query), isFalse);

      expect(ChatQuery.parse('from:b', ChatSearchScope.messages).user, 'b');
      expect(
        ChatQuery.parse(
          'from:bo',
          ChatSearchScope.messages,
        ).narrows(ChatQuery.parse('user:b', ChatSearchScope.messages)),
        isTrue,
        reason: 'the aliases parse to the same filter',
      );
    });

    test('visibleMessages reflects a message inserted mid-search', () {
      final chat = Chat();
      chat.ensure('test');
      TwitchMessage row(String text, String id) =>
          TwitchMessage(login: 'bob', text: text, messageId: id);
      chat.receive(
        'test',
        row('hello', '1'),
        maxMessages: 100,
        isSelected: true,
        ownLogin: 'me',
      );
      final search = SearchPanels(
        chat: chat,
        selectedChannel: () => 'test',
        isMounted: () => true,
        markDirty: () {},
        showInput: () => false,
        setShowInput: (_) {},
        emoteSheetOpen: () => false,
        closeEmoteSheet: () async {},
        clearComposerSuggestions: () {},
        composerFocusNode: FocusNode(),
      );
      search.open = true;
      search.setQuery('test', 'hello');
      expect(search.visibleMessages('test').length, 1);

      chat.receive(
        'test',
        row('hello again', '2'),
        maxMessages: 100,
        isSelected: true,
        ownLogin: 'me',
      );
      expect(search.visibleMessages('test').length, 2);
    });
  });

  test('resolveThreadRootId walks to the root and survives cycles', () {
    expect(resolveThreadRootId('c', {'c': 'b', 'b': 'a'}), 'a');
    expect(resolveThreadRootId('a', {'a': 'b', 'b': 'a'}), isNotEmpty);
    expect(resolveThreadRootId('a', {'a': 'a'}), 'a');
  });

  test('threadReplyTarget never picks a row without an id', () {
    TwitchMessage msg(String? id) => TwitchMessage(
      login: 'a',
      text: 'x',
      messageId: id,
      replyThreadRootId: 'r1',
      channel: 'ch',
    );
    final stripped = msg(null);
    final addressable = msg('c1');
    final root = msg('r1');

    expect(
      threadReplyTarget(
        threadMsgs: [stripped, addressable, root],
        rootId: 'r1',
        replyToRoot: false,
        channel: 'ch',
      )?.messageId,
      'c1',
    );
    expect(
      threadReplyTarget(
        threadMsgs: [stripped],
        rootId: 'r1',
        replyToRoot: false,
        channel: 'ch',
      )?.messageId,
      'r1',
    );
    expect(
      threadReplyTarget(
        threadMsgs: const [],
        rootId: 'r1',
        replyToRoot: false,
        channel: 'ch',
      )?.messageId,
      'r1',
    );
    expect(
      threadReplyTarget(
        threadMsgs: [stripped, root],
        rootId: 'r1',
        replyToRoot: true,
        channel: 'ch',
      )?.messageId,
      'r1',
    );
    expect(
      threadReplyTarget(
        threadMsgs: [stripped],
        rootId: null,
        replyToRoot: false,
        channel: 'ch',
      ),
      isNull,
    );
  });

  test('thread replies close after 24 hours', () {
    final now = DateTime.utc(2026, 11, 12, 12);
    TwitchMessage root(Duration age) => TwitchMessage(
      login: 'a',
      text: 'x',
      messageId: 'r',
      channel: 'ch',
      timestamp: now.subtract(age),
    );

    expect(
      threadRepliesOpen(root(const Duration(hours: 23, minutes: 59)), now),
      isTrue,
    );
    expect(threadRepliesOpen(root(const Duration(hours: 24)), now), isFalse);
    expect(threadRepliesOpen(null, now), isFalse);
  });
}
