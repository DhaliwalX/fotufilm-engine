// Reads a file before the engine does, which gives no word until it has all of it. What was read
// stays in the system's cache, so the engine does not fetch it a second time.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// What takes no longer than this needs no figure.
const _patience = Duration(milliseconds: 500);

const _piece = 1 << 20;

/// Reads the file at `path` while `onPart` hears how much of it has come, 0 to 1, then null once it
/// is here. A file on a disk quick enough not to need it is left to the engine after a few pieces.
///
/// A file a cloud service keeps online is downloaded whole before its first byte is read;
/// until then `downloaded` is asked for its part. Without `whole` (a movie, which the engine reads
/// in place) the first piece alone is read, for that download.
///
/// Answers what closes the file again. It is held open until the engine has read it: a network
/// disk may drop what it cached of a file once that is closed. Null where it cannot be read, which
/// the engine then says why.
Future<Future<void> Function()?> bringIn(String path,
    {required bool whole,
    required void Function(double? part) onPart,
    required bool Function() cancelled,
    required Future<double?> Function(String path) downloaded}) async {
  RandomAccessFile? file;
  final waited = Stopwatch()..start();
  var read = 0, asking = false, here = false;
  var part = 0.0;
  void tell(double to) {
    if (here || waited.elapsed < _patience) return;
    // The download's part, then the reading's: the figure never goes back.
    if (to > part) part = to;
    onPart(part.clamp(0, 1));
  }

  final asks = Timer.periodic(_patience, (_) async {
    if (read > 0 || asking || cancelled()) return;
    asking = true;
    final come = await downloaded(path);
    asking = false;
    if (come != null && read == 0) tell(come);
  });
  try {
    file = await File(path).open();
    final size = await file.length();
    final buffer = Uint8List(_piece);
    final reading = Stopwatch();
    while (!cancelled()) {
      final count = await file.readInto(buffer);
      if (count == 0) break;
      read += count;
      if (!whole) break;
      // Timed from the first piece, which may have waited for a download.
      reading.start();
      if (read == 4 * _piece && reading.elapsed * (size / (3 * _piece)) < _patience) break;
      if (size > 0) tell(read / size);
    }
  } on FileSystemException {
    // The engine says what is wrong with it.
  } finally {
    here = true;
    asks.cancel();
    onPart(null);
  }
  final opened = file;
  if (opened == null) return null;
  return () async {
    try {
      await opened.close();
    } on FileSystemException {
      // Its disk went away.
    }
  };
}
