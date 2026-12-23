// When someone leaves a group or is removed from it, the others move to new
// records that the one who left never learns. These two values are what
// links the old records to the new ones without giving the new ones away.

import 'dart:convert';
import 'dart:typed_data';

import 'package:pqcrypto/pqcrypto.dart';

import 'relay.dart' show hexOf;

String _hash(String s) => hexOf(sha256(Uint8List.fromList(utf8.encode(s))));

/// A short name for a head record that does not give the record away. The
/// creator's new header uses it to say which old record each member replaced.
String headTag(String head) => _hash(head).substring(0, 16);

/// What a group's creator leaves in the old head record when the group
/// moves. Only the creator can write there, so a member who is told the new
/// record over their own conversation can check that the move is genuine.
String moveProof(String newAdmin) => _hash('kast-move|$newAdmin');

/// What a sealed group value is bound to: the group, the member's record it
/// is written in, and whether it is a message ('m') or a header ('h')
Uint8List groupAad(String gid, String head, String what) =>
    Uint8List.fromList(utf8.encode('kast-group|$what|$gid|${headTag(head)}'));
