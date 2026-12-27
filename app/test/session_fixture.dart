// Keys for a conversation in a test that sends nothing for real.

import 'dart:convert';

import 'package:kast_app/ratchet.dart';

/// A session as it is kept, with keys that open nothing
Session anySession() {
  final key = base64.encode(List.filled(32, 1));
  return Session.fromJson({
    'e': 1,
    'root': key,
    'own': 'VLD0:${'o' * 42}A:${'s' * 43}',
    'pub': 'VLD0:${'o' * 42}A',
    'peer': 'VLD0:${'q' * 42}A',
    'send': key,
  });
}
