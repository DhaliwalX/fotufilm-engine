// Interactive metering region overlay (Print › Output › Meter Region): lets the user draw,
// drag, or resize a normalized [0..1] metering box over the framed photograph for Vogel
// Stage 1 PrintMeterGrid (Digital Reference, RA-4 paper, or cinema release print).
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../theme/theme.dart';

enum _DragMode { none, draw, move, tl, tr, br, bl, top, bottom, left, right }

class MeterRegionOverlay extends StatefulWidget {
  const MeterRegionOverlay({super.key, required this.editor});
  final EditorModel editor;

  @override
  State<MeterRegionOverlay> createState() => _MeterRegionOverlayState();
}

class _MeterRegionOverlayState extends State<MeterRegionOverlay> {
  static const double _minUnit = 0.02;
  static const double _handleHit = 16.0;
  static const double _edgeHit = 10.0;

  _DragMode _mode = _DragMode.none;
  _DragMode _hover = _DragMode.none;
  Offset? _startLocal;
  Rect? _startUnit;
  Rect? _liveUnit;

  EditorModel get editor => widget.editor;

  Rect? get _activeUnit => _liveUnit ?? editor.printTiming.meterRegion;

  Rect _toPx(Rect unit, Size size) => Rect.fromLTWH(
        unit.left * size.width,
        unit.top * size.height,
        unit.width * size.width,
        unit.height * size.height,
      );

  _DragMode _hitTest(Offset local, Size size) {
    final unit = _activeUnit;
    if (unit == null) return _DragMode.draw;
    final r = _toPx(unit, size);
    bool near(Offset p) => (local - p).distance <= _handleHit;
    if (near(r.topLeft)) return _DragMode.tl;
    if (near(r.topRight)) return _DragMode.tr;
    if (near(r.bottomRight)) return _DragMode.br;
    if (near(r.bottomLeft)) return _DragMode.bl;

    final inX = local.dx >= r.left - _edgeHit && local.dx <= r.right + _edgeHit;
    final inY = local.dy >= r.top - _edgeHit && local.dy <= r.bottom + _edgeHit;
    if (inX && (local.dy - r.top).abs() <= _edgeHit) return _DragMode.top;
    if (inX && (local.dy - r.bottom).abs() <= _edgeHit) return _DragMode.bottom;
    if (inY && (local.dx - r.left).abs() <= _edgeHit) return _DragMode.left;
    if (inY && (local.dx - r.right).abs() <= _edgeHit) return _DragMode.right;
    if (r.contains(local)) return _DragMode.move;
    return _DragMode.draw;
  }

  MouseCursor _cursorFor(_DragMode mode) => switch (mode) {
        _DragMode.tl || _DragMode.br => SystemMouseCursors.resizeUpLeftDownRight,
        _DragMode.tr || _DragMode.bl => SystemMouseCursors.resizeUpRightDownLeft,
        _DragMode.top || _DragMode.bottom => SystemMouseCursors.resizeUpDown,
        _DragMode.left || _DragMode.right => SystemMouseCursors.resizeLeftRight,
        _DragMode.move => SystemMouseCursors.move,
        _DragMode.draw || _DragMode.none => SystemMouseCursors.precise,
      };

  void _onPanStart(DragStartDetails details, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final local = details.localPosition;
    final mode = _hitTest(local, size);
    setState(() {
      _mode = mode;
      _startLocal = local;
      _startUnit = _activeUnit;
    });
  }

  void _onPanUpdate(DragUpdateDetails details, Size size) {
    if (size.width <= 0 || size.height <= 0 || _mode == _DragMode.none || _startLocal == null) {
      return;
    }
    final cur = details.localPosition;
    final dx = (cur.dx - _startLocal!.dx) / size.width;
    final dy = (cur.dy - _startLocal!.dy) / size.height;

    Rect? next;
    if (_mode == _DragMode.draw) {
      final x0 = (_startLocal!.dx / size.width).clamp(0.0, 1.0);
      final y0 = (_startLocal!.dy / size.height).clamp(0.0, 1.0);
      final x1 = (cur.dx / size.width).clamp(0.0, 1.0);
      final y1 = (cur.dy / size.height).clamp(0.0, 1.0);
      final l = math.min(x0, x1);
      final t = math.min(y0, y1);
      final r = math.max(x0, x1);
      final b = math.max(y0, y1);
      if (r - l >= _minUnit && b - t >= _minUnit) {
        next = Rect.fromLTRB(l, t, r, b);
      }
    } else if (_startUnit != null) {
      final s = _startUnit!;
      switch (_mode) {
        case _DragMode.move:
          final l = (s.left + dx).clamp(0.0, 1.0 - s.width);
          final t = (s.top + dy).clamp(0.0, 1.0 - s.height);
          next = Rect.fromLTWH(l, t, s.width, s.height);
        case _DragMode.tl:
          final l = (s.left + dx).clamp(0.0, s.right - _minUnit);
          final t = (s.top + dy).clamp(0.0, s.bottom - _minUnit);
          next = Rect.fromLTRB(l, t, s.right, s.bottom);
        case _DragMode.tr:
          final r = (s.right + dx).clamp(s.left + _minUnit, 1.0);
          final t = (s.top + dy).clamp(0.0, s.bottom - _minUnit);
          next = Rect.fromLTRB(s.left, t, r, s.bottom);
        case _DragMode.br:
          final r = (s.right + dx).clamp(s.left + _minUnit, 1.0);
          final b = (s.bottom + dy).clamp(s.top + _minUnit, 1.0);
          next = Rect.fromLTRB(s.left, s.top, r, b);
        case _DragMode.bl:
          final l = (s.left + dx).clamp(0.0, s.right - _minUnit);
          final b = (s.bottom + dy).clamp(s.top + _minUnit, 1.0);
          next = Rect.fromLTRB(l, s.top, s.right, b);
        case _DragMode.top:
          final t = (s.top + dy).clamp(0.0, s.bottom - _minUnit);
          next = Rect.fromLTRB(s.left, t, s.right, s.bottom);
        case _DragMode.bottom:
          final b = (s.bottom + dy).clamp(s.top + _minUnit, 1.0);
          next = Rect.fromLTRB(s.left, s.top, s.right, b);
        case _DragMode.left:
          final l = (s.left + dx).clamp(0.0, s.right - _minUnit);
          next = Rect.fromLTRB(l, s.top, s.right, s.bottom);
        case _DragMode.right:
          final r = (s.right + dx).clamp(s.left + _minUnit, 1.0);
          next = Rect.fromLTRB(s.left, s.top, r, s.bottom);
        case _DragMode.none || _DragMode.draw:
          break;
      }
    }

    if (next != null) {
      setState(() => _liveUnit = next);
      editor.printTiming.setMeterRegion(next, grouped: true);
    }
  }

  void _onPanEnd() {
    if (_mode == _DragMode.none) return;
    setState(() {
      _mode = _DragMode.none;
      _startLocal = null;
      _startUnit = null;
      _liveUnit = null;
    });
    editor.printTiming.endMeterRegionEdit();
  }

  @override
  Widget build(BuildContext context) {
    final active = _activeUnit;
    final pct = active == null ? null : (active.width * active.height * 100).round().clamp(1, 100);
    final guide = pct == null
        ? 'Drag over subject to meter exposure'
        : 'Meter region ($pct% of frame) · Drag to adjust · Return when done';
    return LayoutBuilder(builder: (context, constraints) {
      final size = Size(constraints.maxWidth, constraints.maxHeight);
      return MouseRegion(
        cursor: _cursorFor(_mode != _DragMode.none ? _mode : _hover),
        onHover: (e) {
          final hit = _hitTest(e.localPosition, size);
          if (hit != _hover) setState(() => _hover = hit);
        },
        onExit: (_) {
          if (_hover != _DragMode.none) setState(() => _hover = _DragMode.none);
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onPanStart: (d) => _onPanStart(d, size),
          onPanUpdate: (d) => _onPanUpdate(d, size),
          onPanEnd: (_) => _onPanEnd(),
          onPanCancel: _onPanEnd,
          child: Stack(fit: StackFit.expand, children: [
            CustomPaint(
              size: Size.infinite,
              painter: _MeterRegionPainter(active == null ? null : _toPx(active, size)),
            ),
            Positioned(
              top: 12,
              left: 16,
              right: 16,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    decoration: BoxDecoration(
                      color: const Color(0xDD1E2025),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: const Color(0x40FFFFFF)),
                    ),
                    child: Text(
                      guide,
                      textAlign: TextAlign.center,
                      style: editorText(
                        context,
                        size: TextSizes.label,
                        color: const Color(0xFFFFFFFF),
                        weight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ]),
        ),
      );
    });
  }
}

class _MeterRegionPainter extends CustomPainter {
  _MeterRegionPainter(this.rect);
  final Rect? rect;

  @override
  void paint(Canvas canvas, Size size) {
    final r = rect?.intersect(Offset.zero & size);
    if (r == null || r.width <= 1 || r.height <= 1) return;

    // Subtle dimming outside the metering window
    final dim = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addRect(r);
    canvas.drawPath(dim, Paint()..color = const Color(0x4D000000));

    // Outer dark halo + crisp amber viewfinder border
    canvas.drawRect(
      r.inflate(0.75),
      Paint()
        ..color = const Color(0x99000000)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5,
    );
    const accent = Color(0xFFF6C453);
    canvas.drawRect(
      r,
      Paint()
        ..color = accent
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );

    // Classic spot-meter center crosshair
    if (r.width >= 24 && r.height >= 24) {
      final c = r.center;
      final arm = math.min(6.0, math.min(r.width, r.height) * 0.14);
      final crossShadow = Paint()
        ..color = const Color(0x99000000)
        ..strokeWidth = 2.4;
      final crossLine = Paint()
        ..color = accent
        ..strokeWidth = 1.2;
      canvas.drawLine(Offset(c.dx - arm, c.dy), Offset(c.dx + arm, c.dy), crossShadow);
      canvas.drawLine(Offset(c.dx, c.dy - arm), Offset(c.dx, c.dy + arm), crossShadow);
      canvas.drawLine(Offset(c.dx - arm, c.dy), Offset(c.dx + arm, c.dy), crossLine);
      canvas.drawLine(Offset(c.dx, c.dy - arm), Offset(c.dx, c.dy + arm), crossLine);
    }

    // 4 corner resize handles
    final handleFill = Paint()..color = const Color(0xFFFFFFFF);
    final handleStroke = Paint()
      ..color = const Color(0xCC1E2025)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    for (final corner in [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft]) {
      canvas.drawCircle(corner, 5.5, handleFill);
      canvas.drawCircle(corner, 5.5, handleStroke);
    }
  }

  @override
  bool shouldRepaint(_MeterRegionPainter old) => old.rect != rect;
}
