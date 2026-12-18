// Debug-build-only model for inspecting detected negative frame boundaries and comparing
// boundary-aware vs legacy film base estimation (Sources/FotufilmCore/NegativeFrameBoundary.swift).
import 'dart:ui';

import 'package:flutter/foundation.dart' show ChangeNotifier, kDebugMode;

import 'crop_geometry.dart';
import 'edit.dart';
import 'editor.dart';

/// Parsed response from the host RPC `negativeFrameBoundary`.
class FrameBoundaryReport {
  const FrameBoundaryReport({
    required this.width,
    required this.height,
    required this.angleDegrees,
    required this.hasDarkHolder,
    required this.hasBrightSurround,
    required this.isOrangeFilm,
    required this.coreRBMedian,
    required this.alreadyCropped,
    required this.windowQuad,
    required this.filmQuad,
    required this.pictureQuad,
    required this.pictureBounds,
    required this.rebateQuads,
    required this.legacyBounds,
    required this.lampTrim,
    required this.rebateTrim,
    required this.grooveTrim,
    required this.baseSource,
    required this.estimatedBase,
    required this.rebateBase,
    required this.cleanFilmBase,
    required this.legacyBase,
  });

  final int width, height;
  final double angleDegrees;
  final bool hasDarkHolder, hasBrightSurround, isOrangeFilm, alreadyCropped;
  final double coreRBMedian;
  final List<Offset> windowQuad, filmQuad, pictureQuad;
  final Rect pictureBounds;
  final List<List<Offset>> rebateQuads;
  final Rect? legacyBounds;
  final Map<String, int> lampTrim, rebateTrim, grooveTrim;
  final String baseSource;
  final List<double>? estimatedBase, rebateBase, cleanFilmBase, legacyBase;

  static FrameBoundaryReport? fromJson(Json? json) {
    if (json == null) return null;
    List<Offset> quad(Object? raw) {
      if (raw is! List || raw.length != 4) return cropPoints(fullCrop());
      return [
        for (final p in raw)
          Offset(((p as List)[0] as num).toDouble(), (p[1] as num).toDouble()),
      ];
    }

    Rect? rect(Object? raw) {
      if (raw is! List || raw.length != 4) return null;
      return Rect.fromLTRB(
        (raw[0] as num).toDouble(),
        (raw[1] as num).toDouble(),
        (raw[2] as num).toDouble(),
        (raw[3] as num).toDouble(),
      );
    }

    List<double>? rgb(Object? raw) {
      if (raw is! List || raw.length != 3) return null;
      return [for (final v in raw) (v as num).toDouble()];
    }

    Map<String, int> sides(Object? raw) {
      if (raw is! Map) return const {'left': 0, 'right': 0, 'top': 0, 'bottom': 0};
      return {
        'left': (raw['left'] as num?)?.toInt() ?? 0,
        'right': (raw['right'] as num?)?.toInt() ?? 0,
        'top': (raw['top'] as num?)?.toInt() ?? 0,
        'bottom': (raw['bottom'] as num?)?.toInt() ?? 0,
      };
    }

    final rebates = [
      for (final q in ((json['rebateQuads'] as List?) ?? const [])) quad(q),
    ];
    final pb = rect(json['pictureBounds']) ?? const Rect.fromLTRB(0, 0, 1, 1);
    return FrameBoundaryReport(
      width: (json['width'] as num?)?.toInt() ?? 0,
      height: (json['height'] as num?)?.toInt() ?? 0,
      angleDegrees: (json['angleDegrees'] as num?)?.toDouble() ?? 0,
      hasDarkHolder: json['hasDarkHolder'] == true,
      hasBrightSurround: json['hasBrightSurround'] == true,
      isOrangeFilm: json['isOrangeFilm'] == true,
      coreRBMedian: (json['coreRBMedian'] as num?)?.toDouble() ?? 0,
      alreadyCropped: json['alreadyCropped'] == true,
      windowQuad: quad(json['windowQuad']),
      filmQuad: quad(json['filmQuad']),
      pictureQuad: quad(json['pictureQuad']),
      pictureBounds: pb,
      rebateQuads: rebates,
      legacyBounds: rect(json['legacyBounds']),
      lampTrim: sides(json['lampTrim']),
      rebateTrim: sides(json['rebateTrim']),
      grooveTrim: sides(json['grooveTrim']),
      baseSource: json['baseSource'] as String? ?? 'legacy',
      estimatedBase: rgb(json['estimatedBase']),
      rebateBase: rgb(json['rebateBase']),
      cleanFilmBase: rgb(json['cleanFilmBase']),
      legacyBase: rgb(json['legacyBase']),
    );
  }
}

/// Maps a raw-scan quad into the oriented uncropped frame of `edit`.
List<Offset> orientScanQuad(List<Offset> quad, Json edit) {
  var q = quad;
  final turns = (((edit['rotation'] as num?) ?? 0).toInt()) % 4;
  for (var i = 0; i < turns; i++) {
    q = rotatedCrop(q);
  }
  if (edit['flip'] == true) {
    q = flippedCrop(q);
  }
  return q;
}

/// Maps a raw-scan axis-aligned rect into an oriented 4-corner quad for `edit`.
List<Offset> orientScanRect(Rect rect, Json edit) => orientScanQuad(
      [rect.topLeft, rect.topRight, rect.bottomRight, rect.bottomLeft],
      edit,
    );

class FrameBoundaryDebugTool extends ChangeNotifier {
  FrameBoundaryDebugTool(this.editor) {
    if (!kDebugMode) return;
    editor.renderOptionSources.add(_options);
    editor.addListener(_follow);
  }

  final EditorModel editor;

  bool get available => kDebugMode;

  bool get showing =>
      kDebugMode &&
      editor.panel == Panel.frameDebug &&
      editor.inspectorOpen &&
      editor.negatives.negative != null;

  // Overlay layer visibility toggles
  bool showPicture = true;
  bool showFilm = true;
  bool showRebate = true;
  bool showWindow = false;
  bool showLegacy = false;

  /// Show the raw uninverted scan under the overlays (`true`) or the live inverted positive (`false`).
  bool showRawScan = true;

  FrameBoundaryReport? report;
  String? error;
  bool loading = false;

  String? _loadedKey;
  bool _wasShowing = false;
  int _generation = 0;

  void setLayer({
    bool? picture,
    bool? film,
    bool? rebate,
    bool? window,
    bool? legacy,
  }) {
    if (picture != null) showPicture = picture;
    if (film != null) showFilm = film;
    if (rebate != null) showRebate = rebate;
    if (window != null) showWindow = window;
    if (legacy != null) showLegacy = legacy;
    notifyListeners();
  }

  void setShowRawScan(bool raw) {
    if (showRawScan == raw) return;
    showRawScan = raw;
    notifyListeners();
    editor.renderer?.schedule();
  }

  /// While Frame Debug is open, develop the whole uncropped scan so all detected boundaries align
  /// 1:1 with the viewer canvas.
  Json _options(PhotoDocument doc) {
    if (!showing || doc != editor.active) return const <String, dynamic>{};
    return {
      'cropMode': true,
      if (showRawScan) 'original': true,
      'edit': copyEdit(doc.edit)
        ..['crop'] = fullCrop()
        ..['ratio'] = 'free',
    };
  }

  String? _activeKey() {
    final doc = editor.active;
    final neg = editor.negatives.negative;
    if (doc == null || neg == null) return null;
    return '${doc.handle}|${neg['lightFrame'] ?? ''}|${neg['scanEncoding'] ?? ''}';
  }

  void _follow() {
    final now = showing;
    if (now != _wasShowing) {
      _wasShowing = now;
      if (now && editor.view.zoom != null) editor.setZoom(null);
      editor.renderer?.schedule();
    }
    if (!now) return;
    final key = _activeKey();
    if (key != _loadedKey && editor.engine != null) {
      refresh();
    }
  }

  Future<void> refresh() async {
    if (!kDebugMode) return;
    final engine = editor.engine;
    final doc = editor.active;
    final neg = editor.negatives.negative;
    if (doc == null || neg == null) {
      if (report != null || error != null || loading || _loadedKey != null) {
        report = null;
        error = null;
        loading = false;
        _loadedKey = null;
        notifyListeners();
      }
      return;
    }
    if (engine == null) return;
    final key = _activeKey();
    final gen = ++_generation;
    _loadedKey = key;
    loading = true;
    error = null;
    notifyListeners();
    try {
      final answer = await engine.call('negativeFrameBoundary', {
        'handle': doc.handle,
        if (neg['lightFrame'] != null) 'lightFrame': neg['lightFrame'],
        if (neg['scanEncoding'] != null) 'scanEncoding': neg['scanEncoding'],
      });
      if (gen != _generation) return;
      report = FrameBoundaryReport.fromJson(answer.json);
      loading = false;
      notifyListeners();
    } catch (e) {
      if (gen != _generation) return;
      report = null;
      error = e.toString();
      loading = false;
      notifyListeners();
    }
  }

  /// Applies the detected exposed picture quad to `negative.area` (Picture Area).
  void applyAsPictureArea() {
    final r = report;
    if (r == null || editor.negatives.negative == null) return;
    final quad = orientScanQuad(r.pictureQuad, editor.edit);
    if (!validCrop(quad)) return;
    editor.negatives.setArea(quad);
    editor.endEdit();
  }

  /// Applies the detected exposed picture quad as the edit's 4-corner crop and closes the debug view.
  void applyAsCrop() {
    final r = report;
    if (r == null) return;
    final quad = orientScanQuad(r.pictureQuad, editor.edit);
    if (!validCrop(quad)) return;
    editor.change({
      'cropShape': 'corners',
      'ratio': 'free',
      'crop': cropJson(quad),
    });
    editor.endEdit();
  }

  /// Sets `negative.border` explicitly to the legacy `estimatedFilmBase` RGB for live A/B comparison.
  void applyLegacyBase() {
    final legacy = report?.legacyBase;
    final neg = editor.negatives.negative;
    if (legacy == null || neg == null) return;
    editor.change({
      'negative': {
        ...neg,
        'border': legacy,
        'borderAnchor': 'filmBase',
      },
    });
    editor.endEdit();
  }

  /// Restores automatic boundary-aware film base estimation (`negative.border = null`).
  void restoreAutoBase() {
    final neg = editor.negatives.negative;
    if (neg == null) return;
    editor.change({
      'negative': {
        ...neg,
        'border': null,
      },
    });
    editor.endEdit();
  }
}
