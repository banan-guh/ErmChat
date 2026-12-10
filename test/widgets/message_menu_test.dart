import 'package:ermchat/l10n/app_localizations.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/sheets/message_menu.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('message menu block action', () {
    testWidgets('block calls back with the author login', (tester) async {
      final blocked = <String>[];
      final menus = MessageMenus(
        findThreadRoot: (_) => null,
        showThreadView: (_) async {},
        startReply: (_) {},
        canModerate: (_) => false,
        pinMessage: (_, _) {},
        deleteMessage: (_, _) {},
        blockUser: (_, msg) async {
          blocked.add(msg.login);
        },
      );
      final msg = TwitchMessage(login: 'troll', displayName: 'Troll', text: 'hi', messageId: 'm1', channel: 'test');

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (ctx) => TextButton(onPressed: () => menus.showMessageMenu(ctx, msg), child: const Text('open')),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(lookupAppLocalizations(const Locale('en')).block));
      await tester.pumpAndSettle();

      expect(blocked, ['troll'], reason: 'block must receive the message author login');
    });
  });
}
