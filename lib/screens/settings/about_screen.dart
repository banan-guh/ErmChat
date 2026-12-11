import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/l10n.dart';
import '../../util/log.dart';
import '../../services/fake_chat_feed.dart';
import '../../widgets/app_snack.dart';
import '../../widgets/sheet_grabber.dart';
import 'dev_settings_screen.dart';
import 'settings_page.dart';

class AboutScreen extends StatefulWidget {
  final FakeChatFeed? fakeChat;

  const AboutScreen({super.key, this.fakeChat});

  @override
  State<AboutScreen> createState() => _AboutScreenState();
}

class _AboutScreenState extends State<AboutScreen> {
  String? _version;
  bool _failed = false;
  int _tapCount = 0;

  @override
  void initState() {
    super.initState();
    _loadVersion();
  }

  Future<void> _loadVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (mounted) {
        setState(() => _version = '${info.version}+${info.buildNumber}');
      }
    } catch (_) {
      logDebug('[AboutScreen] failed to load package info');
      if (mounted) setState(() => _failed = true);
    }
  }

  void _handleTap() {
    _tapCount++;
    if (_tapCount >= 7) {
      _tapCount = 0;
      Navigator.push(context, MaterialPageRoute(builder: (_) => DevSettingsScreen(fakeChat: widget.fakeChat)));
    }
  }

  /// Legal and contact links, kept off the About page so the identity block
  /// stays the whole page.
  Future<void> _showLegal() => showSettingsSheet<void>(context, (sheetContext) {
    final l = sheetContext.l10n;
    void close(VoidCallback action) {
      Navigator.pop(sheetContext);
      action();
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SheetGrabber(),
          const SizedBox(height: 8),
          ListTile(
            leading: const Icon(Icons.privacy_tip_outlined),
            title: Text(l.privacyPolicy),
            onTap: () => close(() => _openLink(_privacyUrl)),
          ),
          ListTile(
            leading: const Icon(Icons.gavel_outlined),
            title: Text(l.termsOfService),
            onTap: () => close(() => _openLink(_termsUrl)),
          ),
          ListTile(
            leading: const Icon(Icons.mail_outline),
            title: Text(l.contact),
            onTap: () => close(() => _openLink(_contactUrl)),
          ),
          ListTile(
            leading: const Icon(Icons.description_outlined),
            title: Text(l.openSourceLicenses),
            onTap: () => close(
              () => showLicensePage(
                context: context,
                applicationName: 'ErmChat',
                applicationVersion: _failed ? null : _version,
              ),
            ),
          ),
        ],
      ),
    );
  });

  Future<void> _openLink(Uri url) async {
    // Read strings before the await so no lookup follows it.
    final l = context.l10n;
    final ok = await launchUrl(url, mode: LaunchMode.externalApplication);
    if (!ok && mounted) {
      AppSnack.show(context, l.couldNotOpenUrl('$url'));
    }
  }

  static final _privacyUrl = Uri.parse('https://banan-guh.github.io/ErmChat/');
  static final _termsUrl = Uri.parse('https://banan-guh.github.io/ErmChat/');
  static final _contactUrl = Uri.parse('mailto:kuhwalri.contact@gmail.com');

  @override
  Widget build(BuildContext context) {
    // One lookup per rebuild; rows reuse both.
    final l = context.l10n;
    final theme = Theme.of(context);
    final versionText = l.versionValue(_failed ? l.versionUnknown : (_version ?? l.versionLoading));
    return SettingsPage(
      title: Text(l.pageAbout),
      body: Column(
        children: [
          Expanded(
            child: InkWell(
              onTap: _handleTap,
              child: SizedBox.expand(
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('ErmChat', style: theme.textTheme.titleLarge),
                      const SizedBox(height: 4),
                      Text(versionText, style: theme.textTheme.bodyMedium),
                    ],
                  ),
                ),
              ),
            ),
          ),
          SettingsNavTile(icon: Icons.policy_outlined, title: l.legal, onTap: _showLegal),
        ],
      ),
    );
  }
}
