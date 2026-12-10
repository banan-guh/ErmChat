import 'package:flutter/widgets.dart';

import 'app_localizations.dart';

export 'app_localizations.dart';

extension L10nContext on BuildContext {
  /// Strings for the app's current locale. English when no localizations
  /// are installed above (bare test harnesses).
  AppLocalizations get l10n => Localizations.of<AppLocalizations>(this, AppLocalizations) ?? englishStrings();
}

/// English strings for callers with no context or injected strings (tests,
/// bare services). Lives here so non-UI layers need no Flutter import.
AppLocalizations englishStrings() => lookupAppLocalizations(const Locale('en'));

/// `pt_BR` style language pref to a [Locale]; null or empty follows the system.
Locale? parseLocalePref(String? tag) {
  if (tag == null || tag.isEmpty) return null;
  final i = tag.indexOf('_');
  if (i < 0) return Locale(tag);
  final j = tag.indexOf('_', i + 1);
  final country = j < 0 ? tag.substring(i + 1) : tag.substring(i + 1, j);
  return Locale(tag.substring(0, i), country);
}
