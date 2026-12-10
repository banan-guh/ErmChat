import 'dart:async';

import 'package:material_ui/material_ui.dart';
import '../../irc/proxy_config.dart';
import '../../l10n/l10n.dart';
import '../../util/settings.dart';
import 'prefs_tiles.dart';
import 'settings_page.dart';

/// Chat proxy (ermchat-server) opt-in. Persists on every change; the read
/// socket picks it up on app restart.
class ProxySettingsScreen extends StatefulWidget {
  const ProxySettingsScreen({super.key});

  @override
  State<ProxySettingsScreen> createState() => _ProxySettingsScreenState();
}

class _ProxySettingsScreenState extends State<ProxySettingsScreen> {
  final TextEditingController _urlController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    await Settings.bind();
    if (!mounted) return;
    final saved = Settings.proxyUrl.value;
    // The field starts empty, so skip the rebuild when nothing is saved.
    if (_urlController.text == saved) return;
    setState(() => _urlController.text = saved);
  }

  Future<void> _commitUrl() async {
    await Settings.proxyUrl.set(_urlController.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return SettingsPage(
      title: Text(l.chatProxy),
      body: ValueListenableBuilder<bool>(
        valueListenable: Settings.proxyEnabled,
        builder: (context, enabled, _) {
          final trimmed = _urlController.text.trim();
          final insecure = enabled && trimmed.isNotEmpty && ProxyConfig(url: trimmed).insecure;
          return ListView(
            children: [
              SettingSwitch(Settings.proxyEnabled),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: TextField(
                  controller: _urlController,
                  enabled: enabled,
                  decoration: InputDecoration(
                    labelText: l.proxyUrl,
                    hintText: 'ws://192.168.1.10:8080/ws',
                    errorText: insecure ? l.proxyInsecure : null,
                  ),
                  keyboardType: TextInputType.url,
                  onChanged: (_) {
                    setState(() {});
                    unawaited(_commitUrl());
                  },
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
