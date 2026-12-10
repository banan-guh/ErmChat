import 'package:material_ui/material_ui.dart';

import '../../l10n/l10n.dart';
import '../../services/link_whitelist.dart';
import '../../util/settings.dart';
import '../../widgets/app_snack.dart';
import '../../widgets/dialogs.dart';
import 'settings_page.dart';
import 'settings_search.dart';
import '../../widgets/design_tokens.dart';

/// Lets the user manage the link-whitelist used to linkify bare/short domains
/// (e.g. `kappa.lol`) that stock linkify skips. Entries are auto-classified as
/// a TLD (`lol` -> any `*.lol`) or a full domain (`kappa.lol` -> that domain
/// plus subdomains); the type is shown as a badge so the behavior is obvious.
class LinkWhitelistSettingsScreen extends StatefulWidget {
  const LinkWhitelistSettingsScreen({super.key});

  @override
  State<LinkWhitelistSettingsScreen> createState() => _LinkWhitelistSettingsScreenState();
}

class _LinkWhitelistSettingsScreenState extends State<LinkWhitelistSettingsScreen> {
  static const List<String> _examples = ['lol', 'gg', 'tv', 'kappalol.com', 'kappa.lol', 'gachi.gay', 'youtu.be'];

  Future<void> _add(BuildContext context) async {
    final l = context.l10n;
    final value = await showTextDialog(
      context,
      title: l.addLink,
      label: l.domainOrTld,
      helper: l.domainOrTldHint,
      confirmLabel: l.add,
      validate: (v) => LinkWhitelist.normalize(v).isEmpty ? l.domainOrTldHint : null,
    );
    if (value != null) LinkWhitelist.instance.add(value);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l = context.l10n;
    final whitelist = LinkWhitelist.instance;
    return SettingsPage(
      title: Text(l.splitLinkWhitelist),
      actions: [
        IconButton(
          icon: const Icon(Icons.restore),
          tooltip: l.restoreDefaults,
          onPressed: () => _confirmRestore(context),
        ),
      ],
      // The in-page switch flips enabled without rebuilding the screen.
      floatingActionButton: ListenableBuilder(
        listenable: whitelist,
        builder: (context, _) => FloatingActionButton(
          onPressed: whitelist.enabled ? () => _add(context) : null,
          child: const Icon(Icons.add),
        ),
      ),
      body: ListenableBuilder(
        listenable: whitelist,
        builder: (context, _) {
          final entries = whitelist.entries;
          final enabled = whitelist.enabled;
          final joinAll = whitelist.joinAll;
          return ListView(
            padding: const EdgeInsets.only(bottom: 80),
            children: [
              Padding(padding: const EdgeInsets.fromLTRB(16, 16, 16, 4), child: Text(l.splitLinksHint)),
              SettingAnchor(
                Settings.linkWhitelistEnabled,
                child: SwitchListTile(
                  title: Text(l.enableSplitLinks),
                  value: enabled,
                  onChanged: (v) => whitelist.setEnabled(v),
                ),
              ),
              SettingAnchor(
                Settings.linkJoinAll,
                child: SwitchListTile(
                  title: Text(l.joinAnyDomain),
                  subtitle: Text(l.joinAnyDomainHint),
                  value: joinAll,
                  onChanged: enabled ? (v) => whitelist.setJoinAll(v) : null,
                ),
              ),
              IgnorePointer(
                ignoring: !enabled,
                child: Opacity(
                  opacity: enabled ? 1.0 : 0.38,
                  child: Column(
                    children: [
                      for (final entry in entries)
                        ListTile(
                          title: Text(entry),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _TypeBadge(LinkWhitelist.classify(entry)),
                              IconButton(
                                icon: const Icon(Icons.delete_outline),
                                tooltip: l.remove,
                                onPressed: () {
                                  whitelist.remove(entry);
                                  AppSnack.show(
                                    context,
                                    l.entryRemoved,
                                    actionLabel: l.undo,
                                    onAction: () => whitelist.add(entry),
                                  );
                                },
                              ),
                            ],
                          ),
                        ),
                      if (entries.isEmpty) Padding(padding: const EdgeInsets.all(16), child: Text(l.noEntriesYet)),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
                        child: Text(l.examplesTapToAdd, style: const TextStyle(fontWeight: FontWeight.bold)),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final ex in _examples)
                              if (!entries.contains(LinkWhitelist.normalize(ex)))
                                InputChip(
                                  label: Text(ex),
                                  avatar: _TypeBadge(LinkWhitelist.classify(ex)),
                                  onPressed: () => whitelist.add(ex),
                                ),
                          ],
                        ),
                      ),
                      SizedBox(height: theme.visualDensity.vertical * 2),
                    ],
                  ),
                ),
              ),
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
      message: l.restoreDefaultsMessage,
      confirmLabel: l.restore,
    );
    if (confirmed) {
      LinkWhitelist.instance.restoreDefaults();
      if (context.mounted) {
        AppSnack.show(context, l.restoreDefaultsDone);
      }
    }
  }
}

class _TypeBadge extends StatelessWidget {
  const _TypeBadge(this.type);

  final LinkType type;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final isTld = type == LinkType.tld;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: isTld ? Colors.orange.withValues(alpha: 0.18) : Colors.green.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(Radii.small),
      ),
      child: Text(
        isTld ? l.linkTypeTld : l.linkTypeDomain,
        style: TextStyle(fontSize: 11, color: isTld ? Colors.orange : Colors.green, fontWeight: FontWeight.w600),
      ),
    );
  }
}
