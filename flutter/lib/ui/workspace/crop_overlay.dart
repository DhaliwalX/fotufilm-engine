// A scanned negative's picture area is picked with the same overlay, its four corners each moving
// on their own (model/negatives.dart).
//
// The crop over the whole frame while the Crop tool is open: the frame outside the crop darkened,
// the crop's outline, its corner and edge handles, and the rule of thirds while it moves. Dragging
// a handle resizes the crop, held to its ratio when one is chosen; dragging inside moves it. A drag
// is one step of the history, made when it is let go. Return applies the tool and Escape leaves it
// (app/editor_shortcuts.dart).
import 'dart:convert';

import 'package:flutter/gestures.dart' show kPrimaryMouseButton;
import 'package:flutter/widgets.dart';

import '../../model/crop_geometry.dart';
import '../../model/editor.dart';
import '../kit/focus.dart';
import '../kit/spring.dart';
import '../theme/theme.dart';

/// The crop overlay over `photo`, the frame's rectangle in the viewer, when the frame on show is
/// the tool's uncropped one.
List<Widget> cropOverlays(EditorModel editor, Rect photo) {
  final doc = editor.active;
  final area = editor.negatives.selectingArea;
  if (doc == null || !(editor.crop.showing || area) || !doc.shownUncropped) return const [];
  return [
    Positioned.fromRect(
      rect: photo.inflate(CropOverlay.margin),
      child: CropOverlay(
          key: CropOverlay.surface, editor: editor, photo: photo.size, area: area),
    ),
  ];
}

class CropOverlay extends StatefulWidget {
  const CropOverlay(
      {super.key, required this.editor, required this.photo, this.area = false});
  final EditorModel editor;

  /// Whether the overlay moves a scanned negative's picture area, not the crop.
  final bool area;

  /// The frame's size in the viewer.
  final Size photo;

  /// Room around the frame for the handles on its edges.
  static const margin = 16.0;

  /// The overlay on show, for the driver to find its handles.
  static final surface = GlobalKey<CropOverlayState>();

  @override
  State<CropOverlay> createState() => CropOverlayState();
}

class CropOverlayState extends State<CropOverlay> with SingleTickerProviderStateMixin {
  // A 13 px square, and 10 px around it that still takes the pointer; the edges' handles
  // are 26 by 6.
  static const _corner = 13.0, _edgeLong = 26.0, _edgeShort = 6.0, _reach = 10.0;
  static final _cropSpring = Spring(period: const Duration(milliseconds: 280), bounce: 0.12);

  /// The crop while a drag moves it, before the edit has it.
  List<Offset>? _draft;
  _Drag? _drag;
  CropGrip? _hover;

  // Spring interpolation for programmatic crop jumps (Auto Crop, Aspect Ratio, Reset, Undo).
  late final AnimationController _spring = AnimationController.unbounded(vsync: this, value: 1);
  late List<Offset> _fromPoints = _kept;
  late List<Offset> _toPoints = _kept;
  String? _contextKey;

  @override
  void initState() {
    super.initState();
    _contextKey = _frameContextKey;
  }

  @override
  void didUpdateWidget(CropOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncCropSpring();
  }

  @override
  void dispose() {
    _spring.dispose();
    super.dispose();
  }

  String get _frameContextKey {
    final e = editor.edit;
    return '${editor.active?.handle}|${widget.area}|${e['rotation']}|${e['flip']}';
  }

  static bool _samePoints(List<Offset> a, List<Offset> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if ((a[i].dx - b[i].dx).abs() > 1e-6 || (a[i].dy - b[i].dy).abs() > 1e-6) return false;
    }
    return true;
  }

  List<Offset> _lerpPoints(double t) {
    if (t >= 0.9999 && !_spring.isAnimating) return _toPoints;
    return [
      for (var i = 0; i < 4; i++)
        Offset(
          (_fromPoints[i].dx + (_toPoints[i].dx - _fromPoints[i].dx) * t).clamp(0.0, 1.0),
          (_fromPoints[i].dy + (_toPoints[i].dy - _fromPoints[i].dy) * t).clamp(0.0, 1.0),
        ),
    ];
  }

  void _syncCropSpring() {
    final target = _kept;
    final ctx = _frameContextKey;
    if (_drag != null) return;
    if (ctx != _contextKey) {
      _contextKey = ctx;
      _fromPoints = target;
      _toPoints = target;
      _spring.value = 1;
      return;
    }
    if (_samePoints(_toPoints, target)) return;
    final still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (still) {
      _fromPoints = target;
      _toPoints = target;
      _spring.value = 1;
      return;
    }
    _fromPoints = _lerpPoints(_spring.value);
    _toPoints = target;
    _spring
      ..value = 0
      ..springTo(1, spring: _cropSpring, within: 0.0005);
  }

  EditorModel get editor => widget.editor;

  // What the overlay moves: the crop, or a negative's picture area, four free corners.
  List<Offset> get _kept =>
      widget.area ? editor.negatives.areaPoints : editor.crop.points;
  String get _shape => widget.area ? 'corners' : editor.crop.shape;
  bool get _locked => !widget.area && editor.crop.ratio != 'free';
  void _set(List<Offset> next) =>
      widget.area ? editor.negatives.setArea(next) : editor.crop.setCrop(next);

  /// What the crop is drawn on: a drag on another photograph or geometry is let go.
  String get _key {
    final e = editor.edit;
    return jsonEncode([
      editor.active?.handle, e['crop'], e['cropShape'], e['ratio'], e['rotation'], e['flip'],
      e['straighten'], e['perspectiveV'], e['perspectiveH'],
      if (widget.area) (e['negative'] as Map?)?['area'],
    ]);
  }

  List<Offset> get _points => _draft ?? _lerpPoints(_spring.value);

  Offset _toView(Offset p) => Offset(CropOverlay.margin + p.dx * widget.photo.width,
      CropOverlay.margin + p.dy * widget.photo.height);

  Offset _toCrop(Offset local) => Offset((local.dx - CropOverlay.margin) / widget.photo.width,
      (local.dy - CropOverlay.margin) / widget.photo.height);

  /// The handles' centres in the overlay, corners first, then the rectangle's edges.
  List<(CropGrip, Offset)> _handles(List<Offset> p) => [
        for (var i = 0; i < 4; i++) (CropGrip.values[i], _toView(p[i])),
        if (_shape == 'rectangle') ...[
          (CropGrip.top, _toView(Offset.lerp(p[0], p[1], .5)!)),
          (CropGrip.right, _toView(Offset.lerp(p[1], p[2], .5)!)),
          (CropGrip.bottom, _toView(Offset.lerp(p[3], p[2], .5)!)),
          (CropGrip.left, _toView(Offset.lerp(p[0], p[3], .5)!)),
        ],
      ];

  static Size _handleSize(CropGrip grip) => switch (grip) {
        CropGrip.top || CropGrip.bottom => const Size(_edgeLong, _edgeShort),
        CropGrip.left || CropGrip.right => const Size(_edgeShort, _edgeLong),
        _ => const Size(_corner, _corner),
      };

  /// What is under `local`: the nearest handle within reach, else the inside of the crop.
  CropGrip? _gripAt(Offset local) {
    final p = _points;
    CropGrip? best;
    var nearest = double.infinity;
    for (final (grip, centre) in _handles(p)) {
      final size = _handleSize(grip);
      final d = local - centre;
      if (d.dx.abs() > size.width / 2 + _reach || d.dy.abs() > size.height / 2 + _reach) continue;
      if (d.distance < nearest) (best, nearest) = (grip, d.distance);
    }
    if (best != null) return best;
    final path = Path()..addPolygon([for (final v in p) _toView(v)], true);
    return path.contains(local) ? CropGrip.move : null;
  }

  /// The handles' centres in the window, for the driver.
  List<Offset> handlesInWindow() {
    final box = context.findRenderObject() as RenderBox;
    return [for (final (_, centre) in _handles(_points)) box.localToGlobal(centre)];
  }

  void _down(PointerDownEvent event) {
    if (event.buttons != kPrimaryMouseButton || _drag != null) return;
    final grip = _gripAt(event.localPosition);
    if (grip == null) return;
    final points = _kept;
    _fromPoints = points;
    _toPoints = points;
    _spring.value = 1;
    _drag = _Drag(grip, event.pointer, _key, _toCrop(event.localPosition), points);
    setState(() => _draft = points);
  }

  void _move(PointerMoveEvent event) {
    final drag = _drag;
    if (drag == null || drag.pointer != event.pointer) return;
    if (drag.key != _key) return _cancel();
    final point = _toCrop(event.localPosition);
    final next = drag.grip == CropGrip.move
        ? moveCrop(drag.points, point.dx - drag.start.dx, point.dy - drag.start.dy)
        : resizeCrop(drag.points, drag.grip, point,
            shape: _shape,
            locked: _locked,
            minimum: Size((44 / widget.photo.width).clamp(0, .25),
                (44 / widget.photo.height).clamp(0, .25)));
    drag.latest = next;
    setState(() => _draft = next);
  }

  void _up(PointerUpEvent event) {
    final drag = _drag;
    if (drag == null || drag.pointer != event.pointer) return;
    _drag = null;
    final latest = drag.latest;
    if (latest != null && drag.key == _key) {
      _fromPoints = latest;
      _toPoints = latest;
      _spring.value = 1;
    }
    setState(() => _draft = null);
    if (latest != null && drag.key == _key) _set(latest);
  }

  void _cancel([PointerCancelEvent? _]) => setState(() {
        _drag = null;
        _draft = null;
      });

  /// An arrow key on a handle: half a percent of the frame, five with Shift, each one step of
  /// the history.
  void _nudge(CropGrip grip, Offset direction, bool shift) {
    final delta = direction * (shift ? .05 : .005);
    final points = _kept;
    final at = {for (final (g, centre) in _handles(points)) g: _toCrop(centre)};
    _set(grip == CropGrip.move
        ? moveCrop(points, delta.dx, delta.dy)
        : resizeCrop(points, grip, at[grip]! + delta,
            shape: _shape,
            locked: _locked,
            minimum: Size((44 / widget.photo.width).clamp(0, .25),
                (44 / widget.photo.height).clamp(0, .25))));
  }

  String _gripName(CropGrip grip) {
    final what = widget.area ? 'picture area' : 'crop';
    return switch (grip) {
      CropGrip.move => 'Move $what',
      CropGrip.top || CropGrip.right || CropGrip.bottom || CropGrip.left =>
        '${grip.name[0].toUpperCase()}${grip.name.substring(1)} $what edge',
      _ => '${const ['Top left', 'Top right', 'Bottom right', 'Bottom left'][grip.index]} $what corner',
    };
  }

  /// The keyboard's stops on the crop, which the pointer passes through: the crop, then its
  /// corners clockwise from the top left, then its edges.
  List<Widget> _keyTargets(List<Offset> points) {
    final quad = [for (final p in points) _toView(p)];
    final xs = quad.map((p) => p.dx), ys = quad.map((p) => p.dy);
    final bounds = Rect.fromLTRB(xs.reduce((a, b) => a < b ? a : b), ys.reduce((a, b) => a < b ? a : b),
        xs.reduce((a, b) => a > b ? a : b), ys.reduce((a, b) => a > b ? a : b));
    Widget stop(CropGrip grip, Rect rect) => Positioned.fromRect(
          rect: rect,
          child: KeyTarget(
            label: _gripName(grip),
            onNudge: (direction, shift) => _nudge(grip, direction, shift),
            radius: grip == CropGrip.move ? 0 : 2,
            child: const SizedBox.expand(),
          ),
        );
    return [
      stop(CropGrip.move, bounds),
      for (final (grip, centre) in _handles(points))
        stop(grip, Rect.fromCenter(
            center: centre, width: _handleSize(grip).width, height: _handleSize(grip).height)),
    ];
  }

  MouseCursor get _cursor => switch (_drag?.grip ?? _hover) {
        CropGrip.top || CropGrip.bottom => SystemMouseCursors.resizeUpDown,
        CropGrip.left || CropGrip.right => SystemMouseCursors.resizeLeftRight,
        CropGrip.move => SystemMouseCursors.move,
        null => MouseCursor.defer,
        _ => SystemMouseCursors.precise,
      };

  @override
  Widget build(BuildContext context) {
    _syncCropSpring();
    final palette = Palette.of(context);
    return MouseRegion(
      cursor: _cursor,
      onHover: (e) {
        final grip = _gripAt(e.localPosition);
        if (grip != _hover) setState(() => _hover = grip);
      },
      onExit: (_) => setState(() => _hover = null),
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _down,
        onPointerMove: _move,
        onPointerUp: _up,
        onPointerCancel: _cancel,
        child: AnimatedBuilder(
          animation: _spring,
          builder: (context, _) {
            final points = _points;
            return TweenAnimationBuilder<double>(
              // The thirds show while the crop moves.
              tween: Tween(end: _drag != null ? 1 : 0),
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : const Duration(milliseconds: 160),
              builder: (context, thirds, _) => Stack(fit: StackFit.expand, children: [
                CustomPaint(
                  size: Size.infinite,
                  painter: _CropPainter(
                    frame: Rect.fromLTWH(CropOverlay.margin, CropOverlay.margin, widget.photo.width,
                        widget.photo.height),
                    quad: [for (final p in points) _toView(p)],
                    handles: [
                      for (final (grip, centre) in _handles(points))
                        Rect.fromCenter(
                            center: centre,
                            width: _handleSize(grip).width,
                            height: _handleSize(grip).height),
                    ],
                    rectangle: _shape == 'rectangle',
                    thirds: thirds,
                    accent: palette.accent,
                  ),
                ),
                ..._keyTargets(points),
              ]),
            );
          },
        ),
      ),
    );
  }
}

class _Drag {
  _Drag(this.grip, this.pointer, this.key, this.start, this.points);
  final CropGrip grip;
  final int pointer;
  final String key;
  final Offset start;
  final List<Offset> points;
  List<Offset>? latest;
}

class _CropPainter extends CustomPainter {
  _CropPainter({
    required this.frame,
    required this.quad,
    required this.handles,
    required this.rectangle,
    required this.thirds,
    required this.accent,
  });

  final Rect frame;
  final List<Offset> quad;
  final List<Rect> handles;
  final bool rectangle;
  final double thirds;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final outline = Path()..addPolygon(quad, true);
    canvas.drawPath(
      Path()
        ..fillType = PathFillType.evenOdd
        ..addRect(frame)
        ..addPath(outline, Offset.zero),
      Paint()..color = const Color(0x88000000),
    );
    if (rectangle && thirds > 0) {
      final lines = Paint()
        ..color = const Color(0xFFFFFFFF).withValues(alpha: .6 * thirds)
        ..strokeWidth = .75;
      final (a, b) = (quad[0], quad[2]);
      for (final t in const [1 / 3, 2 / 3]) {
        final x = a.dx + t * (b.dx - a.dx), y = a.dy + t * (b.dy - a.dy);
        canvas.drawLine(Offset(x, a.dy), Offset(x, b.dy), lines);
        canvas.drawLine(Offset(a.dx, y), Offset(b.dx, y), lines);
      }
    }
    canvas.drawPath(
      outline,
      Paint()
        ..color = const Color(0xFFFFFFFF)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
    final shadow = Paint()
      ..color = const Color(0x88000000)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2);
    final fill = Paint()..color = accent;
    final border = Paint()
      ..color = const Color(0xFFFFFFFF)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    for (final h in handles) {
      final box = RRect.fromRectAndRadius(h, const Radius.circular(2));
      canvas.drawRRect(box.shift(const Offset(0, 1)), shadow);
      canvas.drawRRect(box, fill);
      canvas.drawRRect(box.deflate(1), border);
    }
  }

  @override
  bool shouldRepaint(_CropPainter old) =>
      old.frame != frame ||
      old.thirds != thirds ||
      old.accent != accent ||
      old.rectangle != rectangle ||
      !_same(old.quad, quad);

  static bool _same(List<Offset> a, List<Offset> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
