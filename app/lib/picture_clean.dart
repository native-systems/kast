// Pictures leave the app as their pixels and nothing else. A photo's file
// also says where and when it was taken and with which phone; so what is
// sent as a picture, or as someone's own picture, is never the file that
// was chosen but a new one made from its pixels on the Android side (see
// Pictures.kt), and it is sent only once nothing else is found in it.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'picture_scan.dart';

const _native = MethodChannel('kast/native');

/// The longer edge, in pixels, of a picture in a conversation and of
/// someone's own picture, and how hard each is compressed
const pictureSide = 1600;
const pictureQuality = 80;
const avatarSide = 512;

void _remove(String path) =>
    File(path).delete().then((_) {}, onError: (Object _) {});

/// A new file with the pixels of the picture at [path] and nothing else of
/// it: at most [side] pixels along its longer edge, the right way up. The
/// caller removes it once it is sent. Throws a [FormatException], with
/// words for the user, when there is no such file to be had: nothing is
/// then to be sent in its place.
Future<String> cleanPicture(
  String path, {
  required int side,
  int quality = pictureQuality,
}) async {
  String? made;
  try {
    made = await _native.invokeMethod<String>('cleanPicture', {
      'path': path,
      'side': side,
      'quality': quality,
    });
  } on Object catch (_) {}
  if (made == null) {
    throw const FormatException('That picture could not be read');
  }
  // Not taken on trust: the new file is looked through as well
  List<String>? extras;
  try {
    extras = pictureExtras(await File(made).readAsBytes());
  } on Object catch (_) {}
  if (extras == null || extras.isNotEmpty) {
    _remove(made);
    throw FormatException(
      'The picture was not sent: it could not be freed of what it holds '
      'besides the picture${extras == null ? '' : ' (${extras.join(', ')})'}',
    );
  }
  return made;
}

/// The picture at [path] as it may be sent: the file itself when it holds
/// its picture and nothing else, as one that [cleanPicture] made does, and
/// otherwise a new one made from its pixels. A GIF goes as it is, since a
/// new file would stop it moving. Throws as [cleanPicture] does.
Future<String> barePicture(
  String path, {
  int side = pictureSide,
  int quality = pictureQuality,
}) async {
  final Uint8List bytes;
  try {
    bytes = await File(path).readAsBytes();
  } on Object {
    throw const FormatException('That picture could not be read');
  }
  if (isGif(bytes)) return path;
  final extras = pictureExtras(bytes);
  if (extras != null && extras.isEmpty) return path;
  return cleanPicture(path, side: side, quality: quality);
}

/// Remove the copy that choosing a picture left in the app's cache: it is
/// the photo as it was, with everything it says. Only a file in that cache
/// is ever removed.
Future<void> discardPicked(String path) async {
  try {
    final cache = (await getTemporaryDirectory()).path;
    if (path.startsWith('$cache/')) _remove(path);
  } on Object catch (_) {}
}

/// Remove a file that [cleanPicture] made, once it has been used
void discardClean(String path) => _remove(path);
