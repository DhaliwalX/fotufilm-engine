// The pictures of the prints on show: the engine's picture of each file, as large as the prints
// lie, and a negative as it prints once its scan was read small (strip_frames.dart). A few sizes
// are asked for, so that zooming the desk by one step finds most of them drawn. The least is the
// small picture a camera leaves in its files, read in a moment, which stands in for a larger one
// until that is drawn.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../../model/editor.dart';
import '../../../model/host_thumbnails.dart';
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
  DeskPictures(this.library, {this.beside = false}) {
    _frames.changes.addListener(_developed);
  }
  final PhotoLibrary library;

  /// Whether they show beside the editor, and not only while the library is open.
  final bool beside;
  bool get _shows => beside || library.open;
  StripFrames get _frames => library.editor.strip.frames;

  final _held = <String, DeskPicture>{};
  Map<String, (LibraryPhoto, int)> _wanted = {};

  /// What was asked for and has not come yet, by photo and edge.
  final _asked = <(String, int)>{};

  /// Small copies of negatives as they print, and the edit each was printed from, for the sizes
  /// that show hundreds at once.
  final _small = <String, (ui.Image, Json)>{};
  static const _smallKept = 3000, _smallEdge = 192;

  /// The picture edges asked for: the first two are within a camera's own small picture.
  static const edges = [128, HostThumbnails.smallEdge, 480, PhotoLibrary.thumbnailEdge, 1024];

  /// The least of them for a print `pixels` long. Where a thousand prints show at once, the
  /// camera's own picture does for one a little larger too: a sharper one takes far longer.
  static int edgeFor(double pixels) => pixels * .83 <= HostThumbnails.smallEdge
      ? edges.firstWhere((edge) => edge >= pixels * .83)
      : edges.firstWhere((edge) => edge >= pixels * .92, orElse: () => edges.last);

  @override
  void dispose() {
    _frames.changes.removeListener(_developed);
    _count(0);
    // A picture still on its way finds nothing to come to.
    _held.clear();
    super.dispose();
  }

  /// How many negatives this shows larger than its small copies, among all that are shown.
  int _counted = 0;
  void _count(int shown) {
    _frames.shownPictures += shown - _counted;
    _counted = shown;
  }

  DeskPicture? operator [](String key) => _held[key];

  Iterable<DeskPicture> get arriving => _held.values.where((p) => p.shown < 1);

  static String _stamp(LibraryPhoto photo) => '${photo.size}:${photo.modified}';

  /// Asks for the pictures of what is on show, the first of them first, and lets the rest go. Of
  /// the first `inView`, those with nothing to show yet come before those a small picture stands
  /// in for.
  void want(List<(LibraryPhoto, int)> photos, {int inView = 0}) {
    _wanted = {};
    for (final (photo, edge) in photos) {
      _wanted.update(photo.key, (was) => (photo, math.max(was.$2, edge)),
          ifAbsent: () => (photo, edge));
    }
    _held.removeWhere((key, _) => !_wanted.containsKey(key));
    _count(_wanted.values.where((p) => p.$1.negative && p.$2 > _smallEdge).length);
    // The newest request is drawn first.
    final wanted = _wanted.values.toList();
    for (final (photo, edge) in wanted.reversed) {
      _ask(photo, edge);
      if (edge > edges.first && _held[photo.key]?.image == null && HostThumbnails.hasSmall(photo.name)) {
        _request(photo, edges.first);
      }
    }
    for (final (photo, edge) in wanted.take(inView).toList().reversed) {
      if (_held[photo.key]?.image == null && !HostThumbnails.hasSmall(photo.name)) _ask(photo, edge);
    }
    // Those drawn before are there at once.
    notifyListeners();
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
    held.none = held.image == null && thumbnails.failed(photo.file, edge, stamp);
    if (!thumbnails.failed(photo.file, edge, stamp)) _request(photo, edge);
  }

  /// Draws the file at `edge`, which is what is wanted of it or less, to stand in meanwhile.
  void _request(LibraryPhoto photo, int edge) {
    final stamp = _stamp(photo), thumbnails = library.thumbnails;
    if (!_asked.add((photo.key, edge))) return thumbnails.hurry(photo.file, edge, stamp);
    bool wanted() {
      final now = _wanted[photo.key]?.$2;
      return _shows && now != null && (now == edge || (edge < now && _held[photo.key]?.image == null));
    }

    thumbnails.request(photo.file, maxEdge: edge, stamp: stamp, wanted: wanted).then((image) {
      _asked.remove((photo.key, edge));
      final now = _held[photo.key], asked = _wanted[photo.key];
      if (now == null || asked?.$1.file != photo.file) return;
      if (image != null) {
        if (now.positive || (now.image != null && now.edge >= edge)) return;
        _take(photo, now, image, edge, fresh: now.image == null);
      } else if (now.image == null && asked!.$2 == edge) {
        now.none = thumbnails.failed(photo.file, edge, stamp);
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
    if (edge <= _smallEdge && edit != null) {
      if (_small[file] case (final image, final from) when identical(from, edit)) {
        if (!identical(held.image, image)) {
          _take(photo, held, image, edge, fresh: false, positive: true);
        }
        return true;
      }
    }
    final image = _frames.picture(file, edge: edge, wanted: () => _shows && _wanted.containsKey(photo.key));
    if (image == null) return held.positive;
    if (!held.positive || !identical(held.image, image)) {
      _take(photo, held, image, edge, fresh: held.image == null, positive: true);
      if (_frames.printedFrom(file) case final from?) _keepSmall(file, image, from);
    }
    return true;
  }

  void _keepSmall(String file, ui.Image image, Json edit) {
    final scale = math.min(1.0, _smallEdge / math.max(image.width, image.height));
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
    if (!_shows) return;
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
