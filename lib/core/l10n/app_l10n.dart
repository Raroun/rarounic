// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart';

/// Lightweight bilingual (German & English) localization helper with automatic
/// OS locale detection across Windows, macOS, Linux, Android, and iOS.
///
/// - German OS locales (`de`, `de_DE`, `de_AT`, `de_CH`, …) resolve to German.
/// - All other OS locales resolve to English.
/// - Users can optionally override the language in Settings (`Auto / DE / EN`).
class AppL10n {
  AppL10n._();

  static const supportedLocales = <Locale>[
    Locale('en'),
    Locale('de'),
  ];

  static String _activeLanguageCode = 'en';

  /// Current active language code (`de` or `en`), synced from `MaterialApp`.
  static String get languageCode => _activeLanguageCode;

  /// Whether German is currently active.
  static bool get isDe => _activeLanguageCode == 'de';

  /// Resolves the device/user locale to either German (`de`) or English (`en`).
  static Locale resolveLocale(Locale? locale, Iterable<Locale> supported) {
    final code = locale?.languageCode.toLowerCase();
    final resolved = code == 'de' ? const Locale('de') : const Locale('en');
    setActiveLocale(resolved);
    return resolved;
  }

  /// Updates the active language code and `Intl.defaultLocale`.
  static void setActiveLocale(Locale locale) {
    final code = locale.languageCode.toLowerCase() == 'de' ? 'de' : 'en';
    _activeLanguageCode = code;
    Intl.defaultLocale = code == 'de' ? 'de_DE' : 'en_US';
  }

  /// Translates a string outside of a `BuildContext` (e.g. models/providers).
  static String tr(String de, String en) => isDe ? de : en;
}

/// Ergonomic `BuildContext` extension that subscribes to `Localizations`
/// automatically so every widget rebuilds immediately on language changes.
extension AppL10nContext on BuildContext {
  bool get isDe {
    final locale = Localizations.maybeLocaleOf(this);
    if (locale != null) {
      return locale.languageCode.toLowerCase() == 'de';
    }
    return AppL10n.isDe;
  }

  String tr(String de, String en) => isDe ? de : en;
}
