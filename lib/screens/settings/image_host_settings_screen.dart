import 'package:material_ui/material_ui.dart';

import '../../l10n/l10n.dart';
import '../../services/image_embed_hosts.dart';
import '../../widgets/app_snack.dart';
import '../../widgets/dialogs.dart';
import 'settings_page.dart';

/// Lets the user manage the hosts whose extensionless links count as raw
/// image serves, e.g. `kappa.lol/abc`.
class ImageHostSettingsScreen extends StatefulWidget {
  const ImageHostSettingsScreen({super.key});

  @override
  State<ImageHostSettingsScreen> createState() => _ImageHostSettingsScreenState();
}

class _ImageHostSettingsScreenState extends State<ImageHostSettingsScreen> {
  Future<void> _add(BuildContext context) async {
    final l = context.l10n;
    final value = await showTextDialog(
      context,
      title: l.addImageHost,
      label: l.imageHosts,
      helper: l.imageHostHint,
      confirmLabel: l.add,
      validate: (v) => ImageEmbedHosts.normalize(v).isEmpty ? l.imageHostHint : null,
    );
    if (value != null) ImageEmbedHosts.instance.add(value);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return SettingsPage(
      title: Text(l.imageHosts),
      actions: [
        IconButton(
          icon: const Icon(Icons.restore),
          tooltip: l.restoreDefaults,
          onPressed: () => _confirmRestore(context),
        ),
      ],
      floatingActionButton: FloatingActionButton(onPressed: () => _add(context), child: const Icon(Icons.add)),
      body: ListenableBuilder(
        listenable: ImageEmbedHosts.instance,
        builder: (context, _) {
          final entries = ImageEmbedHosts.instance.entries;
          return ListView(
            padding: const EdgeInsets.only(bottom: 80),
            children: [
              Padding(padding: const EdgeInsets.fromLTRB(16, 16, 16, 4), child: Text(l.imageHostsHint)),
              for (final entry in entries)
                ListTile(
                  title: Text(entry),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline),
                    tooltip: l.remove,
                    onPressed: () {
                      ImageEmbedHosts.instance.remove(entry);
                      AppSnack.show(
                        context,
                        l.entryRemoved,
                        actionLabel: l.undo,
                        onAction: () => ImageEmbedHosts.instance.add(entry),
                      );
                    },
                  ),
                ),
              if (entries.isEmpty) Padding(padding: const EdgeInsets.all(16), child: Text(l.noEntriesYet)),
            ],
          );
        },
      ),
    );
  }

  Future<void> _confirmRestore(BuildContext context) async {
    final l = context.l10n;
    final confirmed = await confirmDialog(
      context,
      title: l.restoreDefaultsTitle,
      message: l.restoreImageHostsMessage,
      confirmLabel: l.restore,
    );
    if (confirmed) {
      ImageEmbedHosts.instance.restoreDefaults();
      if (context.mounted) {
        AppSnack.show(context, l.restoreDefaultsDone);
      }
    }
  }
}
