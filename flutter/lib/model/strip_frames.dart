// What the photo strip shows of its negatives and knows of its waiting photos.
//
// A negative in the strip shows as it prints: an open one developed small with its edit, a
// waiting one from a small copy of its scan the engine keeps for it (`importPath` with
// `proxyEdge`), developed with the edit it will open with: the one kept for it, else a new frame's
// on its roll (negatives.dart `openingEdit`), so a roll shows on its film before its frames are
// opened. The copy also tells what the frame's edit is kept under, which says whether it was
// edited, and lets a waiting frame be exported with the photos chosen beside it. A waiting
// photograph that is not a negative keeps the engine's picture of its file; its kept edit is
// looked up by the file's identity.
import 'dart:async';
import 'dart:ui' as ui;

import '../engine/engine.dart';
import 'edit.dart';
import 'editor.dart';
import 'negative_document.dart';
import 'renderer.dart' show decodePng;
import 'saved_edits.dart';

/// A negative waiting in the strip, read small.
class WaitingFrame {
  WaitingFrame({
    required this.path,
    required this.handle,
    required this.identity,
    required this.scan,
    required this.edit,
  });
  final String path;

  /// The engine's small copy of the scan.
  final int handle;

  /// What the frame's edit is kept under.
  final String? identity;

  /// How the engine described the scan (`negative`).
  final Json? scan;

  /// The edit the frame opens with.
  Json edit;
}

/// A picture of the strip and what it was developed from.
class _Picture {
  _Picture(this.image, this.handle, this.edit);
  final ui.Image? image;
  final int handle;
  final Json edit;
}

class _Read {
  _Read(this.path, bool Function() wanted) : wanted = [wanted];
  final String path;
  final List<bool Function()> wanted;
  final done = Completer<WaitingFrame?>();
}

class StripFrames {
  StripFrames(this.editor);
  final EditorModel editor;

  /// The long edge of a waiting frame's copy, and of a strip picture.
  static const proxyEdge = 640;
  static const pictureEdge = 256;

  EngineConnection? get _engine => editor.engine;

  /// Whether the engine reads waiting frames: one that opens files by their paths.
  bool get available => _engine?.opensPaths == true;

  // ── Waiting frames ──────────────────────────────────────────────────────────────────────

  final Map<String, WaitingFrame> _frames = {};
  final Map<String, _Read> _reads = {};
  final List<_Read> _queue = [];
  final Set<String> _unreadable = {};
  int _reading = 0;

  /// Scans decoded at once: each is decoded whole before it is made small.
  static const _parallel = 2;

  /// The waiting frame at `path`, once read.
  WaitingFrame? peek(String path) => _frames[path];

  /// The frames read so far that wait on `roll`.
  List<WaitingFrame> onRoll(String roll) =>
      [for (final f in _frames.values) if (rollOf(f.path) == roll) f];

  /// Reads the negative waiting at `path` small, the newest ask first; null where it cannot be
  /// read, is no longer waiting, or nobody `wanted` it by the time its turn came.
  Future<WaitingFrame?> read(String path, {bool Function()? wanted}) {
    final frame = _frames[path];
    if (frame != null) return Future.value(frame);
    if (!available || _unreadable.contains(path)) return Future.value(null);
    final waiting = _reads[path];
    if (waiting != null) {
      waiting.wanted.add(wanted ?? () => true);
      if (_queue.remove(waiting)) _queue.add(waiting);
      return waiting.done.future;
    }
    final next = _reads[path] = _Read(path, wanted ?? () => true);
    _queue.add(next);
    _pumpReads();
    return next.done.future;
  }

  void _pumpReads() {
    while (_reading < _parallel && _queue.isNotEmpty) {
      final job = _queue.removeLast();
      if (!job.wanted.any((wanted) => wanted())) {
        _reads.remove(job.path);
        job.done.complete(null);
        continue;
      }
      _reading++;
      _read(job.path).then((frame) {
        _reads.remove(job.path);
        job.done.complete(frame);
        if (frame != null) editor.strip.pictured();
      }).whenComplete(() {
        _reading--;
        _pumpReads();
      });
    }
  }

  Future<WaitingFrame?> _read(String path) async {
    final engine = _engine;
    if (engine == null) return null;
    try {
      final answer = await engine
          .callAside('importPath', {'path': path, 'negative': true, 'proxyEdge': proxyEdge});
      final json = answer.json;
      final handle = (json['handle'] as num).toInt();
      // Opened, closed or renamed while it was read.
      if (!editor.strip.waits(path) || _frames.containsKey(path)) {
        await engine.call('release', {'handle': handle});
        return _frames[path];
      }
      final identity = json['identity'] as String?;
      final scan = json['negative'] as Json?;
      final start = editor.keptEdits
          .startingEdit(identity, editor.edit['stock'] as String?, quiet: true);
      return _frames[path] = WaitingFrame(
        path: path,
        handle: handle,
        identity: identity,
        scan: scan,
        edit: editor.negatives.openingEdit(path, start, scan),
      );
    } catch (_) {
      _unreadable.add(path);
      return null;
    }
  }

  /// A waiting frame's edit changed with its roll: kept, as an open frame's is.
  void setEdit(WaitingFrame frame, Json edit) {
    frame.edit = edit;
    editor.keptEdits.keepEdit(frame.identity, edit);
  }

  /// The strip changed: copies of frames that no longer wait are let go, and pictures of photos
  /// that left it.
  void sync() {
    final engine = _engine;
    for (final path in [..._frames.keys]) {
      if (editor.strip.waits(path)) continue;
      final frame = _frames.remove(path)!;
      engine?.call('release', {'handle': frame.handle}).ignore();
    }
    _pictures.removeWhere((path, _) => !editor.strip.holds(path));
    _identities.removeWhere((path, _) => !editor.strip.holds(path));
    _keptEdited.removeWhere((path, _) => !editor.strip.holds(path));
  }

  // ── Pictures ────────────────────────────────────────────────────────────────────────────

  final Map<String, _Picture> _pictures = {};
  final List<String> _wanted = [];
  bool _developing = false;

  /// What `item`'s picture is developed from: a negative's scan and its edit.
  (int, Json)? _source(StripItem item) {
    final doc = item.doc;
    if (doc != null) {
      return doc.edit['negative'] == null || doc.isMovie ? null : (doc.handle, doc.edit);
    }
    final frame = _frames[item.path];
    return frame == null ? null : (frame.handle, frame.edit);
  }

  /// The strip's picture of a negative as its edit prints it, without grain or halation; null
  /// for any other photo, and until the first one is developed. One developed from an edit
  /// since changed stays until its successor comes, which this asks for.
  ui.Image? picture(StripItem item) {
    final source = _source(item);
    final kept = _pictures[item.path];
    if (source == null) return null;
    final (handle, edit) = source;
    if ((kept == null || kept.handle != handle || !identical(kept.edit, edit)) &&
        !_wanted.contains(item.path)) {
      _wanted.add(item.path);
      _pumpPictures();
    }
    return kept?.image;
  }

  Future<void> _pumpPictures() async {
    if (_developing) return;
    _developing = true;
    try {
      // The strip's frames ask as they are built: the ones asked for last go first.
      await Future<void>.delayed(const Duration(milliseconds: 60));
      while (_wanted.isNotEmpty) {
        // A slider held: the shown picture has the engine.
        if (editor.active?.history.group != null) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }
        final path = _wanted.removeLast();
        final item = editor.strip.items.where((i) => i.path == path).firstOrNull;
        final source = item == null ? null : _source(item);
        if (source == null) continue;
        final (handle, edit) = source;
        final image = await _develop(handle, edit);
        // One that could not be developed keeps what it showed, and is not asked for again
        // until its edit changes.
        _pictures[path] = _Picture(image ?? _pictures[path]?.image, handle, edit);
        if (image != null) editor.strip.pictured();
      }
    } finally {
      _developing = false;
    }
  }

  Future<ui.Image?> _develop(int handle, Json edit) async {
    final engine = _engine;
    if (engine == null) return null;
    final stock = edit['stock'] as String?;
    final request = {
      ...renderRequest(
        catalogue: editor.catalogue,
        handle: handle,
        edit: thumbnailEdit(edit, stock),
        stock: editor.stockById(stock),
        maxEdge: pictureEdge,
        draft: true,
      ),
      'original': false,
    };
    // The renderer cancels the develop in progress for a newer edit; that is not this picture's.
    for (var attempt = 0; attempt < 6; attempt++) {
      try {
        final bytes = (await engine.call('render', request)).bytes('preview');
        return bytes == null ? null : await decodePng(bytes);
      } on FotufilmCancelled {
        await Future<void>.delayed(const Duration(milliseconds: 120));
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  // ── Edited ──────────────────────────────────────────────────────────────────────────────

  /// What waiting photographs' edits are kept under, by path (null where the engine cannot
  /// say), and whether the edit kept for each says it was edited.
  final Map<String, String?> _identities = {};
  final Map<String, bool> _keptEdited = {};
  final Set<String> _identifying = {};

  /// Asks what a waiting photograph's edit is kept under, so `edited` can say; a negative's
  /// comes with its small copy.
  Future<void> identify(String path) async {
    final engine = _engine;
    if (!available || engine == null || _identities.containsKey(path) || !_identifying.add(path)) {
      return;
    }
    try {
      final answer = await engine.callAside('fileIdentities', {'paths': [path]});
      final identity = ((answer.json['identities'] as List?)?.firstOrNull) as String?;
      _identities[path] = identity;
      final start = editor.keptEdits.startingEdit(identity, null, quiet: true);
      _keptEdited[path] = start.saved && _edited(start.edit, null);
      if (_keptEdited[path] == true) editor.strip.pictured();
    } catch (_) {
      _identities[path] = null;
    } finally {
      _identifying.remove(path);
    }
  }

  /// Whether a photo of the strip was edited: its edit says more than a new one on its film
  /// would, and for a negative more than its roll shares (`editedEdit`).
  bool edited(StripItem item) {
    final doc = item.doc;
    if (doc != null) return !doc.isMovie && _edited(doc.edit, doc.negativeScan);
    final frame = _frames[item.path];
    if (frame != null) return _edited(frame.edit, frame.scan);
    return _keptEdited[item.path] ?? false;
  }

  /// What `_edited` said of each edit, which is never changed in place.
  final _answers = Expando<bool>('edited');

  bool _edited(Json edit, Json? scan) => _answers[edit] ??= () {
        final stock = edit['stock'] as String?;
        final fresh = newPhotoEdit(editor.catalogue, editor.settings, stock, editor.stocks)
          ..['stock'] = stock;
        fresh['medium'] = mediumOnFilm(fresh, editor.stockById(stock));
        return editedEdit(edit, fresh, separates: measuredCamera(scan));
      }();

  // ── Export ──────────────────────────────────────────────────────────────────────────────

  /// Whether a waiting photo can be exported with the photos chosen beside it: a still, where
  /// the engine reads files by their paths.
  bool exports(StripItem item) => item.waiting && available && !isVideoName(item.name);

  /// The edit a waiting photo is exported with, as it would open now: a negative's from its
  /// small copy, a photograph's the one kept for it, else a new one's on the film shown.
  Future<Json?> exportEdit(StripItem item) async {
    if (!exports(item)) return null;
    if (item.negative) return (await read(item.path))?.edit;
    await identify(item.path);
    return editor.keptEdits
        .startingEdit(_identities[item.path], editor.edit['stock'] as String?, quiet: true)
        .edit;
  }
}
