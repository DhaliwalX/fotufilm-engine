// The pictures of the prints on show: the engine's picture of each file, as large as the prints
// lie, and a negative as it prints once its scan was read small (strip_frames.dart). A few sizes
// are asked for, so that zooming the desk by one step finds most of them drawn.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../../model/editor.dart';
import '../../../model/library_model.dart';
import '../../../model/strip_frames.dart';

/// The picture of one print.
class DeskPicture {
  ui.Image? image;

  /// The size it was asked for at.
  int edge = 0;

  /// A negative as it prints, rather than its scan.
  bool positive = false;

  /// The engine draws none of the file.
  bool none = false;

  /// How far it has come in: one that was drawn already is there at once.
  double shown = 1;
}

class DeskPictures extends ChangeNotifier {
  DeskPictures(this.library) {
    _frames.changes.addListener(_developed);
  }
  final PhotoLibrary library;
  StripFrames get _frames => library.editor.strip.frames;

  final _held = <String, DeskPicture>{};
  Map<String, (LibraryPhoto, int)> _wanted = {};

  /// Small copies of negatives as they print, and the edit each was printed from, for the sizes
  /// that show hundreds at once.
  final _small = <String, (ui.Image, Json)>{};
  static const _smallKept = 3000;

  /// The picture edges asked for.
  static const edges = [192, 480, PhotoLibrary.thumbnailEdge, 1024];

  /// The least of them for a print `pixels` long.
  static int edgeFor(double pixels) =>
      edges.firstWhere((edge) => edge >= pixels * .92, orElse: () => edges.last);

  @override
  void dispose() {
    _frames.changes.removeListener(_developed);
    // A picture still on its way finds nothing to come to.
    _held.clear();
    super.dispose();
  }

  DeskPicture? operator [](String key) => _held[key];

  Iterable<DeskPicture> get arriving => _held.values.where((p) => p.shown < 1);

  static String _stamp(LibraryPhoto photo) => '${photo.size}:${photo.modified}';

  /// Asks for the pictures of what is on show, the first of them first, and lets the rest go.
  void want(List<(LibraryPhoto, int)> photos) {
    _wanted = {};
    for (final (photo, edge) in photos) {
      _wanted.update(photo.key, (was) => (photo, math.max(was.$2, edge)),
          ifAbsent: () => (photo, edge));
    }
    _held.removeWhere((key, _) => !_wanted.containsKey(key));
    _frames.shownPictures =
        _wanted.values.where((p) => p.$1.negative && p.$2 > edges.first).length;
    // The newest request is drawn first.
    for (final (photo, edge) in _wanted.values.toList().reversed) {
      _ask(photo, edge);
    }
  }

  bool _develops(LibraryPhoto photo) =>
      photo.negative && photo.kind != 'video' && _frames.available;

  void _ask(LibraryPhoto photo, int edge) {
    final held = _held.putIfAbsent(photo.key, DeskPicture.new);
    if (_develops(photo)) {
      if (_print(photo, held, edge)) return;
    } else if (held.positive) {
      // No longer a folder of negatives.
      held
        ..image = null
        ..positive = false;
    }
    if (held.image != null && held.edge >= edge) return;
    final thumbnails = library.thumbnails, stamp = _stamp(photo);
    if (held.image == null) {
      // One drawn at another size stands in.
      for (final other in edges.reversed) {
        if (thumbnails.peek(photo.file, other, stamp) case final image?) {
          _take(photo, held, image, other, fresh: false);
          break;
        }
      }
      if (held.image != null && held.edge >= edge) return;
    }
    held.none = thumbnails.failed(photo.file, edge, stamp);
    if (held.none) return;
    thumbnails
        .request(photo.file, maxEdge: edge, stamp: stamp, wanted: () => library.open && _wanted[photo.key]?.$2 == edge)
        .then((image) {
      final now = _held[photo.key];
      if (now == null || _wanted[photo.key]?.$1.file != photo.file) return;
      if (image == null) {
        now.none = now.image == null && thumbnails.failed(photo.file, edge, stamp);
      } else if (!now.positive && (now.image == null || now.edge < edge)) {
        _take(photo, now, image, edge, fresh: now.image == null);
      }
      notifyListeners();
    });
  }

  void _take(LibraryPhoto photo, DeskPicture held, ui.Image image, int edge,
      {required bool fresh, bool positive = false}) {
    held
      ..image = image
      ..edge = edge
      ..positive = positive
      ..none = false
      ..shown = fresh ? 0 : 1;
    // A negative lies as it prints, which its crop may give another shape than its scan's.
    if (positive || !photo.negative || library.shapes.of(photo.key) == null) {
      library.shapes.learn(photo.key, image.width, image.height);
    }
  }

  /// Takes the negative as it prints, asking for its scan to be read and developed with the edit
  /// it opens with. Answers whether that is the picture held.
  bool _print(LibraryPhoto photo, DeskPicture held, int edge) {
    final file = photo.file, edit = _frames.editOf(file);
    if (edge <= edges.first && edit != null) {
      if (_small[file] case (final image, final from) when identical(from, edit)) {
        if (!identical(held.image, image)) {
          _take(photo, held, image, edge, fresh: false, positive: true);
        }
        return true;
      }
    }
    final image = _frames.picture(file, edge: edge, wanted: () => library.open && _wanted.containsKey(photo.key));
    if (image == null) return held.positive;
    if (!held.positive || !identical(held.image, image)) {
      _take(photo, held, image, edge, fresh: held.image == null, positive: true);
      if (_frames.printedFrom(file) case final from?) _keepSmall(file, image, from);
    }
    return true;
  }

  void _keepSmall(String file, ui.Image image, Json edit) {
    final scale = math.min(1.0, edges.first / math.max(image.width, image.height));
    final width = math.max(1, (image.width * scale).round()),
        height = math.max(1, (image.height * scale).round());
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawImageRect(
        image,
        ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
        ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
        ui.Paint()..filterQuality = ui.FilterQuality.medium);
    final picture = recorder.endRecording();
    _small.remove(file);
    _small[file] = (picture.toImageSync(width, height), edit);
    picture.dispose();
    if (_small.length > _smallKept) _small.remove(_small.keys.first);
  }

  /// A frame was read or its picture came.
  void _developed() {
    if (!library.open) return;
    var changed = false;
    for (final (photo, edge) in _wanted.values) {
      if (!_develops(photo)) continue;
      final held = _held[photo.key];
      if (held == null) continue;
      final before = held.image;
      _print(photo, held, edge);
      changed = changed || !identical(before, held.image);
    }
    if (changed) notifyListeners();
  }
}
