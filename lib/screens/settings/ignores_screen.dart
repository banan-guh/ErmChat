import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../services/ignore_manager.dart';
import '../../widgets/app_snack.dart';
import '../../widgets/design_tokens.dart';
import 'settings_page.dart';

class IgnoresScreen extends StatefulWidget {
  const IgnoresScreen({super.key});

  @override
  State<IgnoresScreen> createState() => _IgnoresScreenState();
}

class _IgnoresScreenState extends State<IgnoresScreen> {
  IgnoreManager get _manager => IgnoreManager.instance;

  @override
  Widget build(BuildContext context) {
    return SettingsPage(
      title: Text(context.l10n.ignoresTitle),
      body: ListenableBuilder(
        listenable: _manager,
        builder: (context, _) {
          if (!_manager.loaded) {
            return const Center(child: CircularProgressIndicator());
          }
          return ListView(
            padding: const EdgeInsets.only(bottom: 24),
            children: [
              SettingsSectionHeader(context.l10n.ignoresUsersSection),
              SettingsPageIntro(context.l10n.ignoresUsersHint),
              for (final entry in _manager.users)
                _IgnoreTile(
                  entry: entry,
                  keyword: false,
                  onEdit: () => _edit(entry, keyword: false, isNew: false),
                  onDelete: () => _delete(entry, keyword: false),
                ),
              _AddTile(
                context.l10n.addUser,
                onTap: () => _edit(
                  const IgnoreEntry(id: '', pattern: ''),
                  keyword: false,
                  isNew: true,
                ),
              ),
              SettingsSectionHeader(context.l10n.ignoresKeywordsSection),
              SettingsPageIntro(context.l10n.ignoresKeywordsHint),
              for (final entry in _manager.keywords)
                _IgnoreTile(
                  entry: entry,
                  keyword: true,
                  onEdit: () => _edit(entry, keyword: true, isNew: false),
                  onDelete: () => _delete(entry, keyword: true),
                ),
              _AddTile(
                context.l10n.addKeyword,
                onTap: () => _edit(
                  const IgnoreEntry(id: '', pattern: ''),
                  keyword: true,
                  isNew: true,
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _edit(
    IgnoreEntry entry, {
    required bool keyword,
    required bool isNew,
  }) async {
    final updated = await Navigator.push<IgnoreEntry>(
      context,
      MaterialPageRoute(
        fullscreenDialog: isNew,
        builder: (_) =>
            _IgnoreEditor(entry: entry, keyword: keyword, isNew: isNew),
      ),
    );
    if (!mounted || updated == null) return;

    final entries = keyword ? _manager.keywords : _manager.users;
    final duplicate = entries.any(
      (e) =>
          e.id != updated.id &&
          e.pattern == updated.pattern &&
          e.isRegex == updated.isRegex &&
          e.caseSensitive == updated.caseSensitive &&
          e.wordBoundary == updated.wordBoundary &&
          e.block == updated.block &&
          e.replacement == updated.replacement,
    );
    if (duplicate) {
      AppSnack.show(context, context.l10n.ignoreAlreadyExists);
      return;
    }

    if (keyword) {
      _manager.upsertKeyword(updated);
    } else {
      _manager.upsertUser(updated);
    }
    _manager.save();
  }

  void _delete(IgnoreEntry entry, {required bool keyword}) {
    if (keyword) {
      _manager.removeKeyword(entry.id);
    } else {
      _manager.removeUser(entry.id);
    }
    _manager.save();
    AppSnack.show(
      context,
      keyword ? context.l10n.keywordRemoved : context.l10n.userRemoved,
      actionLabel: context.l10n.undo,
      onAction: () {
        if (keyword) {
          _manager.upsertKeyword(entry);
        } else {
          _manager.upsertUser(entry);
        }
        _manager.save();
      },
    );
  }
}

/// One rule: its pattern, the matching flags as badges, and delete. Tapping
/// anywhere else opens the editor.
class _IgnoreTile extends StatelessWidget {
  const _IgnoreTile({
    required this.entry,
    required this.keyword,
    required this.onEdit,
    required this.onDelete,
  });

  final IgnoreEntry entry;
  final bool keyword;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final flags = <String>[
      if (entry.isRegex) l.ignoreRegex,
      if (entry.caseSensitive) l.ignoreCaseSensitive,
      if (entry.wordBoundary) l.ignoreWholeWord,
    ];
    final mode = keyword
        ? entry.block
              ? l.ignoreBlocks
              : l.ignoreReplacedWith(entry.replacement ?? '***')
        : null;
    return ListTile(
      leading: Icon(
        keyword
            ? entry.block
                  ? Icons.block
                  : Icons.find_replace
            : Icons.person_off_outlined,
      ),
      title: Text(entry.pattern.isEmpty ? l.noPattern : entry.pattern),
      subtitle: mode == null && flags.isEmpty
          ? null
          : Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  if (mode != null) _Flag(mode),
                  for (final flag in flags) _Flag(flag),
                ],
              ),
            ),
      trailing: IconButton(
        icon: const Icon(Icons.delete_outline),
        tooltip: l.delete,
        onPressed: onDelete,
      ),
      onTap: onEdit,
    );
  }
}

/// Small muted badge naming one matching flag.
class _Flag extends StatelessWidget {
  const _Flag(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(Radii.small),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

class _AddTile extends StatelessWidget {
  const _AddTile(this.label, {required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    return ListTile(
      leading: SizedBox(width: 28, child: Icon(Icons.add, color: color)),
      title: Text(label, style: TextStyle(color: color)),
      onTap: onTap,
    );
  }
}

/// Full-page editor: the pattern and mode stay visible, the matching flags
/// fold into Advanced. A page instead of a dialog leaves room for the
/// keyboard and the error line.
class _IgnoreEditor extends StatefulWidget {
  const _IgnoreEditor({
    required this.entry,
    required this.keyword,
    required this.isNew,
  });

  final IgnoreEntry entry;
  final bool keyword;
  final bool isNew;

  @override
  State<_IgnoreEditor> createState() => _IgnoreEditorState();
}

class _IgnoreEditorState extends State<_IgnoreEditor> {
  late final _patternCtrl = TextEditingController(text: widget.entry.pattern);
  late final _replacementCtrl = TextEditingController(
    text: widget.entry.replacement ?? '***',
  );
  late bool _isRegex = widget.entry.isRegex;
  late bool _caseSensitive = widget.entry.caseSensitive;
  late bool _wholeWord = widget.entry.wordBoundary;
  late bool _block = widget.entry.block;

  bool get _keyword => widget.keyword;
  String get _pattern => _patternCtrl.text.trim();

  String? get _patternError {
    if (!_isRegex || _pattern.isEmpty) return null;
    try {
      RegExp(_pattern);
      return null;
    } on FormatException {
      return context.l10n.ignoreInvalidRegex;
    }
  }

  bool get _canSave => _pattern.isNotEmpty && _patternError == null;

  String get _patternLabel {
    if (_isRegex) {
      return _keyword
          ? context.l10n.keywordOrRegex
          : context.l10n.usernameOrRegex;
    }
    return _keyword ? context.l10n.wordOrPhrase : context.l10n.username;
  }

  String get _title {
    if (_keyword) {
      return widget.isNew ? context.l10n.newKeyword : context.l10n.editKeyword;
    }
    return widget.isNew ? context.l10n.newUser : context.l10n.editUser;
  }

  @override
  void dispose() {
    _patternCtrl.dispose();
    _replacementCtrl.dispose();
    super.dispose();
  }

  void _save() {
    if (!_canSave) return;
    Navigator.pop(
      context,
      IgnoreEntry(
        id: widget.isNew
            ? DateTime.now().microsecondsSinceEpoch.toString()
            : widget.entry.id,
        pattern: _pattern,
        isRegex: _isRegex,
        caseSensitive: _caseSensitive,
        wordBoundary: _keyword && !_isRegex && _wholeWord,
        block: _keyword && _block,
        replacement: _keyword && !_block ? _replacementCtrl.text.trim() : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_title),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: TextButton(
              onPressed: _canSave ? _save : null,
              child: Text(widget.isNew ? context.l10n.add : context.l10n.save),
            ),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
          children: [
            TextField(
              controller: _patternCtrl,
              autofocus: widget.isNew,
              autocorrect: false,
              textInputAction: TextInputAction.done,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: _patternLabel,
                border: const OutlineInputBorder(),
                errorText: _patternError,
              ),
            ),
            if (_keyword) ...[
              const SizedBox(height: 20),
              SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: [
                  ButtonSegment(
                    value: false,
                    label: Text(context.l10n.ignoreModeReplace),
                  ),
                  ButtonSegment(value: true, label: Text(context.l10n.block)),
                ],
                selected: {_block},
                onSelectionChanged: (s) => setState(() => _block = s.first),
              ),
              const SizedBox(height: 16),
              if (_block)
                Text(
                  context.l10n.blockMessageHint,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                )
              else
                TextField(
                  controller: _replacementCtrl,
                  decoration: InputDecoration(
                    labelText: context.l10n.replaceWith,
                    helperText: context.l10n.replaceWithHint,
                    border: const OutlineInputBorder(),
                  ),
                ),
            ],
            const SizedBox(height: 16),
            ExpansionTile(
              title: Text(context.l10n.advanced),
              tilePadding: EdgeInsets.zero,
              childrenPadding: EdgeInsets.zero,
              initiallyExpanded: _isRegex || _caseSensitive || _wholeWord,
              children: [
                _toggle(
                  context.l10n.regularExpression,
                  _isRegex,
                  (v) => setState(() => _isRegex = v),
                ),
                _toggle(
                  context.l10n.caseSensitive,
                  _caseSensitive,
                  (v) => setState(() => _caseSensitive = v),
                ),
                if (_keyword && !_isRegex)
                  _toggle(
                    context.l10n.wholeWord,
                    _wholeWord,
                    (v) => setState(() => _wholeWord = v),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _toggle(String title, bool value, ValueChanged<bool> onChanged) =>
      SwitchListTile(
        dense: true,
        contentPadding: EdgeInsets.zero,
        title: Text(title),
        value: value,
        onChanged: onChanged,
      );
}
