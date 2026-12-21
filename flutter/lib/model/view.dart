// Where the photograph sits in the viewer: fitted or magnified, and panned.
// Zoom values (`zoom`, `displayZoom`, `steps`) are in physical pixels per photo pixel so `1.0`
// ("100%") is always true 1:1 physical pixels on 1×, 2×, and 3× displays, while `scale(photo)`
// returns logical points per photo pixel for Flutter layout. Both `photoRect` and `visibleRegion`
// snap to exact physical device pixels (`1 / devicePixelRatio`) so Metal drawables composite 1:1.
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart' show ChangeNotifier;

/// Told of the view moving, apart from the editor's own changes: a pinch moves the photograph on
/// every refresh of the screen, and only what draws the view follows it.
class ViewMoves extends ChangeNotifier {
  void moved() => notifyListeners();
}

/// Moves the view smoothly to where a command puts it (the canvas on show, PhotoCanvas).
abstract interface class ViewGlide {
  /// Glides to `end`, or answers false where it cannot and the view is to be there at once.
  bool to(ViewState end);

  /// Where the glide under way is going; null at rest.
  ViewState? get end;

  /// Leaves the view where it is: a hand took hold of it.
  void stop();
}

class ViewState {
  /// How far the fitted photograph stays from the viewer's edges.
  static const fitInset = 16.0;

  /// The viewer's size in logical pixels and the screen's pixel ratio.
  Size viewer = Size.zero;
  double devicePixelRatio = 2;

  /// Physical magnification against the photograph's own pixels (`1.0` = 1:1 physical screen
  /// pixels); null fits the photograph to the viewer.
  double? zoom;

  /// Where a magnified photograph's centre is, against the viewer's centre (logical pixels).
  Offset pan = Offset.zero;

  static const steps = [0.0625, 0.125, 0.25, 0.5, 0.75, 1.0, 1.5, 2.0, 3.0, 4.0, 8.0];
  static const maxZoom = 8.0;

  double get _dpr => devicePixelRatio > 0 ? devicePixelRatio : 1.0;

  double fitScale(Size photo) {
    if (viewer.isEmpty || photo.isEmpty) return 1 / _dpr;
    const inset = fitInset;
    return math
        .min((viewer.width - inset * 2) / photo.width, (viewer.height - inset * 2) / photo.height)
        .clamp(0.01, 64.0);
  }

  /// Physical zoom ratio (`physicalScreenPx / photoPx`) when fitted.
  double fitZoom(Size photo) => fitScale(photo) * _dpr;

  /// Logical points per photograph pixel.
  double scale(Size photo) {
    final z = zoom;
    return z != null ? z / _dpr : fitScale(photo);
  }

  /// Physical magnification ratio (`1.0` = 100%, 1:1 physical screen pixels per photo pixel).
  double displayZoom(Size photo) => zoom ?? fitZoom(photo);

  /// Exact integer physical pixel size `(wPx, hPx)` for `photo` at `atScale`, matching
  /// `SceneGeometry.sizes` outward rounding when downscaling so the rendered Metal drawable
  /// matches the displayed layer 1:1 (`±0 px`).
  (int, int) pixelSize(Size photo, {double? atScale}) {
    if (photo.width <= 0 || photo.height <= 0) return (1, 1);
    final s = atScale ?? scale(photo);
    final dpr = _dpr;
    final rawW = photo.width * s * dpr;
    final rawH = photo.height * s * dpr;
    final longRaw = math.max(rawW, rawH);
    final longPhoto = math.max(photo.width, photo.height);
    if (longRaw < longPhoto - 0.5) {
      final limit = math.max(1, longRaw.round());
      final r = limit / longPhoto;
      return (
        math.max(1, (photo.width * r - 1e-6).ceil()),
        math.max(1, (photo.height * r - 1e-6).ceil()),
      );
    }
    return (math.max(1, rawW.round()), math.max(1, rawH.round()));
  }

  /// The photograph's rectangle in the viewer, snapped to exact physical device pixels.
  Rect photoRect(Size photo) {
    final dpr = _dpr;
    final (wPx, hPx) = pixelSize(photo);
    final leftPx = ((viewer.width * dpr - wPx) / 2 + pan.dx * dpr).round();
    final topPx = ((viewer.height * dpr - hPx) / 2 + pan.dy * dpr).round();
    return Rect.fromLTWH(leftPx / dpr, topPx / dpr, wPx / dpr, hPx / dpr);
  }

  /// Keeps a magnified photograph from leaving the viewer.
  void clampPan(Size photo) {
    if (zoom == null) {
      pan = Offset.zero;
      return;
    }
    final s = scale(photo);
    final dx = math.max(0.0, (photo.width * s - viewer.width) / 2 + 40);
    final dy = math.max(0.0, (photo.height * s - viewer.height) / 2 + 40);
    pan = Offset(pan.dx.clamp(-dx, dx), pan.dy.clamp(-dy, dy));
  }

  ViewState copy() => ViewState()
    ..viewer = viewer
    ..devicePixelRatio = devicePixelRatio
    ..zoom = zoom
    ..pan = pan;

  /// Zooms to physical magnification `next`, keeping the point at `focal` (viewer coordinates)
  /// still.
  void zoomAround(Size photo, double next, Offset focal) {
    final current = displayZoom(photo);
    final fit = fitZoom(photo);
    next = next.clamp(math.min(fit, steps.first), maxZoom);
    final centre = viewer.center(Offset.zero);
    pan = (focal - centre) - ((focal - centre) - pan) * (next / current);
    zoom = (!viewer.isEmpty && (next - fit).abs() < 1e-3) ? null : next;
    clampPan(photo);
  }

  /// Whether the photograph is magnified past the viewer, so a detail layer pays.
  bool magnified(Size photo) {
    final rect = photoRect(photo);
    return zoom != null && (rect.width > viewer.width || rect.height > viewer.height);
  }

  /// The visible part of the photograph, snapped to exact physical pixels relative to `photoRect`.
  Rect visibleRegion(Size photo) {
    final rect = photoRect(photo);
    final visible = rect.intersect(Offset.zero & viewer);
    if (visible.isEmpty) return Rect.zero;
    final dpr = _dpr;
    final raw = visible.shift(-rect.topLeft);
    final maxW = (rect.width * dpr).round();
    final maxH = (rect.height * dpr).round();
    final x0 = (raw.left * dpr).floor().clamp(0, maxW);
    final y0 = (raw.top * dpr).floor().clamp(0, maxH);
    final x1 = (raw.right * dpr).ceil().clamp(x0, maxW);
    final y1 = (raw.bottom * dpr).ceil().clamp(y0, maxH);
    return Rect.fromLTRB(x0 / dpr, y0 / dpr, x1 / dpr, y1 / dpr);
  }
}
