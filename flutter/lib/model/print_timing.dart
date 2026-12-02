// Print-stage colour balance eyedropper and one-shot print auto-exposure.
// Acts strictly on print controls (Scan Exposure / Screen CMY, enlarger Paper Exposure / M / Y,
// or cinema Printer Lights), leaving camera/film exposure untouched.
import 'dart:async';
import 'dart:ui' show Offset;

import '../engine/engine.dart';
import 'catalogue.dart';
import 'edit.dart';
import 'editor.dart';
import 'saved_edits.dart';
import 'selective.dart' show frameSamplePoint;

class PrintTimingTool {
  PrintTimingTool(this.editor) {
    editor.addListener(_followShown);
  }

  final EditorModel editor;

  bool pickingBalance = false;
  bool busy = false;
  String? _busyMessage;
  String? _notice;
  int _generation = 0;
  PhotoDocument? _shown;

  String? get status {
    if (_busyMessage != null) return _busyMessage;
    if (pickingBalance) return 'Click something grey or white on the print';
    return _notice;
  }

  bool get _hasEditablePhoto {
    final doc = editor.active;
    if (doc == null || editor.engine == null || editor.exporting) return false;
    if (doc.edit['stock'] == null) return false;
    return !fixedStockSettings(editor.selectedStock);
  }

  Json? get _medium => Catalogue.profileMedium(editor.edit, editor.selectedStock);

  /// Whether the active film and output medium expose print-stage exposure controls
  /// (Digital Reference, Lab Scan, optical enlarger paper, or cinema release print).
  bool get canAutoExpose {
    if (!_hasEditablePhoto) return false;
    final medium = _medium;
    if (medium == null) return false;
    return medium['screenConversion'] == true ||
        medium['enlarger'] == true ||
        medium['printerLights'] == true;
  }

  /// Whether the active film and output medium expose print-stage colour filtration
  /// (colour negatives on Digital Reference/Lab Scan, colour films on optical papers or
  /// cinema release print).
  bool get canPickBalance {
    if (!_hasEditablePhoto) return false;
    final stock = editor.selectedStock;
    final medium = _medium;
    if (stock == null || medium == null) return false;
    if (stock['monochrome'] == true) return false;
    return medium['screenCMY'] == true ||
        medium['enlarger'] == true ||
        medium['printerLights'] == true;
  }

  void _followShown() {
    final shown = editor.active;
    final switched = !identical(shown, _shown);
    _shown = shown;
    var changed = false;
    if (switched && _notice != null) {
      _notice = null;
      changed = true;
    }
    if ((switched || !canPickBalance) && pickingBalance) {
      pickingBalance = false;
      changed = true;
    }
    if (changed) scheduleMicrotask(editor.notify);
  }

  void togglePicking() {
    if (pickingBalance) {
      cancel();
      return;
    }
    if (!canPickBalance || busy) return;
    if (editor.crop.showing) editor.crop.leave();
    if (editor.selective.sampling) editor.selective.setSampling(false);
    if (editor.negatives.sampling) editor.negatives.setPicking(null);
    _shown = editor.active;
    _notice = null;
    pickingBalance = true;
    editor.notify();
  }

  void cancel() {
    _generation++;
    final changed = pickingBalance || busy || _busyMessage != null || _notice != null;
    pickingBalance = false;
    busy = false;
    _busyMessage = null;
    _notice = null;
    if (changed) editor.notify();
  }

  /// One-shot print-stage auto-exposure. Leaves camera/film exposure untouched.
  Future<void> autoExpose() async {
    final doc = editor.active, engine = editor.engine;
    if (doc == null || engine == null || !canAutoExpose || busy) return;
    final generation = ++_generation;
    final edit = doc.edit;
    pickingBalance = false;
    busy = true;
    _busyMessage = 'Auto-exposing print';
    _notice = null;
    editor.notify();
    bool current() => generation == _generation && editor.active == doc && identical(doc.edit, edit);
    try {
      final videoTime = editor.renderOptions(doc)['videoTime'];
      final request = {
        ...renderRequest(
          catalogue: editor.catalogue,
          handle: doc.handle,
          edit: edit,
          stock: editor.stockById(edit['stock'] as String?),
          maxEdge: 1024,
        ),
        'original': false,
        'videoTime': ?videoTime,
      };
      final answer = await engine.call('autoPrintExposure', {
        'handle': doc.handle,
        'edit': edit,
        'render': request,
      });
      if (!current()) return;
      final profilePatch = (answer.json['profile'] as Map?)?.cast<String, dynamic>();
      final limited = answer.json['limited'] == true;
      busy = false;
      _busyMessage = null;
      _notice = limited ? 'Print exposure reached its range limit' : null;
      if (profilePatch != null && profilePatch.isNotEmpty) {
        editor.change({
          'profile': {...(edit['profile'] as Map).cast<String, dynamic>(), ...profilePatch},
        });
      } else {
        editor.notify();
      }
    } catch (e) {
      if (generation == _generation && editor.active == doc) {
        busy = false;
        _busyMessage = null;
        editor
          ..error = e is FotufilmCancelled ? null : '$e'
          ..notify();
      }
    }
  }

  /// Maps a unit point on the displayed (possibly framed) picture into unframed photograph
  /// unit coordinates, then solves green-anchored print colour balance on that patch.
  Future<void> sampleBalance(Offset displayedUnitPoint) async {
    final doc = editor.active, engine = editor.engine;
    if (doc == null || engine == null || !pickingBalance || busy) return;
    final photoPoint = _unframedPoint(doc, displayedUnitPoint);
    if (photoPoint == null) return;
    final generation = ++_generation;
    final edit = doc.edit;
    final preview = doc.preview;
    final edge = preview != null
        ? (preview.width > preview.height ? preview.width : preview.height)
        : (doc.previewEdge > 0 ? doc.previewEdge : 1024);
    final videoTime = editor.renderOptions(doc)['videoTime'];
    final request = {
      ...renderRequest(
        catalogue: editor.catalogue,
        handle: doc.handle,
        edit: edit,
        stock: editor.stockById(edit['stock'] as String?),
        maxEdge: edge.clamp(256, 1024).toInt(),
      ),
      'original': false,
      'videoTime': ?videoTime,
    };
    busy = true;
    _busyMessage = 'Balancing print colour';
    _notice = null;
    editor.notify();
    bool current() => generation == _generation && editor.active == doc && identical(doc.edit, edit);
    try {
      final answer = await engine.call('balancePrintNeutral', {
        'render': request,
        'point': [photoPoint.dx, photoPoint.dy],
      });
      if (!current()) return;
      final profilePatch = (answer.json['profile'] as Map?)?.cast<String, dynamic>();
      final limited = answer.json['limited'] == true;
      pickingBalance = false;
      busy = false;
      _busyMessage = null;
      _notice = limited ? 'Print colour balance reached its range limit' : null;
      if (profilePatch != null && profilePatch.isNotEmpty) {
        editor.change({
          'profile': {...(edit['profile'] as Map).cast<String, dynamic>(), ...profilePatch},
        });
      } else {
        editor.notify();
      }
    } catch (e) {
      if (generation == _generation && editor.active == doc) {
        // Keep `pickingBalance` armed on failure (e.g. clipped sample) so the user can click
        // another neutral tone immediately without re-enabling the eyedropper.
        busy = false;
        _busyMessage = null;
        editor
          ..error = e is FotufilmCancelled ? null : '$e'
          ..notify();
      }
    }
  }

  Offset? _unframedPoint(PhotoDocument doc, Offset unit) {
    if (unit.dx < 0 || unit.dx > 1 || unit.dy < 0 || unit.dy > 1) return null;
    final mapped = frameSamplePoint([unit.dx, unit.dy], doc.shownAnswer?['framePlan'] as Map?);
    return mapped == null ? null : Offset(mapped[0], mapped[1]);
  }
}
