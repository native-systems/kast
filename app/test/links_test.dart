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
    final long = linkLabel(
      'https://example.org/a/very/long/path/to/some/page.html?x=1',
    );
    expect(long.length, 26);
    expect(long, startsWith('example.org/a/'));
    expect(long, endsWith('tml?x=1'));
    expect(long, contains('…'));
  });
}
