import 'package:flutter/material.dart';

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
  State<LinkWhitelistSettingsScreen> createState() =>
      _LinkWhitelistSettingsScreenState();
}

class _LinkWhitelistSettingsScreenState
    extends State<LinkWhitelistSettingsScreen> {
  static const List<String> _examples = [
    'lol',
    'gg',
    'tv',
    'kappalol.com',
    'kappa.lol',
    'gachi.gay',
    'youtu.be',
  ];

  Future<void> _add(BuildContext context) async {
    final l = context.l10n;
    final value = await showTextDialog(
      context,
      title: l.addLink,
      label: l.domainOrTld,
      helper: l.domainOrTldHint,
      confirmLabel: l.add,
      validate: (v) =>
          LinkWhitelist.normalize(v).isEmpty ? l.domainOrTldHint : null,
    );
    if (value != null) LinkWhitelist.instance.add(value);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SettingsPage(
      title: Text(context.l10n.splitLinkWhitelist),
      actions: [
        IconButton(
          icon: const Icon(Icons.restore),
          tooltip: context.l10n.restoreDefaults,
          onPressed: () => _confirmRestore(context),
        ),
      ],
      // The in-page switch flips enabled without rebuilding the screen.
      floatingActionButton: ListenableBuilder(
        listenable: LinkWhitelist.instance,
        builder: (context, _) => FloatingActionButton(
          onPressed: LinkWhitelist.instance.enabled
              ? () => _add(context)
              : null,
          child: const Icon(Icons.add),
        ),
      ),
      body: ListenableBuilder(
        listenable: LinkWhitelist.instance,
        builder: (context, _) {
          final entries = LinkWhitelist.instance.entries;
          final enabled = LinkWhitelist.instance.enabled;
          return ListView(
            padding: const EdgeInsets.only(bottom: 80),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                child: Text(context.l10n.splitLinksHint),
              ),
              SettingAnchor(
                Settings.linkWhitelistEnabled,
                child: SwitchListTile(
                  title: Text(context.l10n.enableSplitLinks),
                  value: enabled,
                  onChanged: (v) => LinkWhitelist.instance.setEnabled(v),
                ),
              ),
              SettingAnchor(
                Settings.linkJoinAll,
                child: SwitchListTile(
                  title: Text(context.l10n.joinAnyDomain),
                  subtitle: Text(context.l10n.joinAnyDomainHint),
                  value: LinkWhitelist.instance.joinAll,
                  onChanged: enabled
                      ? (v) => LinkWhitelist.instance.setJoinAll(v)
                      : null,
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
                                tooltip: context.l10n.remove,
                                onPressed: () {
                                  LinkWhitelist.instance.remove(entry);
                                  AppSnack.show(
                                    context,
                                    context.l10n.entryRemoved,
                                    actionLabel: context.l10n.undo,
                                    onAction: () =>
                                        LinkWhitelist.instance.add(entry),
                                  );
                                },
                              ),
                            ],
                          ),
                        ),
                      if (entries.isEmpty)
                        Padding(
                          padding: const EdgeInsets.all(16),
                          child: Text(context.l10n.noEntriesYet),
                        ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
                        child: Text(
                          context.l10n.examplesTapToAdd,
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final ex in _examples)
                              if (!entries.contains(
                                LinkWhitelist.normalize(ex),
                              ))
                                InputChip(
                                  label: Text(ex),
                                  avatar: _TypeBadge(
                                    LinkWhitelist.classify(ex),
                                  ),
                                  onPressed: () =>
                                      LinkWhitelist.instance.add(ex),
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
    final confirmed = await confirmDialog(
      context,
      title: context.l10n.restoreDefaultsTitle,
      message: context.l10n.restoreDefaultsMessage,
      confirmLabel: context.l10n.restore,
    );
    if (confirmed) {
      LinkWhitelist.instance.restoreDefaults();
      if (context.mounted) {
        AppSnack.show(context, context.l10n.restoreDefaultsDone);
      }
    }
  }
}

class _TypeBadge extends StatelessWidget {
  const _TypeBadge(this.type);

  final LinkType type;

  @override
  Widget build(BuildContext context) {
    final isTld = type == LinkType.tld;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: isTld
            ? Colors.orange.withValues(alpha: 0.18)
            : Colors.green.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(Radii.small),
      ),
      child: Text(
        isTld ? context.l10n.linkTypeTld : context.l10n.linkTypeDomain,
        style: TextStyle(
          fontSize: 11,
          color: isTld ? Colors.orange : Colors.green,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
