// Voice calls: the parts that need neither the network nor the phone.
//
// A call is announced, answered and ended with messages in the conversation,
// so they are protected like any other message, the extra layer included.
// The first of them carries a key made for that call alone. The sound then
// travels through the conversation's private relay as frames sealed with
// that key, each numbered so that none can be replayed.

import 'dart:convert';
import 'dart:typed_data';

import 'l10n.dart';

/// Start of the text of a message that announces, answers or ends a call
const callPrefix = 'kast-call:';

/// How long a call rings before it counts as missed
const callRings = Duration(seconds: 45);

/// The largest frame a relay forwards
const callMaxFrame = 1200;

bool isCallId(String s) => RegExp(r'^[0-9a-f]{32}$').hasMatch(s);

/// What a call message says, or null if [text] is not one that makes sense
Map<String, dynamic>? callParse(String text) {
  if (!text.startsWith(callPrefix)) return null;
  try {
    final v = jsonDecode(text.substring(callPrefix.length));
    if (v is! Map<String, dynamic>) return null;
    final id = v['id'];
    if (v['t'] is! String || id is! String || !isCallId(id)) return null;
    if (v['t'] == 'ring') {
      final k = v['k'];
      if (k is! String || base64.decode(k).length != 32) return null;
    }
    return v;
  } on FormatException {
    return null;
  }
}

/// Where one direction of a call is exchanged with the relay: the
/// connection a side sends on ([up]) or the one it listens on.
Uri callUri(String relayUrl, String channel, String id, int side, bool up) {
  final base = Uri.parse(relayUrl);
  return base.replace(
    scheme: base.scheme == 'https' ? 'wss' : 'ws',
    path: '${base.path}/c/$channel/call/$id/$side/${up ? 'up' : 'down'}',
  );
}

/// The nonce of a frame: who sent it and its number. The two sides share
/// the key, so the side keeps their nonces apart.
Uint8List callNonce(int side, int counter) {
  final nonce = Uint8List(24);
  nonce[0] = side;
  ByteData.sublistView(nonce).setUint64(16, counter);
  return nonce;
}

/// A frame as it travels: its number, then the sealed sound
Uint8List callPack(int counter, Uint8List sealed) {
  final out = Uint8List(8 + sealed.length);
  ByteData.sublistView(out).setUint64(0, counter);
  out.setRange(8, out.length, sealed);
  return out;
}

/// The number and the sealed sound of a frame, or null if it cannot be one
(int, Uint8List)? callUnpack(List<int> frame) {
  if (frame.length < 8 + 16 || frame.length > callMaxFrame) return null;
  final bytes = frame is Uint8List ? frame : Uint8List.fromList(frame);
  return (ByteData.sublistView(bytes).getUint64(0), bytes.sublist(8));
}

/// How long a call lasted, for the note left in the conversation
String callLength(Duration d) => d.inSeconds < 60
    ? tr.pgSeconds(d.inSeconds)
    : d.inMinutes < 60
    ? tr.pgMinutes(d.inMinutes)
    : tr.pgHoursMinutes(d.inHours, d.inMinutes % 60);

/// The time shown during a call: 0:07, 12:40, 1:02:03
String callClock(Duration d) {
  String two(int n) => n.toString().padLeft(2, '0');
  final s = two(d.inSeconds % 60);
  return d.inHours > 0
      ? '${d.inHours}:${two(d.inMinutes % 60)}:$s'
      : '${d.inMinutes}:$s';
}
