// The crop tool's state and actions. While it is open the viewer shows the whole oriented frame,
// developed with `cropMode` and the crop left out, with the crop drawn over it; Done shows the
// cropped photograph again.
import 'dart:async';
import 'dart:ui';

import 'crop_geometry.dart';
import 'edit.dart';
import 'editor.dart';
import 'lens.dart';

class CropTool {
  CropTool(this.editor) {
    editor.renderOptionSources.add(_options);
    editor.addListener(_follow);
  }

  final EditorModel editor;

  /// The aspect picker's choices.
  static const aspects = ['free', 'original', '1:1', '4:5', '3:2', '16:9'];

  /// Coalescing delay for rapid discrete Rotate / Flip taps so bursts share a single engine
  /// develop while the canvas animates at 120 fps immediately.
  static const orientationRenderDelay = Duration(milliseconds: 180);

  /// Whether the tool is open, so the viewer shows the uncropped frame (`cropMode`): the crop
  /// panel, with the inspector showing it.
  bool get showing => editor.panel == Panel.crop && editor.inspectorOpen;

  Json get _edit => editor.edit;
  List<Offset> get points => cropPoints(_edit['crop']);
  String get shape => _edit['cropShape'] as String? ?? 'rectangle';
  String get ratio => _edit['ratio'] as String? ?? 'free';

  /// The aspect picker's choices, with a ratio an older editor saved.
  List<String> get ratioChoices => aspects.contains(ratio) ? aspects : [...aspects, ratio];

  /// Monotonically incremented on every direct Rotate / Flip action so [PhotoCanvas] springs
  /// in the exact screen-space direction clicked (even during rapid bursts).
  int moveSequence = 0;
  FrameMove? lastMove;
  int? lastMoveHandle;

  /// True while [autoCrop] is querying the engine for a frame boundary / border crop.
  bool autoCropping = false;

  /// Brief non-intrusive feedback message when Auto Crop finds no border to trim.
  String? autoCropNote;
  Timer? _noteTimer;
  int _autoCropGen = 0;
  int? _lastDocHandle;

  /// The frame the crop is drawn on: the photograph as rotated, in its own pixels.
  Size get frame {
    final doc = editor.active;
    return doc == null ? Size.zero : orientedSize(doc.width, doc.height, _edit);
  }

  /// The cropped photograph's size in pixels, as the inspector reports it.
  Size get cropSize {
    final size = outputSize(points, frame);
    return Size(size.width.roundToDouble().clamp(1, double.infinity),
        size.height.roundToDouble().clamp(1, double.infinity));
  }

  /// The develops of the shown picture while the tool is open: the whole frame, cropless, so
  /// moving the crop never develops it again.
  Json _options(PhotoDocument doc) => !showing
      ? const <String, dynamic>{}
      : {
          'cropMode': true,
          'edit': copyEdit(doc.edit)
            ..['crop'] = fullCrop()
            ..['ratio'] = 'free',
        };

  /// Opening the tool fits the frame: it is cropped at the size it fits.
  bool _wasShowing = false;
  void _follow() {
    final handle = editor.active?.handle;
    if (handle != _lastDocHandle) {
      _lastDocHandle = handle;
      _autoCropGen++;
      autoCropping = false;
      _clearNote();
    }
    if (showing == _wasShowing) return;
    _wasShowing = showing;
    if (showing && editor.view.zoom != null) editor.setZoom(null);
    if (!showing) _clearNote();
  }

  void _clearNote() {
    _noteTimer?.cancel();
    _noteTimer = null;
    autoCropNote = null;
  }

  void _showNote(String message) {
    _noteTimer?.cancel();
    autoCropNote = message;
    _noteTimer = Timer(const Duration(milliseconds: 2600), () {
      _noteTimer = null;
      if (autoCropNote == message) {
        autoCropNote = null;
        editor.notify();
      }
    });
    editor.notify();
  }

  // ── Actions ───────────────────────────────────────────────────────────────────────────────

  void toggle() {
    if (editor.active != null) editor.toggleTool(Panel.crop);
  }

  /// Leaves the tool for the stage it was opened from, as Done and Esc do.
  void leave() {
    if (editor.panel == Panel.crop) editor.leaveTool();
  }

  /// Done: the edit so far is one step, and the cropped photograph shows.
  void done() {
    editor.endEdit();
    leave();
  }

  /// Moves the picture as shown on screen: quarter-turn left/right or horizontal/vertical flip.
  /// Updates the edit immediately, emits a signed spring impulse for 120 fps canvas motion, and
  /// coalesces rapid clicks into a single engine develop.
  void move(FrameMove direction) {
    final doc = editor.active;
    if (doc == null) return;
    _clearNote();
    final next = movedEdit(_edit, direction);
    moveSequence++;
    lastMove = direction;
    lastMoveHandle = doc.handle;
    final changes = <String, dynamic>{
      'rotation': next['rotation'],
      'flip': next['flip'],
      'ratio': next['ratio'],
      'crop': next['crop'],
      if (next.containsKey('negative')) 'negative': next['negative'],
    };
    editor.change(changes, renderDelay: orientationRenderDelay);
  }

  /// A quarter turn left (90° counter-clockwise as shown on screen).
  void rotateLeft() => move(FrameMove.left);

  /// A quarter turn right (90° clockwise as shown on screen).
  void rotateRight() => move(FrameMove.right);

  /// Mirrors the photograph horizontally (left ↔ right as shown on screen).
  void flipHorizontal() => move(FrameMove.mirror);

  /// Mirrors the photograph vertically (top ↔ bottom as shown on screen).
  void flipVertical() => move(FrameMove.upsideDown);

  /// Alias for [flipHorizontal].
  void flip() => flipHorizontal();

  /// Maps raw-image `(straighten, perspectiveV, perspectiveH)` into the oriented frame of `edit`.
  static (double, double, double) _orientScenePerspective(
      double straighten, double v, double h, Json edit) {
    final rot = (((edit['rotation'] as num?) ?? 0).toInt() % 4 + 4) % 4;
    var (rv, rh) = switch (rot) {
      1 => (-h, v),
      2 => (-v, -h),
      3 => (h, -v),
      _ => (v, h),
    };
    var rs = straighten;
    if (edit['flip'] == true) {
      rs = -rs;
      rh = -rh;
    }
    return (rs, rv, rh);
  }

  /// Detects film-holder / rebate boundaries (for scanned negatives) or uniform scan / matte /
  /// letterbox borders (for standard photographs) and applies the detected crop as one undo step.
  Future<void> autoCrop() async {
    final doc = editor.active;
    final engine = editor.engine;
    if (doc == null || engine == null || autoCropping) return;
    final gen = ++_autoCropGen;
    final handle = doc.handle;
    _lastDocHandle = handle;
    final neg = editor.negatives.negative;
    autoCropping = true;
    _clearNote();
    editor.notify();
    try {
      Json? result;
      try {
        final answer = await engine.call('autoCrop', {
          'handle': handle,
          if (neg?['lightFrame'] != null) 'lightFrame': neg!['lightFrame'],
          if (neg?['scanEncoding'] != null) 'scanEncoding': neg!['scanEncoding'],
          // The crop is laid on the corrected scan.
          if (neg != null && (editor.edit['lens'] as Map?)?['enabled'] == true)
            'lens': {...defaultLens, ...editor.edit['lens'] as Map},
        });
        result = answer.json;
      } catch (_) {
        // Fallback for hosts without `autoCrop` (e.g. legacy negative-only builds).
        if (neg != null) {
          final answer = await engine.call('negativeFrameBoundary', {
            'handle': handle,
            if (neg['lightFrame'] != null) 'lightFrame': neg['lightFrame'],
            if (neg['scanEncoding'] != null) 'scanEncoding': neg['scanEncoding'],
          });
          final raw = answer.json;
          final already = raw['alreadyCropped'] == true;
          final angle = (raw['angleDegrees'] as num?)?.toDouble() ?? 0;
          final quad = raw['pictureQuad'];
          final bounds = raw['pictureBounds'] as List?;
          final straight = angle.abs() < 0.25 && bounds != null && bounds.length == 4;
          result = {
            'detected': !already,
            'alreadyCropped': already,
            'cropShape': straight ? 'rectangle' : 'corners',
            'crop': straight
                ? [
                    [bounds[0], bounds[1]],
                    [bounds[2], bounds[1]],
                    [bounds[2], bounds[3]],
                    [bounds[0], bounds[3]],
                  ]
                : quad,
          };
        } else {
          rethrow;
        }
      }
      if (gen != _autoCropGen || editor.active?.handle != handle) return;
      final detected = result['detected'] == true;
      final rawQuad = cropPoints(result['crop']);
      final oriented = orientRawQuad(rawQuad, _edit);
      final rawStraighten = (result['straighten'] as num?)?.toDouble() ?? 0;
      final rawPerspV = (result['perspectiveV'] as num?)?.toDouble() ?? 0;
      final rawPerspH = (result['perspectiveH'] as num?)?.toDouble() ?? 0;
      final (straighten, perspV, perspH) =
          _orientScenePerspective(rawStraighten, rawPerspV, rawPerspH, _edit);
      final hasPerspective =
          straighten.abs() >= 0.1 || perspV.abs() >= 0.5 || perspH.abs() >= 0.5;
      final hasCrop = validCrop(oriented) && !isFullCrop(oriented);
      if (!detected || (!hasCrop && !hasPerspective)) {
        _showNote('Frame is already cropped and level');
        return;
      }
      final nextShape = result['cropShape'] == 'corners' ? 'corners' : 'rectangle';
      editor.change({
        'cropShape': hasCrop ? nextShape : 'rectangle',
        'ratio': 'free',
        'crop': hasCrop ? cropJson(oriented) : fullCrop(),
        'straighten': plainNumber(straighten),
        'perspectiveV': plainNumber(perspV),
        'perspectiveH': plainNumber(perspH),
      });
    } catch (_) {
      if (gen == _autoCropGen && editor.active?.handle == handle) {
        _showNote('Could not detect a border to crop');
      }
    } finally {
      if (gen == _autoCropGen) {
        autoCropping = false;
        editor.notify();
      }
    }
  }

  /// Four-Corner Crop: each corner moves on its own, to correct a keystoned frame.
  void fourCorners() {
    _clearNote();
    editor.change({'cropShape': 'corners', 'ratio': 'free'});
  }

  /// An aspect: the largest centred rectangle of it, turned to the frame.
  void setRatio(String next) {
    _clearNote();
    final frame = this.frame;
    editor.change({
      'ratio': next,
      'cropShape': 'rectangle',
      'crop': cropJson(cropForRatio(orientedRatio(next, frame.width, frame.height),
          frame.width, frame.height)),
    });
  }

  /// Straighten and perspective, one step a drag.
  void setGeometry(String key, double value) {
    _clearNote();
    editor.patch({key: plainNumber(value)}, group: 'geometry-$key');
  }

  /// The crop the overlay was let go at, as one step.
  void setCrop(List<Offset> next) {
    _clearNote();
    editor.change({'crop': cropJson(next)});
  }

  /// Reset Crop: the whole frame, upright, unturned and unflipped.
  void reset() {
    _clearNote();
    editor.change({
      // A picked picture area turns back with the frame.
      'negative': ?areaThrough(_edit, (area) {
        final flipped = _edit['flip'] == true;
        for (var turn = ((_edit['rotation'] as num?) ?? 0).toInt() % 4; turn % 4 != 0; turn++) {
          area = rotatedCrop(area, mirrored: flipped);
        }
        return flipped ? flippedCrop(area) : area;
      }),
      'rotation': 0,
      'flip': false,
      'crop': fullCrop(),
      'cropShape': 'rectangle',
      'ratio': 'free',
      'straighten': 0,
      'perspectiveV': 0,
      'perspectiveH': 0,
    });
  }
}

/// A scanned negative's reading with its picked picture area carried through a move of the
/// frame, which its corners turn with as a four-corner crop's do. Null without one.
Json? areaThrough(Json edit, List<Offset> Function(List<Offset> area) move) {
  final negative = edit['negative'] as Json?;
  final area = negative?['area'];
  if (negative == null || area == null) return null;
  return {...negative, 'area': cropJson(move(cropPoints(area)))};
}

/// What a quarter turn of `edit`'s stored `rotation` changes: a turn left of a frame that is not
/// flipped, and right of one that is, since the frame is turned before it is flipped.
Json turnedLeft(Json edit) {
  final mirrored = edit['flip'] == true;
  return {
    'rotation': (((edit['rotation'] as num?) ?? 0).toInt() + 1) % 4,
    'ratio': 'free',
    'crop': (edit['cropShape'] as String? ?? 'rectangle') == 'corners'
        ? cropJson(rotatedCrop(cropPoints(edit['crop']), mirrored: mirrored))
        : fullCrop(),
    'negative': ?areaThrough(edit, (area) => rotatedCrop(area, mirrored: mirrored)),
  };
}

/// What a horizontal flip changes of `edit`: the picture as shown, left for right.
Json flipped(Json edit) {
  final pts = cropPoints(edit['crop']);
  return {
    'flip': edit['flip'] != true,
    if (!isFullCrop(pts)) 'crop': cropJson(flippedCrop(pts)),
    'negative': ?areaThrough(edit, flippedCrop),
  };
}

/// What a vertical flip changes of `edit`: the picture as shown, top for bottom.
Json flippedVertical(Json edit) {
  final pts = cropPoints(edit['crop']);
  return {
    'rotation': (((edit['rotation'] as num?) ?? 0).toInt() + 2) % 4,
    'flip': edit['flip'] != true,
    if (!isFullCrop(pts)) 'crop': cropJson(flippedVerticalCrop(pts)),
    'negative': ?areaThrough(edit, flippedVerticalCrop),
  };
}

/// A move of the picture as it is shown, whichever way its edit has it turned and flipped.
enum FrameMove { left, right, mirror, upsideDown }

/// `edit` with the picture moved as it shows: a quarter turn left or right, left for right
/// (`mirror`), or top for bottom (`upsideDown`).
Json movedEdit(Json edit, FrameMove move) {
  var next = Map<String, dynamic>.of(edit);
  void turn(int times) {
    for (var i = 0; i < times; i++) {
      next = {...next, ...turnedLeft(next)};
    }
  }

  final mirrored = edit['flip'] == true;
  switch (move) {
    case FrameMove.left:
      turn(mirrored ? 3 : 1);
    case FrameMove.right:
      turn(mirrored ? 1 : 3);
    case FrameMove.mirror:
      next = {...next, ...flipped(next)};
    case FrameMove.upsideDown:
      next = {...next, ...flippedVertical(next)};
  }
  return next;
}
