// Print frames (web/src/print-frame.js): the frames the film and medium offer, the engine's plan
// for the chosen one, and the frame the finished picture develops in. The engine draws
// the frame itself.
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import 'crop_geometry.dart';
import 'editor.dart';

/// What the engine plans a frame from (print-frame.js `frameRequest`): `printLight`'s menu value
/// is the light the print is viewed under.
Json frameRequest(Json edit, List<Json> printLights, {int width = 1, int height = 1}) {
  final profile = (edit['profile'] as Map?) ?? const {};
  final light = profile['printLight'];
  final surface = profile['printSurface'];
  return {
    'kind': 'print-frame',
    'stock': edit['stock'],
    'frame': edit['printFrame'] ?? 'none',
    'format': edit['format'],
    'medium': edit['medium'],
    'margin': edit['printFrameMargin'] ?? 1,
    'frameNumber': edit['printFrameNumber'] ?? 1,
    'edgePrinting': edit['printFrameEdgePrinting'] ?? true,
    'framing': edit['printFrameFraming'] ?? const [0, 0],
    'frames': edit['printFrameCount'] ?? 1,
    'camera': edit['printFrameCamera'] ?? 'panoramic',
    'viewingKelvin': printLights.where((c) => c['id'] == light).firstOrNull?['value'],
    if (surface is String) 'printSurface': surface,
    'width': width,
    'height': height,
  };
}

/// A film border's framing after the picture is dragged `drag` screen points from `start`, where
/// `plan`'s framed picture is shown `shown` points wide: the photograph follows the pointer under
/// the aperture, as far as its edges.
List<double> framingAfterDrag(List<double> start, ui.Offset drag, Map plan, double shown) {
  double n(Map m, String key) => (m[key] as num).toDouble();
  final crop = plan['crop'] as Map, fraction = plan['cropFraction'] as Map;
  final size = (plan['placement'] as Map)['size'] as Map;
  // Screen points to photograph pixels; the crop is the photograph's pixels inside the frame.
  final pixels = drag * (n(size, 'width') / shown);
  double moved(double from, double by, double cropped, double share) {
    final spare = cropped / share - cropped;
    return spare < 1 ? from : (from - 2 * by / spare).clamp(-1.0, 1.0);
  }

  return [
    moved(start[0], pixels.dx, n(crop, 'width'), n(fraction, 'width')),
    moved(start[1], pixels.dy, n(crop, 'height'), n(fraction, 'height')),
  ];
}

/// The photograph's part of a picture framed as `framePlan` says, in fractions of it from the top
/// left. Null when unframed.
ui.Rect? photographInFrame(Map? framePlan) {
  final placement = framePlan?['placement'] as Map?;
  if (placement == null || (framePlan?['configuration'] as Map?)?['frame'] == 'none') return null;
  double n(String of, String key) => ((placement[of] as Map)[key] as num).toDouble();
  final width = n('size', 'width'), height = n('size', 'height');
  return ui.Rect.fromLTWH(
      n('image', 'x') / width,
      (height - n('image', 'y') - n('image', 'height')) / height,
      n('image', 'width') / width,
      n('image', 'height') / height);
}

/// Whether an edit asks for a frame around its picture.
bool framesPicture(Json edit) => (edit['printFrame'] ?? 'none') != 'none';

/// Full-resolution framed size for the rendered picture described by `framePlan` (from a render
/// answer), scaled to `unframed` photograph pixels so 100% zoom stays 1:1. Null when unframed.
ui.Size? framedSizeFromPlan(Json? framePlan, ui.Size unframed) {
  if (framePlan == null) return null;
  final configuration = framePlan['configuration'] as Map?;
  if (configuration?['frame'] == 'none') return null;
  final placement = framePlan['placement'] as Map?;
  final size = placement?['size'] as Map?;
  final image = placement?['image'] as Map?;
  if (size == null || image == null) return null;
  final fw = (size['width'] as num?)?.toDouble() ?? 0;
  final fh = (size['height'] as num?)?.toDouble() ?? 0;
  final iw = (image['width'] as num?)?.toDouble() ?? 0;
  final ih = (image['height'] as num?)?.toDouble() ?? 0;
  if (fw <= 0 || fh <= 0 || iw <= 0 || ih <= 0) return null;
  final cropFraction = framePlan['cropFraction'] as Map?;
  final cfw = (cropFraction?['width'] as num?)?.toDouble() ?? 1;
  final cfh = (cropFraction?['height'] as num?)?.toDouble() ?? 1;
  final scale = ((unframed.width * cfw) / iw + (unframed.height * cfh) / ih) * 0.5;
  if (!scale.isFinite || scale <= 0) return null;
  return ui.Size(fw * scale, fh * scale);
}

class PrintFrame extends ChangeNotifier {
  PrintFrame(this.editor) {
    editor.renderOptionSources.add(_options);
  }

  final EditorModel editor;

  /// Whether this host draws frames. On one that does not no frame is offered, and a photograph
  /// whose edit names one prints and exports without it.
  bool get offered => editor.engine?.capabilities['printFrames'] != false;

  List<Json> get _printLights =>
      ((editor.catalogue.profileMenus['printLight'] as List?) ?? const []).cast<Json>();

  /// The frame request for `doc`'s finished picture: only the photograph as it will print, never
  /// the crop tool's uncropped frame or a pipeline stage (and small pictures never ask).
  Json _options(PhotoDocument doc) {
    if (!offered || !framesPicture(editor.shownEdit(doc))) return const {};
    final others = {
      for (final source in editor.renderOptionSources)
        if (source != _options) ...source(doc),
    };
    if (others['cropMode'] == true || others['stage'] != null) return const {};
    return {'printFrame': request(editor.shownEdit(doc))};
  }

  /// The frame an export of `edit` is developed in, or null.
  Json? request(Json edit) =>
      offered && framesPicture(edit) ? frameRequest(edit, _printLights) : null;

  // ── The plan ──────────────────────────────────────────────────────────────────────────────

  String? _key;
  Json? _plan;
  String? _error;

  /// The plan for the shown photograph's frame (`available`, `configuration`, `placement`,
  /// `renderMedium`), once the engine has answered for the current edit.
  Json? get plan => _current ? _plan : null;
  String? get error => _current ? _error : null;
  bool get pending => _requestKey != null && !_current;

  /// The plan the Print Frame section reads its choices from: `plan`, or while Border Width is
  /// dragged the one before it, since the width moves the placement and not what is offered.
  Json? get offers => _widthless(_key) == _widthless(_requestKey) ? _plan : null;

  static String? _widthless(String? key) =>
      key == null ? null : jsonEncode((jsonDecode(key) as Json)..remove('margin'));

  /// Whether the chosen frame has a Border Width. It is known from the frame's last plan, so a
  /// width too large to frame can still be drawn back in.
  bool get adjustsMargin {
    final frame = editor.edit['printFrame'] ?? 'none';
    return frame != 'none' &&
        (frame == _marginFrame || (_error != null && (editor.edit['printFrameMargin'] ?? 1) != 1));
  }

  String? _marginFrame;
  bool get _current => _key != null && _key == _requestKey;

  /// The request the shown photograph's frame is planned with, at the finished picture's size, so
  /// the plan's placement is the framed picture's.
  String? get _requestKey {
    final doc = editor.active;
    if (doc == null) return null;
    // The finished picture: cropped, straightened and turned.
    final size = developedSize(doc, {'edit': editor.shownEdit(doc)});
    return jsonEncode(frameRequest(editor.shownEdit(doc), _printLights,
        width: size.width.round(), height: size.height.round()));
  }

  /// Asks the engine for the plan when the edit's frame request changed.
  void follow() {
    final key = _requestKey;
    final engine = editor.engine;
    if (key == null || engine == null || key == _pendingKey || key == _key) return;
    _pendingKey = key;
    engine.call('printFrame', jsonDecode(key) as Json).then((answer) {
      if (_pendingKey != key) return;
      _settle(key, answer.json, null);
    }, onError: (Object e) {
      if (_pendingKey != key) return;
      _settle(key, null, '$e');
    });
  }

  String? _pendingKey;

  void _settle(String key, Json? plan, String? error) {
    _key = key;
    _plan = plan;
    _error = error;
    if (plan?['configuration'] case final Map configuration) {
      _marginFrame = configuration['margin'] == null ? null : configuration['frame'] as String?;
    }
    _pendingKey = null;
    notifyListeners();
    // The framed picture is a different shape: the viewer lays it out again.
    editor.rendered();
  }

  // ── Framing ───────────────────────────────────────────────────────────────────────────────

  /// Whether the shown frame shows only part of the photograph — a film border on a photograph
  /// of another shape — so a drag on the picture moves the part it shows.
  bool get framable {
    final doc = editor.active, plan = this.plan;
    return doc != null && plan?['crop'] != null && plan?['cropFraction'] != null &&
        (plan?['configuration'] as Map?)?['frame'] == doc.edit['printFrame'];
  }

  List<double>? _framingStart;
  ui.Offset _framingDrag = ui.Offset.zero;

  /// A drag on the framed picture begins: the framing it moves from.
  void beginFraming() {
    final framing = (editor.edit['printFrameFraming'] as List?) ?? const [0, 0];
    _framingStart = [for (final v in framing) (v as num).toDouble()];
    _framingDrag = ui.Offset.zero;
  }

  /// The picture dragged by `delta` on the screen, where the framed picture is `shown` wide: the
  /// photograph moves under the aperture with the pointer, as far as its edges.
  void dragFraming(ui.Offset delta, ui.Size shown) {
    final start = _framingStart, plan = this.plan;
    if (start == null || plan == null || !framable || shown.width <= 0) return;
    _framingDrag += delta;
    editor.patch({'printFrameFraming': framingAfterDrag(start, _framingDrag, plan, shown.width)},
        group: 'printFrameFraming');
  }

  /// The drag ends, and the picture develops at full size.
  void endFraming() {
    if (_framingStart == null) return;
    _framingStart = null;
    editor.endEdit();
  }

  /// The shown picture's size: follows the frame actually rendered on screen (so toggling a print
  /// frame never stretches the previous picture before its render lands), falling back to the
  /// planned frame before the first render arrives.
  ui.Size shown(PhotoDocument doc, ui.Size unframed) {
    if (framesPicture(editor.shownEdit(doc)) && _options(doc).isNotEmpty) follow();
    if (doc.shownSize != null) return doc.shownFramedSize ?? doc.shownSize!;
    return framed(unframed);
  }

  /// The shown picture's size: `photo` itself, or with a frame around the finished picture, the
  /// framed picture's.
  ui.Size framed(ui.Size photo) {
    final doc = editor.active;
    if (doc == null || !framesPicture(editor.shownEdit(doc)) || _options(doc).isEmpty) return photo;
    follow();
    final size = (plan?['placement'] as Map?)?['size'] as Map?;
    final configuration = plan?['configuration'] as Map?;
    if (size == null || configuration?['frame'] == 'none') return photo;
    return ui.Size((size['width'] as num).toDouble(), (size['height'] as num).toDouble());
  }
}
