import 'package:ermchat/util/chrome_theme.dart';
import 'package:ermchat/util/prefs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('old lines map emote and send onto the field row', () {
    // Lines saved before the field row carry s= and maybe e=, never c=. An
    // island with a row and send out of it was compact on a phone, which
    // kept both buttons in the field.
    final cases =
        <(String, String, List<FieldItem>, List<FieldItem>, SendPlace, bool)>[
          (
            'send in field, no row',
            'ermchat-theme:1;h=s;t=sv;s=f',
            [FieldItem.emote],
            [FieldItem.send],
            SendPlace.field,
            false,
          ),
          (
            'send in field, emote in row',
            'ermchat-theme:1;h=s;t=sv;s=f;e=r',
            [FieldItem.emote],
            [FieldItem.send],
            SendPlace.field,
            true,
          ),
          (
            'send in column',
            'ermchat-theme:1;h=s;t=sv;s=c',
            [FieldItem.emote],
            [FieldItem.send],
            SendPlace.field,
            true,
          ),
          (
            'unknown emote place follows send',
            'ermchat-theme:1;h=s;t=sv;s=c;e=z',
            [FieldItem.emote],
            [FieldItem.send],
            SendPlace.field,
            true,
          ),
          (
            'send in row kept the row up while typing',
            'ermchat-theme:1;h=s;t=sv;s=r',
            [],
            [],
            SendPlace.row,
            false,
          ),
          (
            'edge to edge never hid its row',
            'ermchat-theme:1;h=s;t=sv;s=c;f=F',
            [],
            [],
            SendPlace.column,
            false,
          ),
          (
            'edge to edge, emote placed in the field',
            'ermchat-theme:1;h=s;t=sv;s=c;e=f;f=F',
            [FieldItem.emote],
            [],
            SendPlace.column,
            false,
          ),
          (
            'row actions make a row',
            'ermchat-theme:1;h=s;t=v;r=s;s=f',
            [FieldItem.emote],
            [FieldItem.send],
            SendPlace.field,
            true,
          ),
        ];
    for (final (name, line, start, end, send, compact) in cases) {
      final spec = ChromeThemeSpec.decode(line)!;
      expect(spec.fieldStart, start, reason: '$name: field start');
      expect(spec.fieldEnd, end, reason: '$name: field end');
      expect(spec.send, send, reason: '$name: send');
      expect(spec.compact, compact, reason: '$name: compact');
    }
  });

  test('compact send placement survives a save', () {
    // Shipped bug: a side send stayed out of the field under compact,
    // stranded beside the collapsed row.
    final compact = ChromeThemeSpec.blank.copyWith(
      fieldStart: [],
      fieldEnd: [],
      sendAside: SendPlace.column,
      compact: true,
    );
    expect(compact.fitted().fieldEnd, [FieldItem.send]);

    // Shipped bug: turning compact off kept send in the field after a save
    // forgot that compact had pulled it there.
    for (final aside in [SendPlace.row, SendPlace.column]) {
      final pulled = ChromeThemeSpec.blank
          .copyWith(fieldEnd: [], sendAside: aside)
          .copyWith(compact: true)
          .fitted();
      final saved = ChromeThemeSpec.decode(pulled.encode())!;
      expect(
        saved.copyWith(compact: false).fitted().send,
        aside,
        reason: 'compact off after a save returns send to $aside',
      );
      expect(
        saved
            .placePart(ComposerPart.send, PartPlace.fieldStart)
            .copyWith(compact: false)
            .fitted()
            .send,
        SendPlace.field,
        reason: 'send placed by hand stays put',
      );
    }
  });

  test('a mangled line decodes to null or something usable', () {
    for (final bad in ['', 'hello', 'ermchat-theme:1', 'ermchat-theme:2;h=s']) {
      expect(ChromeThemeSpec.decode(bad), isNull, reason: bad);
    }
    // Unknown letters drop; an action placed twice keeps its first place.
    final spec = ChromeThemeSpec.decode('ermchat-theme:1;h=s;t=sZs;r=s;s=q')!;
    expect(spec.stripActions, [ChromeAction.settings]);
    expect(spec.rowStart, isEmpty);
    expect(spec.send, SendPlace.field);
    expect(spec.reachesSettings, isTrue);
    // It still needs a view path; normalizing gives it one.
    expect(spec.normalized().isUsable, isTrue);
    // %FF is not valid UTF-8, so Uri.decodeComponent throws on a crafted
    // paste; the name decodes empty.
    final badName = ChromeThemeSpec.decode('ermchat-theme:1;n=%FF;h=s;t=s')!;
    expect(badName.name, isEmpty);
    expect(badName.header, HeaderStyle.strip);
  });

  test('removeBlock keeps settings and a view path reachable', () {
    const strip = ChromeThemeSpec(
      header: HeaderStyle.strip,
      stripActions: [ChromeAction.settings, ChromeAction.viewMenu],
    );
    final viaOverflow = strip.copyWith(
      stripActions: [ChromeAction.viewMenu, ChromeAction.overflow],
    );
    final cases = <(String, ChromeThemeSpec, ChromeAction, LayoutBlock?)>[
      (
        'settings with no menu',
        strip,
        ChromeAction.settings,
        LayoutBlock.settings,
      ),
      (
        'view menu with no overflow',
        strip,
        ChromeAction.viewMenu,
        LayoutBlock.viewPath,
      ),
      (
        'overflow carries settings',
        viaOverflow,
        ChromeAction.overflow,
        LayoutBlock.settings,
      ),
      ('unplaced action', strip, ChromeAction.threads, null),
      (
        'settings behind overflow may go',
        strip.copyWith(
          stripActions: [
            ChromeAction.settings,
            ChromeAction.viewMenu,
            ChromeAction.overflow,
          ],
        ),
        ChromeAction.settings,
        null,
      ),
    ];
    for (final (name, spec, action, block) in cases) {
      expect(spec.removeBlock(action), block, reason: name);
    }
  });

  group('chromeTheme pref', () {
    test('a stale custom key repairs to the default preset', () async {
      SharedPreferences.setMockInitialValues({
        'chrome_theme': 'custom:3',
        'chrome_themes_custom': [ChromeThemeSpec.blank.encode()],
      });
      final prefs = await Prefs.load();
      expect(prefs.chromeThemeKey, ChromeTheme.ermchat.name);
      expect(prefs.raw.getString('chrome_theme'), ChromeTheme.ermchat.name);
    });

    test('a stored locked theme reads back usable', () async {
      SharedPreferences.setMockInitialValues({
        'chrome_theme': 'custom:0',
        'chrome_themes_custom': [
          const ChromeThemeSpec(
            header: HeaderStyle.strip,
            stripActions: [],
          ).encode(),
        ],
      });
      final prefs = await Prefs.load();
      expect(prefs.chromeTheme.isUsable, isTrue);
    });
  });
}
