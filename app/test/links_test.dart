import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/links.dart';

void main() {
  List<String?> urls(String text) =>
      textPieces(text).map((p) => p.url).nonNulls.toList();
  String whole(String text) => textPieces(text).map((p) => p.text).join();

  test('addresses are found, and the words around them kept', () {
    const text = 'See https://example.org/a?b=1#c and www.kast.dev now';
    expect(urls(text), ['https://example.org/a?b=1#c', 'https://www.kast.dev']);
    expect(whole(text), text);
    expect(textPieces('no link here'), [(text: 'no link here', url: null)]);
    expect(textPieces(''), isEmpty);
  });

  test('the end of a sentence is not part of the address', () {
    expect(urls('Look at https://example.org.'), ['https://example.org']);
    expect(urls('(see https://example.org/a)'), ['https://example.org/a']);
    expect(urls('Is it http://example.org/x?!'), ['http://example.org/x']);
    expect(urls('https://en.wikipedia.org/wiki/Kast_(disambiguation)'), [
      'https://en.wikipedia.org/wiki/Kast_(disambiguation)',
    ]);
    expect(
      whole('(see https://example.org/a).'),
      '(see https://example.org/a).',
    );
  });

  test('what only looks like an address is left alone', () {
    expect(urls('https://'), isEmpty);
    expect(urls('www.'), isEmpty);
    expect(urls('http://localhost'), isEmpty);
    expect(urls('example.org and ftp://example.org'), isEmpty);
    expect(urls('javascript:alert(1) file:///etc/passwd'), isEmpty);
    expect(whole('https:// and www.'), 'https:// and www.');
  });

  test('several addresses, one after the other', () {
    expect(urls('https://a.example\nhttps://b.example'), [
      'https://a.example',
      'https://b.example',
    ]);
    // A keyboard's capital letter does not stop the address from opening
    expect(urls('HTTPS://Example.ORG/Path'), ['https://Example.ORG/Path']);
    expect(urls('Https://example.org'), ['https://example.org']);
    expect(whole('Https://example.org'), 'Https://example.org');
  });

  test('links are listed once each, and named shortly for a menu', () {
    expect(
      linksIn('https://a.example and www.b.example, again https://a.example'),
      ['https://a.example', 'https://www.b.example'],
    );
    expect(linkLabel('https://example.org/'), 'example.org');
    expect(linkLabel('http://example.org:8080/a'), 'example.org:8080/a');
    final long = linkLabel(
      'https://example.org/a/very/long/path/to/some/page.html?x=1',
    );
    expect(long.length, 26);
    expect(long, 'example.org/a/very/long/p…');
    // A long name is never cut where it says whose site it is: at its end
    final deep = linkLabel(
      'https://accounts.example.com.signin.session.evil.example/login',
    );
    expect(deep.length, 26);
    expect(deep, '…gnin.session.evil.example');
    expect(deep, endsWith('evil.example'));
  });

  test('an address says where it leads, or is not one', () {
    final plain = linkTarget('https://Example.org/a?b#c')!;
    expect(plain.host, 'example.org');
    expect(plain.hostAndPort, 'example.org');
    expect(plain.secure, isTrue);
    expect(plain.foreign, isFalse);
    final other = linkTarget('http://shop.example.org:8080')!;
    expect(other.hostAndPort, 'shop.example.org:8080');
    expect(other.secure, isFalse);
    expect(linkTarget('https://192.168.1.20:8787/x')!.host, '192.168.1.20');
    expect(linkTarget('https://my_site.example.org.')!.host, isNotNull);
    for (final no in [
      'ftp://example.org',
      'example.org',
      'https://localhost/',
      'https://example.org:port/',
      'https://example.org:/',
      'https://example.org:99999/',
      'https://a..example/',
      'https://.example.org/',
      'https://[::1]/',
      'https://exam%70le.org/',
      // Longer than the name of a site can be
      'https://${'a' * 64}.example/',
      'https://${'signin.' * 36}example/',
    ]) {
      expect(linkTarget(no), isNull, reason: no);
    }
  });

  test('a name before the site is never part of a link', () {
    // The site is what follows the @, whatever stands before it
    const short = 'https://bank.example@evil.example';
    expect(urls('Log in at $short now'), isEmpty);
    expect(whole('Log in at $short now'), 'Log in at $short now');
    expect(linkTarget(short), isNull);
    expect(urls('https://user:pw@example.org/'), isEmpty);
    // Hundreds of characters that look like a path, then the @
    final long =
        'https://accounts.example.com\u2215signin\u2215'
        '${'session-' * 40}@evil.example/';
    expect(urls(long), isEmpty);
    expect(urls('www.bank.example@evil.example'), isEmpty);
    // A backslash is a slash to a browser and none to others
    expect(urls(r'https://evil.example\@bank.example/'), isEmpty);
    expect(urls(r'https://bank.example\.evil.example/'), isEmpty);
    // After the site, an @ is part of the path
    expect(urls('https://example.org/@maya'), ['https://example.org/@maya']);
  });

  test('a site is named in letters and digits, with nothing unseen', () {
    // A sign that looks like a slash, inside the name
    expect(
      urls('https://accounts.example.com\u2215signin.evil.example/'),
      isEmpty,
    );
    // Marks that turn the direction of writing, or take no room
    for (final unseen in ['\u202E', '\u2066', '\u200B', '\u200D', '\u00AD']) {
      expect(urls('https://example.org/a${unseen}b'), isEmpty, reason: unseen);
      expect(urls('https://exa${unseen}mple.org/'), isEmpty, reason: unseen);
      expect(hasHidden('a${unseen}b'), isTrue, reason: unseen);
    }
    // One that counts as a space ends the address like any space
    expect(urls('https://example.org/a\uFEFFb'), ['https://example.org/a']);
    expect(urls('https://exa\uFEFFmple.org/'), isEmpty);
    expect(hasHidden('Ordinary words, émojis 🎉 and 日本語'), isFalse);
    expect(showHidden('abc'), 'abc');
    expect(showHidden('a\u202Eb\u200Bc'), 'a⟨U+202E⟩b⟨U+200B⟩c');
    expect(showHidden('x\u{E0041}y\u0007'), 'x⟨U+E0041⟩y⟨U+0007⟩');
    // Other alphabets are allowed, and told apart
    expect(urls('https://münchen.example/'), ['https://münchen.example/']);
    expect(linkTarget('https://münchen.example/')!.foreign, isTrue);
    expect(linkTarget('https://münchen.example/')!.host, 'münchen.example');
    // Cyrillic letters that look like "apple"
    expect(linkTarget('https://аррӏе.example')!.foreign, isTrue);
    expect(linkTarget('https://xn--80ak6aa92e.example')!.foreign, isTrue);
    expect(linkTarget('https://example.org')!.foreign, isFalse);
  });

  test('a member named like the app\'s word for the user is told apart', () {
    for (final name in [
      'You',
      'you',
      ' YOU ',
      'You:',
      'You: on my way',
      'You, earlier',
      'Y\u200Bou',
      'Y\u202Eou',
      'Yóu',
      'Yo\u0301u',
      // Cyrillic and Greek letters drawn like these
      'Yоu',
      'Уоu',
      'Υου',
      'Y0u',
      // Wide, mathematical and circled letters
      'Ｙｏｕ',
      '𝐘𝐨𝐮',
      '𝓨𝓸𝓾',
      'Ⓨⓞⓤ',
    ]) {
      expect(readsAsYou(name), isTrue, reason: name);
      expect(memberLabel(name), endsWith('” (a member)'), reason: name);
      expect(memberLabel(name), isNot('You'), reason: name);
    }
    for (final name in [
      'Youssef',
      'You Jin',
      'Yu',
      'Maya',
      'Maya (you know)',
      'Léa Moreau',
      '日本語',
    ]) {
      expect(readsAsYou(name), isFalse, reason: name);
      expect(memberLabel(name), name);
    }
    expect(memberLabel('You'), '“You” (a member)');
    // What is unseen in such a name is shown
    expect(memberLabel('Y\u202Eou'), '“Y⟨U+202E⟩ou” (a member)');
    // A name with nothing to see in it
    expect(memberLabel(''), '(a member without a name)');
    expect(memberLabel(' \u200B\u2060 '), '(a member without a name)');
    // Marks that join letters and pictures are part of ordinary names
    expect(memberLabel('می\u200Cخواهم'), 'می\u200Cخواهم');
    expect(memberLabel('Sam ❤\uFE0F'), 'Sam ❤\uFE0F');
  });
}
