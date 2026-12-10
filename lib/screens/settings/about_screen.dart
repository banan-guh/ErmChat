import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/l10n.dart';
import '../../util/log.dart';
import '../../services/fake_chat_feed.dart';
import '../../widgets/app_snack.dart';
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

  Future<void> _openLink(Uri url) async {
    final ok = await launchUrl(url, mode: LaunchMode.externalApplication);
    if (!ok && mounted) {
      AppSnack.show(context, context.l10n.couldNotOpenUrl('$url'));
    }
  }

  static final _privacyUrl = Uri.parse('https://banan-guh.github.io/ErmChat/');
  static final _termsUrl = Uri.parse('https://banan-guh.github.io/ErmChat/');
  static final _contactUrl = Uri.parse('mailto:kuhwalri.contact@gmail.com');

  @override
  Widget build(BuildContext context) {
    return SettingsPage(
      title: Text(context.l10n.pageAbout),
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
                      Text('ErmChat', style: Theme.of(context).textTheme.titleLarge),
                      const SizedBox(height: 4),
                      Text(
                        context.l10n.versionValue(
                          _failed ? context.l10n.versionUnknown : (_version ?? context.l10n.versionLoading),
                        ),
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.privacy_tip_outlined),
            title: Text(context.l10n.privacyPolicy),
            onTap: () => _openLink(_privacyUrl),
          ),
          ListTile(
            leading: const Icon(Icons.gavel_outlined),
            title: Text(context.l10n.termsOfService),
            onTap: () => _openLink(_termsUrl),
          ),
          ListTile(
            leading: const Icon(Icons.mail_outline),
            title: Text(context.l10n.contact),
            subtitle: const Text('kuhwalri.contact@gmail.com'),
            onTap: () => _openLink(_contactUrl),
          ),
          ListTile(
            leading: const Icon(Icons.description_outlined),
            title: Text(context.l10n.openSourceLicenses),
            onTap: () => showLicensePage(
              context: context,
              applicationName: 'ErmChat',
              applicationVersion: _failed ? null : _version,
            ),
          ),
        ],
      ),
    );
  }
}
