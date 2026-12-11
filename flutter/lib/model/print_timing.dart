// Print-stage colour balance eyedropper and one-shot print auto-exposure.
// Auto (beside Print Exposure) sets the print's own exposure, whatever times the print, and
// meters a scanned negative on its picture alone: its picked picture area, or the frame as
// cropped. Balance on Grey acts on the medium's colour controls (Screen CMY, enlarger M / Y, or
// cinema Printer Lights). Camera/film exposure is left untouched.
import 'dart:async';
import 'dart:ui' show Offset, Rect;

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
  bool selectingMeterRegion = false;
  bool busy = false;
  String? _busyMessage;
  String? _notice;
  int _generation = 0;
  PhotoDocument? _shown;

  bool get activeTool => pickingBalance || selectingMeterRegion;

  String? get status {
    if (_busyMessage != null) return _busyMessage;
    if (pickingBalance) return 'Click something that should print grey or white';
    if (selectingMeterRegion) {
      final r = meterRegion;
      if (r == null) return 'Drag over your subject to meter it';
      final pct = (r.width * r.height * 100).round().clamp(1, 100);
      return 'Metering $pct% of the frame · Drag to adjust · Return when done';
    }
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

  /// Whether the active film and output medium support Vogel PrintMeterGrid region metering
  /// (Digital Reference on color/mono negatives, RA-4 color paper, or cinema release print).
  /// Strictly gated on the Vogel engine so Halide never exposes an inactive control.
  bool get canSelectMeterRegion {
    if (!editor.isVogelEngine || !_hasEditablePhoto) return false;
    final stock = editor.selectedStock;
    final medium = _medium;
    if (stock == null || medium == null) return false;
    if (stock['reversal'] == true || stock['reflectionPrint'] == true) return false;
    final mediumId = (editor.edit['medium'] ?? stock['defaultMedium'] ?? 'screen') as String?;
    if (mediumId == 'lab-scan' || mediumId == 'cineon-log' || mediumId == 'negative') {
      return false;
    }
    if (medium['screenConversion'] == true || medium['printerLights'] == true) return true;
    if (medium['enlarger'] == true && stock['monochrome'] != true) return true;
    return false;
  }

  /// Normalized `[0..1]` meter region currently saved on the active edit, or null for full frame.
  Rect? get meterRegion {
    final raw = editor.edit['meterRegion'];
    if (raw is! List || raw.length != 4) return null;
    final x = (raw[0] as num?)?.toDouble();
    final y = (raw[1] as num?)?.toDouble();
    final w = (raw[2] as num?)?.toDouble();
    final h = (raw[3] as num?)?.toDouble();
    if (x == null || y == null || w == null || h == null) return null;
    if (!x.isFinite || !y.isFinite || !w.isFinite || !h.isFinite) return null;
    if (w < 0.02 || h < 0.02) return null;
    final cx = x.clamp(0.0, 1.0 - 0.02);
    final cy = y.clamp(0.0, 1.0 - 0.02);
    final cw = w.clamp(0.02, 1.0 - cx);
    final ch = h.clamp(0.02, 1.0 - cy);
    return Rect.fromLTWH(cx, cy, cw, ch);
  }

  /// What the Metering control reads out under Subject Area.
  String get meterRegionSummary {
    final r = meterRegion;
    if (r == null) return selectingMeterRegion ? 'Drag over your subject' : 'Whole frame';
    final pct = (r.width * r.height * 100).round().clamp(1, 100);
    return 'Metering $pct% of the frame';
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
    if ((switched || !canSelectMeterRegion) && selectingMeterRegion) {
      selectingMeterRegion = false;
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
    if (editor.negatives.selectingArea) editor.negatives.leaveArea();
    _shown = editor.active;
    _notice = null;
    selectingMeterRegion = false;
    pickingBalance = true;
    editor.notify();
  }

  void toggleMeterRegion() {
    if (selectingMeterRegion) {
      finishMeterRegion();
      return;
    }
    if (!canSelectMeterRegion || busy) return;
    if (editor.crop.showing) editor.crop.leave();
    if (editor.selective.sampling) editor.selective.setSampling(false);
    if (editor.negatives.sampling) editor.negatives.setPicking(null);
    if (editor.negatives.selectingArea) editor.negatives.leaveArea();
    _shown = editor.active;
    _notice = null;
    pickingBalance = false;
    selectingMeterRegion = true;
    editor.notify();
  }

  void finishMeterRegion() {
    if (!selectingMeterRegion) return;
    editor.endEdit();
    selectingMeterRegion = false;
    editor.notify();
  }

  /// Updates the active edit's normalized meter region (`[x, y, w, h]` in `0..1`). Pass
  /// `grouped: true` while dragging so the entire gesture coalesces into one Undo step.
  void setMeterRegion(Rect? region, {bool grouped = false}) {
    if (editor.active == null) return;
    List<double>? encoded;
    if (region != null) {
      final left = region.left.clamp(0.0, 1.0 - 0.02);
      final top = region.top.clamp(0.0, 1.0 - 0.02);
      final right = region.right.clamp(left + 0.02, 1.0);
      final bottom = region.bottom.clamp(top + 0.02, 1.0);
      final w = right - left;
      final h = bottom - top;
      if (w >= 0.02 && h >= 0.02) {
        double round4(double v) => (v * 10000).round() / 10000;
        encoded = [round4(left), round4(top), round4(w), round4(h)];
      }
    }
    if (grouped) {
      editor.patch({'meterRegion': encoded}, group: 'meterRegion');
    } else {
      editor.change({'meterRegion': encoded});
    }
  }

  void endMeterRegionEdit() => editor.endEdit();

  void clearMeterRegion() {
    if (meterRegion == null && !selectingMeterRegion) return;
    selectingMeterRegion = false;
    editor.change({'meterRegion': null});
  }

  void cancel() {
    _generation++;
    final changed =
        pickingBalance || selectingMeterRegion || busy || _busyMessage != null || _notice != null;
    if (selectingMeterRegion) editor.endEdit();
    pickingBalance = false;
    selectingMeterRegion = false;
    busy = false;
    _busyMessage = null;
    _notice = null;
    if (changed) editor.notify();
  }

  /// One-shot print-stage auto-exposure, onto Print Exposure. Leaves camera/film exposure
  /// untouched. The engine meters a scanned negative inside its picked picture area.
  Future<void> autoExpose() async {
    final doc = editor.active, engine = editor.engine;
    if (doc == null || engine == null || !canAutoExpose || busy) return;
    final generation = ++_generation;
    final edit = doc.edit;
    pickingBalance = false;
    selectingMeterRegion = false;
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
