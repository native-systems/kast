import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/extra_layer.dart';

void main() {
  final seed = Uint8List.fromList(List.generate(64, (i) => i));

  test('an ML-KEM key pair comes from its seed alone', () {
    final public = kemPublic(seed);
    expect(public.length, kemPublicLength);
    expect(kemPublic(seed), public);
    // The same value as the Linux client gives for this seed
    expect(kemFingerprint(public), '0B79 34C8 3125 C788 995E 2BA6 BD76 1E33');
  });

  test('a secret sent to a public key is recovered with its seed', () {
    final (ciphertext, secret) = kemEncapsulate(kemPublic(seed));
    expect(ciphertext.length, kemCiphertextLength);
    expect(kemDecapsulate(seed, ciphertext), secret);
    final other = Uint8List.fromList(List.generate(64, (i) => 64 - i));
    expect(kemDecapsulate(other, ciphertext), isNot(secret));
  });

  test('a public key is recognised with or without its prefix', () {
    final key = base64.encode(kemPublic(seed));
    expect(kemParse(key), isNotNull);
    expect(kemParse('$kemPrefix$key\n'), isNotNull);
    expect(kemParse('hello'), isNull);
    expect(kemParse(base64.encode(Uint8List(100))), isNull);
  });

  test('the binding names the kind, the conversation and the message', () {
    expect(utf8.decode(extraAd('psk', 'abc', 7)), 'kast-x1|psk|abc|7');
    expect(extraAd('psk', 'abc', 7), isNot(extraAd('psk', 'abc', 8)));
  });

  test('OpenPGP: sealed for one key, signed by another', () {
    final alice = pgpGenerate(('alice', 'pw-a'));
    final bob = pgpGenerate(('bob', 'pw-b'));
    final mallory = pgpGenerate(('mallory', 'pw-m'));
    final alicePublic = pgpPrivateInfo((alice, 'pw-a')).publicArmored;
    final bobPublic = pgpPrivateInfo((bob, 'pw-b')).publicArmored;
    final malloryPublic = pgpPrivateInfo((mallory, 'pw-m')).publicArmored;
    expect(looksLikePgpPublic(bobPublic), isTrue);
    expect(pgpPublicInfo(bobPublic).user, 'bob');

    final sealed = pgpSeal(('hello', bobPublic, alice, 'pw-a'));
    final (text, signed) = pgpOpen((sealed, alicePublic, bob, 'pw-b'));
    expect(text, 'hello');
    expect(signed, isTrue);
    // Checked against someone else's key, the signature does not count
    expect(pgpOpen((sealed, malloryPublic, bob, 'pw-b')).$2, isFalse);
    // And it cannot be opened with a key it was not made for
    expect(
      () => pgpOpen((sealed, alicePublic, mallory, 'pw-m')),
      throwsA(anything),
    );
    expect(() => pgpPrivateInfo((alice, 'wrong')), throwsA(anything));
    // Making three keys in pure Dart takes a while, more so beside other tests
  }, timeout: const Timeout(Duration(minutes: 3)));
}
