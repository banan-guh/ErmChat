import 'package:flutter/foundation.dart';

import '../color_utils.dart' show Color;
import '../models/highlight_state.dart';
import '../models/ping_rule.dart';
import '../models/twitch_message.dart';
import '../util/mention.dart';
import '../util/prefs.dart';
import '../util/settings.dart';

/// Evaluates highlight rules (DankChat-style): skip self/system, blacklist, then rules.
class PingManager extends ChangeNotifier {
  /// Twitch's own paid redemptions, flagged by `msg-id` (DankChat parity).
  static const _rewardMsgIds = {'highlighted-message', 'gigantified-emote-message', 'animated-message'};

  /// Shared instance; tests construct fresh ones.
  static final PingManager instance = PingManager();

  /// Built-in message-rule types (fixed UI order).
  static const builtinMessageTypes = ['username', 'reply', 'thread', 'redemption', 'firstMsg', 'elevated', 'automod'];

  /// Badge presets (seeded disabled, DankChat-style defaults).
  static const presetBadges = <String, int>{
    'broadcaster': 0xFF4E3D14,
    'moderator': 0xFF1E4620,
    'vip': 0xFF5C1A47,
    'subscriber': 0xFF3B2E58,
    'staff': 0xFF15334A,
    'partner': 0xFF5C1A47,
    'founder': 0xFF4A2614,
    'turbo': 0xFF37474F,
  };

  List<PingRule> _rules = [];
  bool _loaded = false;
  String? _login;

  /// Active display name (learned from IRC echoes, not persisted).
  String? _displayName;

  /// Lowered [_displayName], refreshed with it; skips a lowercase per row.
  String? _lowerDisplayName;

  // Regex cache keyed by identity like [_lowerPatternCache]: rules are
  // immutable, so no per-row key string and no orphan entry on upsert.
  final Map<PingRule, RegExp> _regexCache = Map.identity();
  // Rules are immutable; keying by identity skips building a joined key on
  // every message, which cost more than the lowercasing it cached.
  final Map<PingRule, String> _lowerPatternCache = Map.identity();

  // Per-row loop guards, refreshed on rule mutation; most rows meet no
  // blacklist or user rule, so the row skips that scan entirely.
  bool _hasBlacklist = false;
  bool _hasUserRule = false;

  // Reply-participation: own message ids + thread roots (DankChat-style).
  static const _participationCap = 64;
  final Map<String, Set<String>> _ownMessageIds = {};
  final Map<String, Set<String>> _ownThreadRoots = {};

  bool get loaded => _loaded;
  List<PingRule> get rules => List.unmodifiable(_rules);

  /// The account's display name, learned from its own messages.
  String? get displayName => _displayName;

  void upsertRule(PingRule rule) {
    final i = _rules.indexWhere((r) => r.id == rule.id);
    if (i >= 0) {
      _rules[i] = rule;
    } else {
      _rules.add(rule);
    }
    _regexCache.clear();
    _lowerPatternCache.clear();
    _refreshRuleFlags();
    notifyListeners();
  }

  /// Reorders the rules in [ids] into that order, within the slots they
  /// already occupy; every other rule keeps its place. Earlier wins ties.
  void reorderRules(List<String> ids) {
    final slots = <int>[
      for (final (i, r) in _rules.indexed)
        if (ids.contains(r.id)) i,
    ];
    final byId = {for (final r in _rules) r.id: r};
    final ordered = [for (final id in ids) ?byId[id]];
    if (ordered.length != slots.length) return;
    for (final (n, i) in slots.indexed) {
      _rules[i] = ordered[n];
    }
    notifyListeners();
  }

  void removeRule(String id) {
    _rules.removeWhere((r) => r.id == id);
    _regexCache.clear();
    _lowerPatternCache.clear();
    _refreshRuleFlags();
    notifyListeners();
  }

  /// Refreshes the per-row loop guards after any membership change.
  void _refreshRuleFlags() {
    var blacklist = false;
    var user = false;
    for (final rule in _rules) {
      if (!rule.enabled) continue;
      if (rule.kind == PingRuleKind.blacklist) blacklist = true;
      if (rule.kind == PingRuleKind.user) user = true;
    }
    _hasBlacklist = blacklist;
    _hasUserRule = user;
  }

  Future<void> load() async {
    await Prefs.load();
    final raw = Settings.pingRules.value;
    if (raw == null) {
      _rules = _seedDefaults();
      await Settings.pingRules.set(encodeRules(_rules));
    } else {
      _rules = decodeRules(raw);
      _splitThreadRule();
      _ensureAutomodRule();
    }
    _regexCache.clear();
    _lowerPatternCache.clear();
    _refreshRuleFlags();
    _loaded = true;
    notifyListeners();
  }

  Future<void> save() async {
    await Prefs.load();
    await Settings.pingRules.set(encodeRules(_rules));
    notifyListeners();
  }

  List<PingRule> _seedDefaults() => [
    for (final type in builtinMessageTypes)
      PingRule(
        id: 'builtin_$type',
        kind: PingRuleKind.message,
        type: type,
        pattern: '',
        enabled: true,
        notify: type == 'username' || type == 'reply' || type == 'thread',
      ),
    for (final entry in presetBadges.entries)
      PingRule(
        id: 'preset_badge_${entry.key}',
        kind: PingRuleKind.badge,
        pattern: entry.key,
        enabled: false,
        colorArgb: entry.value,
      ),
  ];

  /// Saved rules predate the thread builtin, when the reply rule covered
  /// threads too; seed it from the reply rule so nothing changes on upgrade.
  void _splitThreadRule() {
    if (_rules.any((r) => r.id == 'builtin_thread')) return;
    final i = _rules.indexWhere((r) => r.id == 'builtin_reply');
    final reply = i < 0 ? null : _rules[i];
    _rules.insert(
      i + 1,
      PingRule(
        id: 'builtin_thread',
        kind: PingRuleKind.message,
        type: 'thread',
        enabled: reply?.enabled ?? true,
        notify: reply?.notify ?? true,
        colorArgb: reply?.colorArgb,
      ),
    );
  }

  /// Saved rules predate the automod event, which always tinted approved
  /// messages; seed it enabled so the upgrade keeps that tint.
  void _ensureAutomodRule() {
    if (_rules.any((r) => r.id == 'builtin_automod')) return;
    _rules.add(PingRule(id: 'builtin_automod', kind: PingRuleKind.message, type: 'automod', pattern: ''));
  }

  /// Sets account for matching; an identity change clears the departed
  /// account's state.
  void setAccount(String? login) {
    final next = login?.toLowerCase();
    if (next != _login) {
      _displayName = null;
      _lowerDisplayName = null;
      _ownMessageIds.clear();
      _ownThreadRoots.clear();
    }
    _login = next;
  }

  /// Learns display name from own IRC echoes for ping matching.
  void setOwnDisplayName(String? displayName) {
    final dn = displayName?.trim();
    if (dn == null || dn.isEmpty) return;
    _displayName = dn;
    _lowerDisplayName = dn.toLowerCase();
  }

  /// Registers own message id for reply-participation pings.
  void registerOwnMessage(String channel, String messageId, {String? threadRootId}) {
    if (messageId.isEmpty) return;
    final ids = _ownMessageIds.putIfAbsent(channel, () => {});
    ids.add(messageId);
    while (ids.length > _participationCap) {
      ids.remove(ids.first);
    }
    if (threadRootId != null && threadRootId.isNotEmpty) {
      final roots = _ownThreadRoots.putIfAbsent(channel, () => {});
      roots.add(threadRootId);
      while (roots.length > _participationCap) {
        roots.remove(roots.first);
      }
    }
  }

  HighlightState? evaluate(TwitchMessage msg) {
    if (!_loaded || msg.isSystem) return null;
    final selfLogin = _login;
    // Lowered once and shared by the self, blacklist and user checks.
    // Login tags arrive lowercase, so the identity check usually wins and
    // the row pays no lowercase for someone else's message.
    String? lowerLogin;
    final isSelf =
        selfLogin != null &&
        selfLogin.isNotEmpty &&
        (msg.login == selfLogin || (lowerLogin ??= msg.login.toLowerCase()) == selfLogin);
    // A self login equals [_login], so it arrives already lowered and joins
    // the shared value; logged-out rows lower once here only when a rule
    // needs it, so user checks never lowercase per rule.
    if (isSelf) {
      lowerLogin ??= msg.login;
    } else if ((_hasBlacklist || _hasUserRule) && lowerLogin == null) {
      lowerLogin = msg.login.toLowerCase();
    }
    if (_isBlacklisted(msg.login, lowerLogin)) return null;

    // Allocated on the first matching rule: most rows match nothing.
    Set<HighlightType>? types;
    Set<HighlightType>? tinting;
    var notify = false;
    // First custom color per type; the row takes the primary type's.
    Map<HighlightType, Color>? colors;
    String? lowerText;
    Set<String>? lowerBadges;

    // [rank] is the rule's own list type, which decides its color's priority
    // even when [type] files a tint-only rule as plain tint, so the type
    // ladder, never storage order, picks between lists.
    void add(PingRule rule, HighlightType type, [HighlightType? rank]) {
      (types ??= <HighlightType>{}).add(type);
      if (rule.notify && rule.mention) notify = true;
      if (!rule.tint) return;
      final r = rank ?? type;
      (tinting ??= <HighlightType>{}).add(r);
      final argb = rule.colorArgb;
      if (argb != null) {
        (colors ??= <HighlightType, Color>{}).putIfAbsent(r, () => Color(argb));
      }
    }

    for (final rule in _rules) {
      if (!rule.enabled) continue;
      switch (rule.kind) {
        case PingRuleKind.message:
          switch (rule.type) {
            case 'username':
              if (!isSelf) {
                lowerText ??= msg.text.toLowerCase();
                if (_matchesSelfName(msg, lowerText)) {
                  add(rule, rule.mention ? HighlightType.username : HighlightType.tint, HighlightType.username);
                }
              }
            case 'reply':
              if (!isSelf && _isReplyToMe(msg)) {
                add(rule, rule.mention ? HighlightType.reply : HighlightType.tint, HighlightType.reply);
              }
            case 'thread':
              if (!isSelf && _isInMyThread(msg)) {
                add(rule, rule.mention ? HighlightType.reply : HighlightType.tint, HighlightType.reply);
              }
            case 'custom':
              lowerText ??= msg.text.toLowerCase();
              if (matchesText(rule, msg.text, lowerText)) {
                add(rule, rule.mention ? HighlightType.custom : HighlightType.tint, HighlightType.custom);
              }
            case 'redemption':
              if ((msg.customRewardId?.isNotEmpty ?? false) || _rewardMsgIds.contains(msg.msgId)) {
                add(rule, HighlightType.redemption);
              }
            case 'firstMsg':
              if (msg.isFirstMessage) add(rule, HighlightType.firstMsg);
            case 'elevated':
              if (msg.pinnedPaidAmount != null) {
                add(rule, HighlightType.elevated);
              }
            case 'automod':
              if (msg.isAutomodApproved) {
                add(rule, HighlightType.automod);
              }
          }
        case PingRuleKind.user:
          if (_matchesUser(rule, msg.login, lowerLogin)) {
            add(rule, rule.mention ? HighlightType.user : HighlightType.tint, HighlightType.user);
          }
        case PingRuleKind.badge:
          final badges = msg.badges;
          if (badges != null && badges.isNotEmpty) {
            // Lowered once per row, not once per badge rule.
            lowerBadges ??= {for (final b in badges) b.setId.toLowerCase()};
            if (lowerBadges.contains(_lowerPattern(rule))) {
              add(rule, HighlightType.badge);
            }
          }
        case PingRuleKind.blacklist:
          break;
      }
    }

    final matched = types;
    if (matched == null || matched.isEmpty) return null;
    // Null means "every type tints"; an empty set means "none tint", so a
    // notify-only match keeps that distinction.
    final tinted = tinting ?? const <HighlightType>{};
    final primary = tinted.isEmpty ? null : HighlightState(types: tinted).primary;
    return HighlightState(
      types: matched,
      customColor: colors?[primary],
      notify: notify,
      tinting: tinted.length == matched.length && tinted.containsAll(matched) ? null : tinted,
    );
  }

  /// What a row needs to be a mention: text holding one of [texts], or a
  /// sender in [logins]. A superset for an archive lookup to narrow by;
  /// [evaluate] decides. Replies carry the parent's `@login`, so the
  /// username covers replies to you. Thread replies to others carry no term
  /// and stay live-only, since own thread ids last a session.
  ({List<String> texts, Set<String> logins}) mentionTerms() {
    final texts = <String>[];
    final logins = <String>{};
    final login = _login;
    for (final rule in _rules) {
      if (!rule.enabled) continue;
      switch (rule.kind) {
        case PingRuleKind.message:
          switch (rule.type) {
            case 'username' || 'reply' || 'thread':
              if (rule.mention && login != null && login.isNotEmpty) {
                texts.add(login);
              }
              final name = _displayName;
              if (rule.mention && rule.type == 'username' && name != null) {
                texts.add(name);
              }
            case 'custom' when rule.mention && rule.pattern.isNotEmpty:
              texts.add(rule.pattern);
          }
        case PingRuleKind.user when rule.mention && rule.pattern.isNotEmpty:
          logins.add(_lowerPattern(rule));
        default:
      }
    }
    return (texts: texts, logins: logins);
  }

  bool _isBlacklisted(String login, [String? lowerLogin]) {
    if (!_hasBlacklist) return false;
    for (final rule in _rules) {
      if (rule.kind == PingRuleKind.blacklist && rule.enabled && _matchesUser(rule, login, lowerLogin)) {
        return true;
      }
    }
    return false;
  }

  bool _matchesSelfName(TwitchMessage msg, String lowerText) {
    final login = _login;
    if (login == null || login.isEmpty) return false;
    if (wordMatches(msg.text, login, lowerText: lowerText, lowerName: login)) return true;
    final displayName = _lowerDisplayName;
    return displayName != null &&
        displayName != login &&
        wordMatches(msg.text, displayName, lowerText: lowerText, lowerName: displayName);
  }

  bool _isReplyToMe(TwitchMessage msg) {
    final login = _login;
    if (login == null || login.isEmpty) return false;
    final replyUser = msg.replyToUser?.toLowerCase();
    if (replyUser != null && replyUser == login) return true;
    final channel = msg.channel;
    if (channel == null) return false;
    final parentId = msg.replyToParentId;
    return parentId != null && _ownMessageIds[channel]?.contains(parentId) == true;
  }

  /// A reply in a thread we started or posted in, to anyone.
  bool _isInMyThread(TwitchMessage msg) {
    final channel = msg.channel;
    final rootId = msg.replyThreadRootId;
    if (channel == null || rootId == null) return false;
    return _ownThreadRoots[channel]?.contains(rootId) == true || _ownMessageIds[channel]?.contains(rootId) == true;
  }

  bool _matchesUser(PingRule rule, String login, [String? lowerLogin]) =>
      rule.pattern.isNotEmpty && (lowerLogin ?? login.toLowerCase()) == _lowerPattern(rule);

  /// Plain-text keyword matching, case-insensitive. [lowerText] is a
  /// precomputed lowercase form of [text] shared across rules.
  bool matchesText(PingRule rule, String text, [String? lowerText]) {
    if (rule.pattern.isEmpty) return false;
    if (rule.wordBoundary) {
      return _regexCache.putIfAbsent(rule, () => keywordRegExp(rule.pattern, wholeWord: true)).hasMatch(text);
    }
    return (lowerText ?? text.toLowerCase()).contains(_lowerPattern(rule));
  }

  /// Regex equivalent of a keyword rule, for callers that need match ranges.
  /// Whole word uses lookarounds so patterns like `:)` still anchor.
  static RegExp keywordRegExp(String pattern, {required bool wholeWord}) {
    final escaped = RegExp.escape(pattern);
    return RegExp(wholeWord ? '(?<!\\w)$escaped(?!\\w)' : escaped, caseSensitive: false);
  }

  String _lowerPattern(PingRule rule) => _lowerPatternCache.putIfAbsent(rule, () => rule.pattern.toLowerCase());
}
