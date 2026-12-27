import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

/// A short name for a record that does not give the record away. Members of
/// groups from earlier versions went by it; see memberTag for what they go
/// by now.
String headTag(String head) =>
    '${sha256.convert(utf8.encode(head))}'.substring(0, 16);
