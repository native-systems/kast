import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/l10n.dart';
import 'package:kast_app/links.dart';

void main() {
  tearDown(() => useLanguage('en'));

  test('every language has a name and its texts', () {
    expect(languages.toSet(), languageNames.keys.toSet());
    for (final language in languages) {
      useLanguage(language);
      expect(tr.mbYou, isNotEmpty, reason: language);
      expect(tr.settingsLanguage, isNotEmpty, reason: language);
      // Plural forms exist for every count
      for (final count in [0, 1, 2, 3, 5, 11, 21, 100]) {
        expect(tr.mbMembers(count), isNotEmpty, reason: language);
      }
    }
  });

  test('a language the app does not have falls back', () {
    useLanguage('xx');
    expect(languages, contains(resolveLanguage('xx').languageCode));
  });

  test('a name cannot pass for "You" in the language in use', () {
    expect(readsAsYou('Vous'), isFalse);
    for (final language in languages) {
      useLanguage(language);
      expect(readsAsYou(tr.mbYou), isTrue, reason: language);
      expect(readsAsYou('${tr.mbYou}: hello'), isTrue, reason: language);
      // The English word is caught whatever the language
      expect(readsAsYou('You'), isTrue, reason: language);
    }
    useLanguage('fr');
    expect(readsAsYou('Vous'), isTrue);
    expect(readsAsYou('Vousden'), isFalse);
  });
}
