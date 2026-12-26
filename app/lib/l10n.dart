// The app's texts in the chosen language. `tr` needs no BuildContext, so the
// engine can use it as well as the pages.
import 'dart:ui';

import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart' as intl;

import 'l10n/gen/app_localizations.dart';

export 'l10n/gen/app_localizations.dart';

AppLocalizations _tr = lookupAppLocalizations(const Locale('en'));

/// The texts in the language in use
AppLocalizations get tr => _tr;

/// Each language the app has, under its own name
const languageNames = <String, String>{
  'en': 'English',
  'es': 'Español',
  'fr': 'Français',
  'de': 'Deutsch',
  'it': 'Italiano',
  'pt': 'Português',
  'ru': 'Русский',
  'zh': '中文',
  'ja': '日本語',
  'ar': 'العربية',
  'hi': 'हिन्दी',
};

/// The languages on offer: those the app has texts for
List<String> get languages => [
  for (final l in AppLocalizations.supportedLocales) l.languageCode,
];

/// The language a setting stands for: itself if the app has it, else the
/// phone's first language that the app has, else English.
Locale resolveLanguage(String setting) {
  final have = languages.toSet();
  if (have.contains(setting)) return Locale(setting);
  for (final l in PlatformDispatcher.instance.locales) {
    if (have.contains(l.languageCode)) return Locale(l.languageCode);
  }
  return const Locale('en');
}

/// Switches `tr` to the language a setting stands for
void useLanguage(String setting) {
  _tr = lookupAppLocalizations(resolveLanguage(setting));
}

/// Redraws everything under [context]: texts taken from `tr` do not change
/// by themselves when the language does.
void redrawAll(BuildContext context) {
  void visit(Element e) {
    e.markNeedsBuild();
    e.visitChildren(visit);
  }

  (context as Element).visitChildren(visit);
}

/// The direction a text reads in by its own letters, or null when it has
/// none that say: an English message stays left to right in an Arabic app,
/// and the other way round.
TextDirection? ownDirection(String text) {
  if (!intl.Bidi.hasAnyRtl(text) && !intl.Bidi.hasAnyLtr(text)) return null;
  return intl.Bidi.detectRtlDirectionality(text)
      ? TextDirection.rtl
      : TextDirection.ltr;
}
