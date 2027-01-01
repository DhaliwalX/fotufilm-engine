// What the photo strip and the library's grid show of negatives that are not open, and know of
// waiting photos.
//
// A negative shows as it prints: an open one developed small with its edit, one that waits in the
// strip or lies in a negatives folder of the library from a small copy of its scan the engine
// keeps for it (`importPath` with `proxyEdge`), developed with the edit it will open with: the
// one kept for it, else a new frame's on its roll (negatives.dart `openingEdit`), so a roll shows
// on its film before its frames are opened. Reading the copy also tells what the frame's edit is
// kept under, which says whether it was edited, and lets a frame be exported without being opened.
// What was read of a frame stays while the editor is open; the engine's copy of a frame outside
// the strip is let go once enough newer ones are held, and read again if its picture is wanted.
// A waiting photograph that is not a negative keeps the engine's picture of its file; its kept
// edit is looked up by the file's identity.
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../engine/engine.dart';
import 'edit.dart';
import 'editor.dart';
import 'negative_document.dart';
import 'renderer.dart' show decodePng;
import 'saved_edits.dart';

/// A negative that is not open, read small.
class WaitingFrame {
  WaitingFrame({
    required this.path,
    required this.handle,
    required this.identity,
    required this.scan,
    required this.edit,
  });
  final String path;

  /// The engine's small copy of the scan; null once it was let go.
  int? handle;

  /// What the frame's edit is kept under.
  final String? identity;

  /// How the engine described the scan (`negative`).
  final Json? scan;

  /// The edit the frame opens with.
  Json edit;
}

/// A picture and what it was developed from.
class _Picture {
  _Picture(this.image, this.edit, this.edge);
  final ui.Image? image;
  final Json edit;
  final int edge;
}

class _Read {
  _Read(this.path, bool Function() wanted) : wanted = [wanted];
  final String path;
  final List<bool Function()> wanted;
  final done = Completer<WaitingFrame?>();
}

class _Changes extends ChangeNotifier {
  void tell() => notifyListeners();
}

class StripFrames {
  StripFrames(this.editor);
  final EditorModel editor;

  /// The long edge of a frame's copy, and of a strip picture.
  static const proxyEdge = 384;
  static const pictureEdge = 256;

  /// The engine's copies held for frames outside the strip, and the pictures kept of them.
  static const looseCopiesLimit = 16;
  static const _loosePictures = 120;

  /// The pictures the library has on show at once, which are all kept: with fewer, each one
  /// developed would put out another.
  int shownPictures = 0;

  EngineConnection? get _engine => editor.engine;

  /// Whether the engine reads frames that are not open: one that opens files by their paths.
  bool get available => _engine?.opensPaths == true;

  /// Tells when a frame was read or a picture came: the library's prints listen.
  Listenable get changes => _changes;
  final _changes = _Changes();

  void _changed(String path) {
    if (editor.strip.holds(path)) editor.strip.pictured();
    _changes.tell();
  }

  PhotoDocument? _open(String path) => editor.documents.where((d) => d.path == path).firstOrNull;

  // ── Frames ──────────────────────────────────────────────────────────────────────────────

  /// What was read, the frame used last at the end.
  final Map<String, WaitingFrame> _frames = {};
  final Map<String, _Read> _reads = {};
  final List<_Read> _queue = [];
  final Set<String> _unreadable = {};
  int _reading = 0;

  /// Scans decoded at once: each is decoded whole before it is made small.
  static const _parallel = 2;

  /// The frame at `path` that is not open, once read.
  WaitingFrame? peek(String path) => _frames[path];

  /// The edit the negative at `path` prints with: the open photograph's, or the one its frame was
  /// read with; null until then.
  Json? editOf(String path) => _open(path)?.edit ?? _frames[path]?.edit;

  /// The frames read so far on `roll`.
  List<WaitingFrame> onRoll(String roll) =>
      [for (final f in _frames.values) if (rollOf(f.path) == roll) f];

  WaitingFrame? _used(String path) {
    final frame = _frames.remove(path);
    if (frame != null) _frames[path] = frame;
    return frame;
  }

  static bool _always() => true;

  /// Reads the negative at `path` small, the newest ask first; null where it cannot be read,
  /// was opened meanwhile, or nobody `wanted` it by the time its turn came. With `copy`, the
  /// engine holds its small copy when this answers; without, what was read before will do.
  Future<WaitingFrame?> read(String path, {bool Function()? wanted, bool copy = true}) {
    final frame = _used(path);
    if (frame != null && (frame.handle != null || !copy)) return Future.value(frame);
    if (!available || _unreadable.contains(path)) return Future.value(null);
    final ask = wanted ?? _always;
    final waiting = _reads[path];
    if (waiting != null) {
      // One who asks again keeps its place; a new one puts the frame first.
      if (!waiting.wanted.contains(ask)) {
        waiting.wanted.add(ask);
        if (_queue.remove(waiting)) _queue.add(waiting);
      }
      return waiting.done.future;
    }
    final next = _reads[path] = _Read(path, ask);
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
      _readWhere(job).then((frame) {
        _reads.remove(job.path);
        job.done.complete(frame);
        if (frame != null) {
          sync();
          _changed(job.path);
        }
      }).whenComplete(() {
        _reading--;
        _pumpReads();
      });
    }
  }

  /// Browsing does not download a scan; one read for its own sake (an export, the roll's light)
  /// is, and takes with it whoever browses.
  Future<WaitingFrame?> _readWhere(_Read job) async {
    bool browsing() => !job.wanted.contains(_always);
    if (browsing() && (await _reach(job.path)).away && browsing()) return null;
    return _read(job.path);
  }

  /// Whether a cloud disk has yet to download the file, and whether it is on a network disk.
  Future<({bool away, bool network})> _reach(String path) async {
    try {
      final json = (await _engine!.callAside('fileReach', {'path': path})).json;
      return (away: json['away'] == true, network: json['network'] == true);
    } catch (_) {
      return (away: false, network: false);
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
      final identity = json['identity'] as String?;
      final known = _frames[path];
      // Opened or forgotten while it was read: the photograph has its edit now.
      if (_open(path) != null || known?.handle != null) {
        await engine.call('release', {'handle': handle});
        return known;
      }
      // Read before, and the same file still: its copy is back.
      if (known != null && known.identity == identity) {
        known.handle = handle;
        return _used(path);
      }
      final scan = json['negative'] as Json?;
      final start = editor.keptEdits
          .startingEdit(identity, editor.edit['stock'] as String?, quiet: true);
      final led = editor.negatives.led(path);
      final frame = _frames[path] = WaitingFrame(
        path: path,
        handle: handle,
        identity: identity,
        scan: scan,
        edit: editor.negatives.openingEdit(path, start, scan),
      );
      // The first frame read of a roll nobody opened leads it.
      if (!led) editor.negatives.leadUnopened(path, identity, frame.edit);
      _pictures.remove(path);
      editor.library.noteEdited(path, edited: _edited(frame.edit, scan));
      return frame;
    } catch (_) {
      _unreadable.add(path);
      return null;
    }
  }

  /// A frame's edit changed with its roll: kept, as an open frame's is.
  void setEdit(WaitingFrame frame, Json edit) {
    frame.edit = edit;
    editor.keptEdits.keepEdit(frame.identity, edit);
    _changes.tell();
  }

  /// Changes the edit a photo that is not open will open with, and keeps it. False where the
  /// photo could not be read.
  Future<bool> change(StripItem item, Json Function(Json edit) next) async {
    if (!available) return false;
    if (item.negative) {
      final frame = await read(item.path, copy: false);
      if (frame == null) return false;
      setEdit(frame, next(frame.edit));
      editor.library.noteEdited(item.path, edited: _edited(frame.edit, frame.scan));
      return true;
    }
    final String? identity;
    try {
      identity = await _identity(item.path);
    } catch (_) {
      return false;
    }
    if (identity == null) return false;
    final edit = next(editor.keptEdits
        .startingEdit(identity, editor.edit['stock'] as String?, quiet: true)
        .edit);
    editor.keptEdits.keepEdit(identity, edit);
    final edited = _edited(edit, null);
    if (editor.strip.holds(item.path)) _keptEdited[item.path] = edited;
    editor.library.noteEdited(item.path, edited: edited);
    _changed(item.path);
    return true;
  }

  /// A file was renamed, replaced or moved to the Trash: what was read of it is forgotten.
  void forget(String path) {
    final frame = _frames.remove(path);
    if (frame?.handle case final handle?) _engine?.call('release', {'handle': handle}).ignore();
    _pictures.remove(path);
    _wanted.remove(path);
    _identities.remove(path);
    _keptEdited.remove(path);
    _unreadable.remove(path);
  }

  /// Forgets every cached frame, picture and identity under `dirRoot` (directory edits reset).
  void forgetUnder(String dirRoot) {
    final prefix = '$dirRoot/';
    final paths = <String>{
      for (final p in _frames.keys) if (p.startsWith(prefix)) p,
      for (final p in _pictures.keys) if (p.startsWith(prefix)) p,
      for (final p in _wanted.keys) if (p.startsWith(prefix)) p,
      for (final p in _identities.keys) if (p.startsWith(prefix)) p,
      for (final p in _keptEdited.keys) if (p.startsWith(prefix)) p,
      for (final p in _unreadable) if (p.startsWith(prefix)) p,
    };
    if (paths.isEmpty) return;
    var stripTouched = false;
    for (final path in paths) {
      if (editor.strip.holds(path)) stripTouched = true;
      forget(path);
    }
    if (stripTouched) editor.strip.pictured();
    _changes.tell();
  }

  /// The file identity already cached for `path`, if any.
  String? identityOf(String path) => _frames[path]?.identity ?? _identities[path];

  /// The strip changed or a frame was read: a frame since opened is forgotten, for the
  /// photograph has its edit now; the engine's copies of frames outside the strip are let go
  /// past the newest few, and pictures of photos outside it past the newest.
  void sync() {
    final engine = _engine;
    var loose = 0;
    for (final path in _frames.keys.toList().reversed) {
      final frame = _frames[path]!;
      if (_open(path) != null) {
        forget(path);
        continue;
      }
      final handle = frame.handle;
      if (handle == null || editor.strip.waits(path)) continue;
      // One whose picture is still to be developed stays for it.
      if (++loose <= looseCopiesLimit || _wanted.containsKey(path)) continue;
      frame.handle = null;
      engine?.call('release', {'handle': handle}).ignore();
    }
    loose = 0;
    for (final path in _pictures.keys.toList().reversed) {
      if (editor.strip.holds(path) || ++loose <= _loosePictures + shownPictures) continue;
      _pictures.remove(path);
    }
    _identities.removeWhere((path, _) => !editor.strip.holds(path));
    _keptEdited.removeWhere((path, _) => !editor.strip.holds(path));
  }

  // ── Pictures ────────────────────────────────────────────────────────────────────────────

  final Map<String, _Picture> _pictures = {};

  /// The pictures to develop and how long each is wanted, the one asked for last at the end.
  final Map<String, int> _wanted = {};
  bool _developing = false;

  /// What the picture at `path` is developed from: a negative's scan, or its copy, and its edit.
  (int, Json)? _source(String path) {
    final doc = _open(path);
    if (doc != null) {
      return doc.edit['negative'] == null || doc.isMovie ? null : (doc.handle, doc.edit);
    }
    final frame = _frames[path];
    final handle = frame?.handle;
    return handle == null ? null : (handle, frame!.edit);
  }

  /// The picture of the negative at `path` as its edit prints it, without grain or halation,
  /// `edge` long or longer; null for any other photo, and until the first one is developed. One
  /// developed from an edit since changed, or smaller, stays until its successor comes, which
  /// this asks for. With `wanted`, a frame not read yet is read while that holds (a tile of the
  /// library); without, only what was read shows (the strip reads its frames itself).
  ui.Image? picture(String path, {int edge = pictureEdge, bool Function()? wanted}) {
    final doc = _open(path);
    final frame = doc == null ? _used(path) : null;
    final edit = doc != null
        ? (doc.edit['negative'] == null || doc.isMovie ? null : doc.edit)
        : frame?.edit;
    if (edit == null) {
      if (doc == null && wanted != null) read(path, wanted: wanted);
      return null;
    }
    var kept = _pictures.remove(path);
    if (kept != null) _pictures[path] = kept;
    if (kept == null || !identical(kept.edit, edit) || kept.edge < edge) {
      if (doc != null || frame!.handle != null) {
        final asked = _wanted.remove(path) ?? 0;
        _wanted[path] = edge > asked ? edge : asked;
        _pumpPictures();
      } else if (wanted != null) {
        read(path, wanted: wanted);
      }
    }
    return kept?.image;
  }

  /// The edit the picture held at `path` was developed from.
  Json? printedFrom(String path) => _pictures[path]?.edit;

  Future<void> _pumpPictures() async {
    if (_developing) return;
    _developing = true;
    try {
      // Frames ask as they are built: the ones asked for last go first.
      await Future<void>.delayed(const Duration(milliseconds: 60));
      while (_wanted.isNotEmpty) {
        // A slider held: the shown picture has the engine.
        if (editor.active?.history.group != null) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }
        final path = _wanted.keys.last;
        final edge = _wanted.remove(path)!;
        final source = _source(path);
        if (source == null) continue;
        final (handle, edit) = source;
        final image = await _develop(handle, edit, edge);
        // One that could not be developed keeps what it showed, and is not asked for again
        // until its edit changes.
        _pictures[path] = _Picture(image ?? _pictures[path]?.image, edit, edge);
        if (image != null) _changed(path);
      }
    } finally {
      _developing = false;
    }
  }

  Future<ui.Image?> _develop(int handle, Json edit, int edge) async {
    final engine = _engine;
    if (engine == null) return null;
    final stock = edit['stock'] as String?;
    final request = {
      ...renderRequest(
        catalogue: editor.catalogue,
        handle: handle,
        edit: thumbnailEdit(edit, stock),
        stock: editor.stockById(stock),
        maxEdge: edge,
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

  Future<String?> _identity(String path) async {
    final answer = await _engine!.callAside('fileIdentities', {'paths': [path]});
    return ((answer.json['identities'] as List?)?.firstOrNull) as String?;
  }

  /// Asks what a waiting photograph's edit is kept under, so `edited` can say; a negative's
  /// comes with its small copy. That reads the whole file, so for one that would come over the
  /// network the library's record says instead.
  Future<void> identify(String path) async {
    if (!available || _identities.containsKey(path) || !_identifying.add(path)) return;
    try {
      final reach = await _reach(path);
      if (reach.away || reach.network) {
        _keptEdited[path] = editor.library.recordedEdited(path);
        if (_keptEdited[path] == true) _changed(path);
        return;
      }
      final identity = _identities[path] = await _identity(path);
      final start = editor.keptEdits.startingEdit(identity, null, quiet: true);
      _keptEdited[path] = start.saved && _edited(start.edit, null);
      if (_keptEdited[path] == true) _changed(path);
    } catch (_) {
      _identities[path] = null;
    } finally {
      _identifying.remove(path);
    }
  }

  /// Whether the photo at `path` was edited: its edit says more than a new one on its film
  /// would, or one reset with Reset All Edits, and for a negative more than its roll shares
  /// (`editedEdit`). Null while unknown: a
  /// photo neither open nor read.
  bool? editedAt(String path) {
    final doc = _open(path);
    if (doc != null) return !doc.isMovie && _edited(doc.edit, doc.negativeScan);
    final frame = _frames[path];
    if (frame != null) return _edited(frame.edit, frame.scan);
    return _keptEdited[path];
  }

  /// Whether a photo of the strip was edited.
  bool edited(StripItem item) => editedAt(item.path) ?? false;

  /// What `_edited` said of each edit, which is never changed in place.
  final _answers = Expando<bool>('edited');

  bool _edited(Json edit, Json? scan) => _answers[edit] ??= () {
        final stock = edit['stock'] as String?;
        final fresh = newPhotoEdit(editor.catalogue, editor.settings, stock, editor.stocks)
          ..['stock'] = stock;
        final vogel = editor.isVogelEngine;
        if (vogel && edit['negative'] != null && stock != null) {
          fresh['medium'] = 'screen';
          fresh['mediumFollowsFilm'] = false;
        } else {
          fresh['medium'] = mediumOnFilm(fresh, editor.stockById(stock));
        }
        final separates = measuredCamera(scan);
        final blank = editor.blankEdit(stock);
        if (vogel && edit['negative'] != null && stock != null) {
          blank['medium'] = 'screen';
          blank['mediumFollowsFilm'] = false;
        }
        // A new photograph starts as the settings say; a reset one is on the plain defaults.
        return editedEdit(edit, fresh, separates: separates, vogel: vogel) &&
            editedEdit(edit, blank, separates: separates, vogel: vogel);
      }();

  // ── Export ──────────────────────────────────────────────────────────────────────────────

  /// Whether a photo that is not open can be exported from its file: a still, where the engine
  /// reads files by their paths.
  bool exports(StripItem item) => item.waiting && available && !isVideoName(item.name);

  /// The edit a photo that is not open is exported with, as it would open now: a negative's
  /// the one read for it, a photograph's the one kept for it, else a new one's on the film
  /// shown.
  Future<Json?> exportEdit(StripItem item) async {
    if (!exports(item)) return null;
    if (item.negative) return (await read(item.path, copy: false))?.edit;
    final String? identity;
    try {
      identity = await _identity(item.path);
    } catch (_) {
      return null;
    }
    return editor.keptEdits
        .startingEdit(identity, editor.edit['stock'] as String?, quiet: true)
        .edit;
  }
}
