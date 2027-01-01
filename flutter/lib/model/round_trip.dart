// Photographs another app sends to be developed and takes back. Lightroom Classic's plug-in
// (lightroom/Fotufilm.lrplugin) writes a request, a JSON file the system opens in Fotufilm:
//
//   { "fotufilmRoundTrip": 1, "sender": "Lightroom Classic", "kind": "film" | "negative",
//     "photos": [ { "source": …, "result": …, "closed": …, "name": … } ] }
//
// Each `source` opens as a photograph, or as a scanned negative for kind "negative". The Export
// dialog's Export To the sender, and File › Export to Lightroom Classic (the command named after
// the sender), write the developed picture to its `result`, a 16-bit TIFF at full size with the source's metadata,
// which the sender is waiting for: the file is written under another name and moved into place,
// so a result that exists is whole. A photograph closed without ever being saved leaves an empty
// file at `closed`, which ends the sender's wait for it; so does quitting.
//
// An editor with nothing open takes the smaller window for a request, to work beside the
// sender, and its usual one back once the request's photographs have closed.
//
// A result is the request's to name but never replaces a file that was there before: the sender
// chooses a name nothing has, and only a result this app wrote is written again.
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/widgets.dart' show AppLifecycleListener;

import '../app/host_window.dart';
import '../engine/engine.dart' show FotufilmCancelled;
import 'editor.dart';
import 'export.dart';

/// A request's file extension.
const roundTripExtension = 'fotufilmroundtrip';

/// Whether `path` names a request rather than a photograph.
bool isRoundTripRequest(String path) => path.toLowerCase().endsWith('.$roundTripExtension');

/// A request that cannot be honoured, and why.
class RoundTripProblem implements Exception {
  const RoundTripProblem(this.message);
  final String message;

  @override
  String toString() => message;
}

/// One photograph of a request: what to open, and where what is made of it goes.
class RoundTripPhoto {
  RoundTripPhoto({
    required this.source,
    required this.result,
    required this.closed,
    required this.sender,
    required this.negative,
    String? name,
  }) : name = name ?? source.split('/').last;

  final String source, result, closed, name;

  /// The app that sent it, as Export to… names it.
  final String sender;

  /// A scanned negative, opened as one.
  final bool negative;

  /// Whether its result has been written, which lets a later export write it again.
  bool saved = false;

  /// Whether the sender was told it will not come: it was closed unsaved.
  bool declined = false;

  /// How many saves of it are queued or running.
  int saving = 0;
}

/// A saved look file named by an export request (`mode: "export"`).
class RoundTripLook {
  const RoundTripLook({required this.path, this.preset});

  /// Absolute path to a `.fotufilmlook` file.
  final String path;

  /// Optional preset name within the file; when omitted, the first preset is used.
  final String? preset;
}

/// A request as its file states it.
class RoundTripRequest {
  const RoundTripRequest(this.sender, this.photos,
      {this.mode = 'panel', this.look, this.temporarySources = false, this.pictureWindow = false});
  final String sender;
  final List<RoundTripPhoto> photos;

  /// `'panel'` for the editor or interactive panel, or `'export'` for headless look exports
  /// streamed one photograph at a time (`panel_session.dart`).
  final String mode;
  final RoundTripLook? look;

  /// True when the request's source files are ephemeral adjusted renders rather than originals, so
  /// panel mode does not accumulate dead kept-edit entries for temporary digests.
  final bool temporarySources;

  /// True when the sender's panel shows no picture of its own (`"picture": "window"`) and asks
  /// this app to show the developed photograph in a window beside it (`panel_session.dart`).
  final bool pictureWindow;

  /// The version of the request this app reads.
  static const version = 1;

  /// Still MIME types a headless export command may write, and their file extensions.
  static const exportTypes = {
    'image/tiff': ['tif', 'tiff'],
    'image/jpeg': ['jpg', 'jpeg'],
    'image/png': ['png'],
    'image/heic': ['heic', 'heif'],
    'image/webp': ['webp'],
  };

  /// Whether `path`'s extension matches `type`.
  static bool matchesExportType(String path, String type) {
    final extensions = exportTypes[type];
    if (extensions == null) return false;
    final dot = path.lastIndexOf('.');
    if (dot < 0 || dot == path.length - 1) return false;
    return extensions.contains(path.substring(dot + 1).toLowerCase());
  }

  /// Reads a request's text. Paths are whole, a result is a TIFF and no photograph is its own
  /// result.
  static RoundTripRequest parse(String text) {
    final Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException {
      throw const RoundTripProblem('It is not a Fotufilm request.');
    }
    if (json is! Map || json['fotufilmRoundTrip'] is! num) {
      throw const RoundTripProblem('It is not a Fotufilm request.');
    }
    if (json['fotufilmRoundTrip'] != version) {
      throw const RoundTripProblem(
          'It was made for another version of Fotufilm. Update Fotufilm and its plug-in.');
    }
    final kind = json['kind'];
    if (kind != 'film' && kind != 'negative') {
      throw const RoundTripProblem('It does not say what to do with its photos.');
    }
    final rawMode = json['mode'];
    final mode = rawMode == null ? 'panel' : (rawMode is String ? rawMode : '');
    if (mode != 'panel' && mode != 'export') {
      throw const RoundTripProblem('It does not say how to run its photos.');
    }
    RoundTripLook? look;
    if (mode == 'export') {
      final rawLook = json['look'];
      final path = rawLook is Map ? rawLook['path'] : null;
      if (path is! String || !path.startsWith('/') || path.endsWith('/')) {
        throw const RoundTripProblem('It does not name a look file.');
      }
      final rawPreset = rawLook is Map ? rawLook['preset'] : null;
      final preset =
          rawPreset is String && rawPreset.trim().isNotEmpty ? rawPreset.trim() : null;
      look = RoundTripLook(path: path, preset: preset);
    }
    final sender = json['sender'] is String && (json['sender'] as String).trim().isNotEmpty
        ? (json['sender'] as String).trim()
        : 'the app that sent it';
    final photos = <RoundTripPhoto>[];
    final results = <String>{};
    for (final entry in json['photos'] is List ? json['photos'] as List : const []) {
      if (entry is! Map) continue;
      final source = entry['source'], result = entry['result'], closed = entry['closed'];
      if (source is! String || result is! String || closed is! String) continue;
      final whole = [source, result, closed].every((p) => p.startsWith('/') && !p.endsWith('/'));
      final tiff = RegExp(r'\.tiff?$', caseSensitive: false).hasMatch(result);
      if (!whole || !tiff || result == source || closed == source || closed == result) continue;
      // Two photographs cannot share a result.
      if (!results.add(result)) continue;
      photos.add(RoundTripPhoto(
        source: source,
        result: result,
        closed: closed,
        sender: sender,
        negative: kind == 'negative',
        name: entry['name'] is String ? entry['name'] as String : null,
      ));
    }
    if (mode != 'export' && photos.isEmpty) throw const RoundTripProblem('It names no photos.');
    return RoundTripRequest(sender, photos,
        mode: mode,
        look: look,
        temporarySources: json['temporarySources'] == true,
        pictureWindow: json['picture'] == 'window');
  }
}

class RoundTrips {
  RoundTrips(this.editor) {
    // Quitting ends every wait: what was never saved is not coming.
    // The listener stays registered with the binding for the app's life.
    AppLifecycleListener(onExitRequested: () async {
      leave();
      return AppExitResponse.exit;
    });
  }

  final EditorModel editor;

  /// The photographs sent and not yet let go, by the path each opened from.
  final Map<String, RoundTripPhoto> _photos = {};

  /// Whether the window was made smaller for a request, and goes back once its photographs
  /// have all closed.
  bool _smaller = false;

  /// What a photograph goes back as; null for one that was not sent.
  RoundTripPhoto? of(PhotoDocument? doc) => doc == null || doc.isMovie ? null : _photos[doc.path];

  /// The open photographs that go back, in the order they opened.
  List<PhotoDocument> get open => [
        for (final doc in editor.documents)
          if (of(doc) != null) doc,
      ];

  /// The app the shown photograph goes back to, else the one any open photograph does.
  String? get sender => (of(editor.active) ?? open.map(of).firstOrNull)?.sender;

  /// Takes a request's photographs as ones that go back, without opening them or touching the
  /// window: another app's panel opens them itself (panel_session.dart).
  void adopt(RoundTripRequest request) {
    for (final photo in request.photos) {
      _photos[photo.source] = photo;
    }
  }

  /// Opens a request: its photographs join the strip and the first is shown; the others open
  /// as they are chosen. A photograph sent again takes the new request's result.
  Future<void> receive(String path) async {
    final RoundTripRequest request;
    try {
      request = RoundTripRequest.parse(await File(path).readAsString());
    } on RoundTripProblem catch (problem) {
      return editor.showError('The photos could not be opened. ${problem.message}');
    } on FileSystemException {
      return editor.showError('The photos could not be opened. The request cannot be read.');
    }
    if (request.photos.isEmpty) {
      return editor.showError('The photos could not be opened. It names no photos.');
    }
    // An editor with nothing open works beside the sender, in the smaller window; one already
    // showing photographs keeps the window its person gave it.
    if (editor.documents.isEmpty && !_smaller) _smaller = await HostWindow.smallerWindow();
    for (final photo in request.photos) {
      final earlier = _photos[photo.source];
      if (earlier != null && earlier.result != photo.result) _decline(earlier);
      _photos[photo.source] = photo;
    }
    editor.notify();
    editor.library.setOpen(false);
    await editor.strip.openRoll([
      for (final photo in request.photos)
        PhotoFile(photo.name, path: photo.source, negative: photo.negative),
    ], shown: request.photos.first.source);
  }

  /// Export to…: the photograph (the shown one by default) developed at full size and written where
  /// the app that sent it looks. Answers what was saved, or null when nothing was. `target` lets
  /// panel Apply name an explicit entry even when two entries share one source file.
  Future<SavedExport?> save([PhotoDocument? doc, RoundTripPhoto? target,
      Future<bool> Function()? isCanceled]) async {
    doc ??= editor.active;
    final photo = target ?? of(doc);
    if (doc == null || photo == null) return null;
    // Looked at here and now, so Export All queues every photograph before any is written.
    if (!photo.saved &&
        FileSystemEntity.typeSync(photo.result) != FileSystemEntityType.notFound) {
      editor.showError('${photo.result.split('/').last} is already there, so the photo was not '
          'saved over it. Send the photo from ${photo.sender} again.');
      return null;
    }
    final slash = photo.result.lastIndexOf('/');
    final folder = photo.result.substring(0, slash), name = photo.result.substring(slash + 1);
    // Beside the result, so moving it into place is one step; hidden while it is written.
    final written = '$folder/.$name.saving-$pid.tif';
    photo.saving++;
    return editor.exporter.exportTo(
      doc,
      written,
      type: 'image/tiff',
      metadata: 'preserve',
      colorSpace: editor.exporter.colorSpaceFor('image/tiff'),
      title: 'Export to ${photo.sender}',
      to: photo.sender,
      finish: () async {
        if (isCanceled != null && await isCanceled()) {
          throw const FotufilmCancelled();
        }
        // Re-check right before placement so a concurrent writer is not silently clobbered.
        if (!photo.saved &&
            FileSystemEntity.typeSync(photo.result) != FileSystemEntityType.notFound) {
          throw FileSystemException(
              '${photo.result.split('/').last} is already there, so the photo was not saved over it.',
              photo.result);
        }
        await File(written).rename(photo.result);
        photo
          ..saving -= 1
          ..saved = true;
        editor.library.noteExported(photo.source);
        editor.notify();
        return photo.result;
      },
      discard: () async {
        photo.saving--;
        final file = File(written);
        if (await file.exists()) await file.delete();
        // Closed while it was being saved, and the save did not finish.
        if (_photos[photo.source] != photo) _decline(photo);
      },
    );
  }

  /// Export All to…: every open photograph that goes back is queued, and the exporter saves them one
  /// after another.
  void saveAll() {
    for (final doc in open) {
      save(doc).ignore();
    }
  }

  /// A photograph has closed: one never saved is not coming, and the sender is told. One whose
  /// save is still running is answered by that save.
  void closed(String path) {
    final photo = _photos.remove(path);
    if (photo == null) return;
    _decline(photo);
    if (_photos.isEmpty && _smaller) {
      _smaller = false;
      HostWindow.usualWindow();
    }
  }

  /// The app is quitting: no photograph still unsaved is coming, a save under way included.
  void leave() {
    for (final photo in _photos.values) {
      _decline(photo, quitting: true);
    }
  }

  void _decline(RoundTripPhoto photo, {bool quitting = false}) {
    if (photo.saved || photo.declined || (photo.saving > 0 && !quitting)) return;
    photo.declined = true;
    try {
      File(photo.closed).createSync();
    } on FileSystemException {
      // The request's folder has gone: nothing is waiting there.
    }
  }
}
