import 'dart:async';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import '../../l10n/l10n.dart';
import '../../util/log.dart';
import '../../services/fake_chat_feed.dart';
import 'dev_settings_screen.dart';
import 'settings_page.dart';

class AboutScreen extends StatefulWidget {
  final ValueChanged<bool>? onTestWidgetsChanged;
  final FakeChatFeed? fakeChat;

  const AboutScreen({super.key, this.onTestWidgetsChanged, this.fakeChat});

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
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => DevSettingsScreen(
            onTestWidgetsChanged: widget.onTestWidgetsChanged,
            fakeChat: widget.fakeChat,
          ),
        ),
      );
    }
  }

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
                      Text(
                        'ErmChat',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        context.l10n.versionValue(
                          _failed
                              ? context.l10n.versionUnknown
                              : (_version ?? context.l10n.versionLoading),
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
