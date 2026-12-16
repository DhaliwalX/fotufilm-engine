// Lightroom-caliber interactive Tone Curve editor for scanned negatives:
// - Square 1:1 plot with 4×4 quarter grid, diagonal reference, tonal X/Y gradient ramps,
//   and live negative luminance density histogram stretched across the active [Dmin, Dmax] window.
// - Fritsch–Carlson C1 monotone cubic Hermite spline (zero overshoot / ringing) matching Swift Core.
// - Master (Linked Luminance RGB) + per-channel R, G, B curves on colour stocks, with ghost
//   overlays of inactive edited channels and active-channel indicator pips.
// - Fluid 120fps drag state: click-and-drag directly on the curve to insert & move a point in one
//   stroke, hold Shift for 0.25× precision fine-tuning, drag an interior point off-canvas (or
//   double-click / right-click / Delete) to remove it, double-click endpoints to snap to corners,
//   arrow keys to nudge the selected handle, and one-click contrast/fade presets.
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../model/negative_document.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';

const _kRed = Color(0xFFE05A4F);
const _kGreen = Color(0xFF4FB86A);
const _kBlue = Color(0xFF4D94F0);

/// Built-in Lightroom-style point curve presets.
const toneCurvePresets = <({String id, String label, List<List<double>> points})>[
  (
    id: 'linear',
    label: 'Linear',
    points: [
      [0.0, 0.0],
      [1.0, 1.0],
    ],
  ),
  (
    id: 'medium',
    label: 'Medium Contrast',
    points: [
      [0.0, 0.0],
      [0.25, 0.21],
      [0.50, 0.50],
      [0.75, 0.79],
      [1.0, 1.0],
    ],
  ),
  (
    id: 'strong',
    label: 'Strong Contrast',
    points: [
      [0.0, 0.0],
      [0.25, 0.16],
      [0.50, 0.50],
      [0.75, 0.84],
      [1.0, 1.0],
    ],
  ),
  (
    id: 'soft',
    label: 'Soft Contrast',
    points: [
      [0.0, 0.0],
      [0.25, 0.28],
      [0.50, 0.50],
      [0.75, 0.72],
      [1.0, 1.0],
    ],
  ),
  (
    id: 'fade',
    label: 'Fade Blacks',
    points: [
      [0.0, 0.08],
      [0.25, 0.25],
      [0.55, 0.56],
      [1.0, 1.0],
    ],
  ),
  (
    id: 'brightMid',
    label: 'Bright Midtones',
    points: [
      [0.0, 0.0],
      [0.50, 0.62],
      [1.0, 1.0],
    ],
  ),
  (
    id: 'deepMid',
    label: 'Deep Midtones',
    points: [
      [0.0, 0.0],
      [0.50, 0.38],
      [1.0, 1.0],
    ],
  ),
];

String _matchPresetId(List<List<double>> pts) {
  for (final preset in toneCurvePresets) {
    if (preset.points.length != pts.length) continue;
    var same = true;
    for (var i = 0; i < pts.length; i++) {
      if ((pts[i][0] - preset.points[i][0]).abs() > 0.004 ||
          (pts[i][1] - preset.points[i][1]).abs() > 0.004) {
        same = false;
        break;
      }
    }
    if (same) return preset.id;
  }
  return 'custom';
}

class NegativeToneCurveEditor extends StatefulWidget {
  const NegativeToneCurveEditor({
    super.key,
    required this.isMonochrome,
    required this.dMin,
    required this.dMax,
    required this.rgbPoints,
    required this.redPoints,
    required this.greenPoints,
    required this.bluePoints,
    required this.diagnostics,
    required this.onChanged,
    required this.onResetChannel,
    this.onEnd,
  });

  final bool isMonochrome;
  final double dMin;
  final double dMax;
  final List<List<double>> rgbPoints;
  final List<List<double>> redPoints;
  final List<List<double>> greenPoints;
  final List<List<double>> bluePoints;
  final Map? diagnostics;
  final void Function(String channel, List<List<double>> points, {bool commit}) onChanged;
  final void Function(String channel) onResetChannel;
  final VoidCallback? onEnd;

  static const _detail =
      'Shape tone smoothly between Dmin and Dmax with a monotone cubic spline (zero ringing). '
      'Master (RGB) preserves exact neutral greys; R, G, and B tint shadows, midtones, or '
      'highlights independently. Click anywhere on the curve to add and drag a point, hold Shift '
      'for fine precision, and double-click, right-click, press Delete, or drag an interior point '
      'off the grid to remove it.';

  @override
  State<NegativeToneCurveEditor> createState() => _NegativeToneCurveEditorState();
}

class _NegativeToneCurveEditorState extends State<NegativeToneCurveEditor> {
  static const _padLeft = 10.0;
  static const _padRight = 6.0;
  static const _padTop = 6.0;
  static const _padBottom = 10.0;
  static const _hitRadius = 11.0;
  static const _curveInsertDistance = 16.0;
  static const _dragDeleteMargin = 26.0;
  static const _minNeighborGap = 0.02;

  String _channel = 'rgb';
  int? _selectedIndex;
  int? _hoveredIndex;
  Offset? _hoverCurvePoint; // normalized [0..1, 0..1] when hovering near curve away from handles

  // Local drag state for zero-latency 120fps handle tracking.
  List<List<double>>? _dragPoints;
  int? _dragIndex;
  Offset? _lastPointer;
  bool _dragDeleting = false;
  bool _precisionMode = false;

  // Double-click detection on handles.
  DateTime? _lastTapTime;
  int? _lastTapIndex;

  final FocusNode _focus = FocusNode(debugLabel: 'negative-tone-curve');

  @override
  void didUpdateWidget(NegativeToneCurveEditor old) {
    super.didUpdateWidget(old);
    if (widget.isMonochrome && _channel != 'rgb') {
      _channel = 'rgb';
      _selectedIndex = null;
      _hoveredIndex = null;
    }
    if (_dragIndex == null) {
      final pts = _pointsFor(_channel);
      if (_selectedIndex != null && _selectedIndex! >= pts.length) {
        _selectedIndex = null;
      }
    }
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  List<List<double>> _pointsFor(String ch) => switch (ch) {
        'r' => widget.redPoints,
        'g' => widget.greenPoints,
        'b' => widget.bluePoints,
        _ => widget.rgbPoints,
      };

  List<List<double>> get _activePoints =>
      _dragPoints ?? [for (final p in _pointsFor(_channel)) [...p]];

  Color _channelColor(String ch, Palette palette) => switch (ch) {
        'r' => _kRed,
        'g' => _kGreen,
        'b' => _kBlue,
        _ => palette.text,
      };

  Rect _plotRect(Size size) => Rect.fromLTRB(
        _padLeft,
        _padTop,
        math.max(_padLeft + 20, size.width - _padRight),
        math.max(_padTop + 20, size.height - _padBottom),
      );

  Offset _toCanvas(List<double> pt, Rect plot) => Offset(
        plot.left + pt[0] * plot.width,
        plot.bottom - pt[1] * plot.height,
      );

  List<double> _toNormalized(Offset pos, Rect plot) => [
        ((pos.dx - plot.left) / plot.width).clamp(0.0, 1.0),
        ((plot.bottom - pos.dy) / plot.height).clamp(0.0, 1.0),
      ];

  int? _hitPoint(Offset local, Rect plot, List<List<double>> pts) {
    int? best;
    var bestDist = _hitRadius;
    for (var i = 0; i < pts.length; i++) {
      final d = (_toCanvas(pts[i], plot) - local).distance;
      if (d <= bestDist) {
        bestDist = d;
        best = i;
      }
    }
    return best;
  }

  bool get _isShiftDown => HardwareKeyboard.instance.isShiftPressed;

  void _selectChannel(String ch) {
    if (_channel == ch) return;
    setState(() {
      _channel = ch;
      _selectedIndex = null;
      _hoveredIndex = null;
      _hoverCurvePoint = null;
    });
  }

  void _deleteIndex(int index) {
    final pts = [for (final p in _pointsFor(_channel)) [...p]];
    if (index <= 0 || index >= pts.length - 1) return;
    pts.removeAt(index);
    setState(() {
      _selectedIndex = null;
      _hoveredIndex = null;
    });
    widget.onChanged(_channel, pts, commit: true);
  }

  void _snapEndpoint(int index) {
    final pts = [for (final p in _pointsFor(_channel)) [...p]];
    if (index == 0) {
      pts[0] = [0.0, 0.0];
    } else if (index == pts.length - 1) {
      pts[pts.length - 1] = [1.0, 1.0];
    } else {
      return;
    }
    widget.onChanged(_channel, pts, commit: true);
  }

  void _onPointerDown(PointerDownEvent e, Size size) {
    // Ignore secondary button here; right-click removal is handled cleanly by secondary tap.
    if (e.buttons == kSecondaryMouseButton) {
      final plot = _plotRect(size);
      final pts = _activePoints;
      final hit = _hitPoint(e.localPosition, plot, pts);
      if (hit != null && hit > 0 && hit < pts.length - 1) {
        _deleteIndex(hit);
      }
      return;
    }
    if (e.buttons != kPrimaryMouseButton) return;
    _focus.requestFocus();
    final plot = _plotRect(size);
    final pts = [for (final p in _pointsFor(_channel)) [...p]];
    final hit = _hitPoint(e.localPosition, plot, pts);
    final now = DateTime.now();

    if (hit != null) {
      // Double-click on interior handle removes it; double-click on endpoint snaps to corner.
      if (_lastTapIndex == hit &&
          _lastTapTime != null &&
          now.difference(_lastTapTime!).inMilliseconds < 320) {
        _lastTapTime = null;
        _lastTapIndex = null;
        if (hit > 0 && hit < pts.length - 1) {
          _deleteIndex(hit);
        } else {
          _snapEndpoint(hit);
        }
        return;
      }
      _lastTapTime = now;
      _lastTapIndex = hit;
      setState(() {
        _dragPoints = pts;
        _dragIndex = hit;
        _selectedIndex = hit;
        _lastPointer = e.localPosition;
        _dragDeleting = false;
        _precisionMode = _isShiftDown;
        _hoverCurvePoint = null;
      });
      return;
    }

    _lastTapTime = null;
    _lastTapIndex = null;

    // Click inside plot (away from existing handles): insert a new point on the curve & drag it!
    if (!plot.inflate(6).contains(e.localPosition) || pts.length >= maxCurvePoints) {
      setState(() => _selectedIndex = null);
      return;
    }
    final norm = _toNormalized(e.localPosition, plot);
    final x = norm[0];
    // Find insertion slot ensuring minimum horizontal separation from neighbors.
    var insertAt = 0;
    while (insertAt < pts.length && pts[insertAt][0] < x) {
      insertAt++;
    }
    if (insertAt == 0 || insertAt == pts.length) {
      // Closer to outside an endpoint (clipped black/white): select that endpoint instead.
      final idx = insertAt == 0 ? 0 : pts.length - 1;
      setState(() {
        _dragPoints = pts;
        _dragIndex = idx;
        _selectedIndex = idx;
        _lastPointer = e.localPosition;
        _dragDeleting = false;
        _precisionMode = _isShiftDown;
      });
      return;
    }
    final lo = pts[insertAt - 1][0] + _minNeighborGap;
    final hi = pts[insertAt][0] - _minNeighborGap;
    if (lo > hi) return;
    final nx = x.clamp(lo, hi);
    final slopes = toneCurveSlopes(pts);
    final curveY = evaluateToneCurve(pts, slopes, nx);
    // If clicked closely on the curve, snap initial Y onto the curve; if clicked further away,
    // immediately jump to the clicked Y (Lightroom Classic behavior!).
    final yCanvasDist = (e.localPosition.dy - (plot.bottom - curveY * plot.height)).abs();
    final ny = yCanvasDist <= 10.0 ? curveY : norm[1];
    pts.insert(insertAt, [nx, ny]);
    setState(() {
      _dragPoints = pts;
      _dragIndex = insertAt;
      _selectedIndex = insertAt;
      _lastPointer = e.localPosition;
      _dragDeleting = false;
      _precisionMode = _isShiftDown;
      _hoverCurvePoint = null;
    });
    widget.onChanged(_channel, pts, commit: false);
  }

  void _onPointerMove(PointerMoveEvent e, Size size) {
    final idx = _dragIndex;
    final pts = _dragPoints;
    if (idx == null || pts == null) return;
    final plot = _plotRect(size);
    final isInterior = idx > 0 && idx < pts.length - 1;
    final precision = _isShiftDown;

    // Lightroom drag-off-canvas deletion gesture for interior points.
    final outDist = math.max(
      math.max(plot.left - e.localPosition.dx, e.localPosition.dx - plot.right),
      math.max(plot.top - e.localPosition.dy, e.localPosition.dy - plot.bottom),
    );
    final deleting = isInterior && outDist > _dragDeleteMargin;

    if (deleting) {
      if (!_dragDeleting) {
        final preview = [for (var i = 0; i < pts.length; i++) if (i != idx) [...pts[i]]];
        setState(() {
          _dragDeleting = true;
          _precisionMode = precision;
          _lastPointer = e.localPosition;
        });
        widget.onChanged(_channel, preview, commit: false);
      }
      return;
    }

    double nextX, nextY;
    if (precision && _lastPointer != null) {
      final delta = e.localPosition - _lastPointer!;
      nextX = pts[idx][0] + (delta.dx / plot.width) * 0.25;
      nextY = pts[idx][1] - (delta.dy / plot.height) * 0.25;
    } else {
      final norm = _toNormalized(e.localPosition, plot);
      nextX = norm[0];
      nextY = norm[1];
    }

    if (idx == 0) {
      final maxX = math.min(0.85, pts[1][0] - _minNeighborGap);
      // Endpoint black point: drag vertically along x=0 OR horizontally along y=0 (Lightroom style).
      if (nextX > 0.015 && nextY < 0.03) {
        nextX = nextX.clamp(0.0, maxX);
        nextY = 0.0;
      } else if (nextY > 0.015 && nextX < 0.03) {
        nextX = 0.0;
        nextY = nextY.clamp(0.0, 0.95);
      } else {
        nextX = nextX.clamp(0.0, maxX);
        nextY = nextY.clamp(0.0, 0.95);
      }
    } else if (idx == pts.length - 1) {
      final minX = math.max(0.15, pts[idx - 1][0] + _minNeighborGap);
      // Endpoint white point: drag vertically along x=1 OR horizontally along y=1.
      if (nextX < 0.985 && nextY > 0.97) {
        nextX = nextX.clamp(minX, 1.0);
        nextY = 1.0;
      } else if (nextY < 0.985 && nextX > 0.97) {
        nextX = 1.0;
        nextY = nextY.clamp(0.05, 1.0);
      } else {
        nextX = nextX.clamp(minX, 1.0);
        nextY = nextY.clamp(0.05, 1.0);
      }
    } else {
      final lo = pts[idx - 1][0] + _minNeighborGap;
      final hi = pts[idx + 1][0] - _minNeighborGap;
      nextX = nextX.clamp(lo, hi);
      nextY = nextY.clamp(0.0, 1.0);
    }

    final updated = [for (final p in pts) [...p]];
    updated[idx] = [nextX, nextY];
    setState(() {
      _dragPoints = updated;
      _dragDeleting = false;
      _precisionMode = precision;
      _lastPointer = e.localPosition;
    });
    widget.onChanged(_channel, updated, commit: false);
  }

  void _onPointerUp() {
    final idx = _dragIndex;
    final pts = _dragPoints;
    if (idx == null || pts == null) return;
    final wasDeleting = _dragDeleting;
    setState(() {
      _dragPoints = null;
      _dragIndex = null;
      _lastPointer = null;
      _dragDeleting = false;
      _precisionMode = false;
      if (wasDeleting) _selectedIndex = null;
    });
    if (wasDeleting && idx > 0 && idx < pts.length - 1) {
      final next = [for (var i = 0; i < pts.length; i++) if (i != idx) [...pts[i]]];
      widget.onChanged(_channel, next, commit: true);
    } else {
      widget.onEnd?.call();
    }
  }

  void _onHover(PointerHoverEvent e, Size size) {
    if (_dragIndex != null) return;
    final plot = _plotRect(size);
    final pts = _activePoints;
    final hit = _hitPoint(e.localPosition, plot, pts);
    if (hit != null) {
      if (_hoveredIndex != hit || _hoverCurvePoint != null) {
        setState(() {
          _hoveredIndex = hit;
          _hoverCurvePoint = null;
        });
      }
      return;
    }
    Offset? curvePreview;
    if (plot.contains(e.localPosition) && pts.length < maxCurvePoints) {
      final norm = _toNormalized(e.localPosition, plot);
      final slopes = toneCurveSlopes(pts);
      final cy = evaluateToneCurve(pts, slopes, norm[0]);
      final cPos = _toCanvas([norm[0], cy], plot);
      if ((cPos.dy - e.localPosition.dy).abs() <= _curveInsertDistance) {
        curvePreview = Offset(norm[0], cy);
      }
    }
    if (_hoveredIndex != null || _hoverCurvePoint != curvePreview) {
      setState(() {
        _hoveredIndex = null;
        _hoverCurvePoint = curvePreview;
      });
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final idx = _selectedIndex;
    if (idx == null) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final pts = [for (final p in _pointsFor(_channel)) [...p]];
    if (idx >= pts.length) return KeyEventResult.ignored;

    if (key == LogicalKeyboardKey.escape) {
      setState(() => _selectedIndex = null);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.backspace || key == LogicalKeyboardKey.delete) {
      if (idx > 0 && idx < pts.length - 1) {
        _deleteIndex(idx);
      } else {
        _snapEndpoint(idx);
      }
      return KeyEventResult.handled;
    }

    final step = _isShiftDown ? 0.0025 : 0.01;
    var dx = 0.0, dy = 0.0;
    if (key == LogicalKeyboardKey.arrowUp) dy = step;
    if (key == LogicalKeyboardKey.arrowDown) dy = -step;
    if (key == LogicalKeyboardKey.arrowLeft) dx = -step;
    if (key == LogicalKeyboardKey.arrowRight) dx = step;
    if (dx == 0 && dy == 0) return KeyEventResult.ignored;

    final lo = idx == 0 ? 0.0 : pts[idx - 1][0] + _minNeighborGap;
    final hi = idx == pts.length - 1 ? 1.0 : pts[idx + 1][0] - _minNeighborGap;
    pts[idx] = [
      (pts[idx][0] + dx).clamp(lo, hi),
      (pts[idx][1] + dy).clamp(0.0, 1.0),
    ];
    widget.onChanged(_channel, pts, commit: true);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final pts = _activePoints;
    final channelColor = _channelColor(_channel, palette);
    final activeModified = !isIdentityCurve(pts);
    final presetId = _matchPresetId(pts);
    final selected = (_selectedIndex != null && _selectedIndex! < pts.length)
        ? pts[_selectedIndex!]
        : null;
    final selectedIsInterior =
        _selectedIndex != null && _selectedIndex! > 0 && _selectedIndex! < pts.length - 1;

    final rawHist = widget.diagnostics?['densityHistogram'] as List?;
    final histBins = rawHist != null && rawHist.isNotEmpty
        ? [for (final v in rawHist) ((v as num?)?.toDouble() ?? 0.0).clamp(0.0, 1.0)]
        : const <double>[];
    final histMaxD = (widget.diagnostics?['densityHistogramMaxD'] as num?)?.toDouble() ?? 1.5;

    final ghosts = <(List<List<double>>, Color)>[
      for (final ch in widget.isMonochrome ? const ['rgb'] : const ['rgb', 'r', 'g', 'b'])
        if (ch != _channel && !isIdentityCurve(_pointsFor(ch)))
          (_pointsFor(ch), _channelColor(ch, palette)),
    ];

    final cursor = _dragIndex != null
        ? SystemMouseCursors.grabbing
        : _hoveredIndex != null
            ? SystemMouseCursors.grab
            : _hoverCurvePoint != null
                ? SystemMouseCursors.precise
                : SystemMouseCursors.basic;

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      // Header bar: Tone Curve title + Lightroom channel dots + Reset channel button
      Row(children: [
        Expanded(
          child: Row(children: [
            Flexible(
              child: Text(
                'Tone Curve',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: editorText(context, size: TextSizes.label, weight: FontWeight.w600),
              ),
            ),
            const HelpButton(detail: NegativeToneCurveEditor._detail, size: 13),
          ]),
        ),
        if (!widget.isMonochrome) ...[
          const SizedBox(width: 4),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
            decoration: BoxDecoration(
              color: palette.page,
              borderRadius: BorderRadius.circular(11),
              border: Border.all(color: palette.gray300.withValues(alpha: 0.45)),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              for (final ch in const ['rgb', 'r', 'g', 'b'])
                _ChannelDot(
                  channel: ch,
                  color: _channelColor(ch, palette),
                  selected: _channel == ch,
                  modified: !isIdentityCurve(ch == _channel ? pts : _pointsFor(ch)),
                  onTap: () => _selectChannel(ch),
                ),
            ]),
          ),
        ],
        const SizedBox(width: 2),
        QuietButton(
          icon: 'reset',
          tooltip: _channel == 'rgb' ? 'Reset tone curve' : 'Reset ${_channel.toUpperCase()} curve',
          size: 20,
          iconSize: 13,
          onPressed: activeModified
              ? () {
                  setState(() => _selectedIndex = null);
                  widget.onResetChannel(_channel);
                }
              : null,
        ),
      ]),
      const SizedBox(height: 6),

      // Square 1:1 Lightroom Curve Canvas wrapped in RepaintBoundary for 120fps drag isolation
      Focus(
        focusNode: _focus,
        onKeyEvent: _onKey,
        child: RepaintBoundary(
          child: Container(
            key: const ValueKey('negative-tone-curve-canvas'),
            decoration: BoxDecoration(
              color: palette.page,
              borderRadius: BorderRadius.circular(Metrics.radius),
              border: Border.all(
                color: activeModified
                    ? channelColor.withValues(alpha: 0.45)
                    : palette.gray300.withValues(alpha: 0.45),
              ),
            ),
            child: AspectRatio(
              aspectRatio: 1.0,
              child: LayoutBuilder(builder: (context, constraints) {
                final size = Size(constraints.maxWidth, constraints.maxHeight);
                return MouseRegion(
                  cursor: cursor,
                  onHover: (e) => _onHover(e, size),
                  onExit: (_) {
                    if (_hoveredIndex != null || _hoverCurvePoint != null) {
                      setState(() {
                        _hoveredIndex = null;
                        _hoverCurvePoint = null;
                      });
                    }
                  },
                  child: Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (e) => _onPointerDown(e, size),
                    onPointerMove: (e) => _onPointerMove(e, size),
                    onPointerUp: (_) => _onPointerUp(),
                    onPointerCancel: (_) => _onPointerUp(),
                    child: CustomPaint(
                      size: size,
                      painter: _ToneCurveEditorPainter(
                        points: pts,
                        ghosts: ghosts,
                        channelColor: channelColor,
                        isMaster: _channel == 'rgb',
                        selectedIndex: _selectedIndex,
                        hoveredIndex: _hoveredIndex,
                        dragIndex: _dragIndex,
                        dragDeleting: _dragDeleting,
                        precisionMode: _precisionMode,
                        hoverCurvePoint: _hoverCurvePoint,
                        histBins: histBins,
                        histMaxD: histMaxD,
                        dMin: widget.dMin,
                        dMax: widget.dMax,
                        palette: palette,
                        pillStyle: editorText(
                          context,
                          size: TextSizes.caption,
                          color: palette.text,
                          weight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
        ),
      ),
      const SizedBox(height: 5),

      // Selected point coordinate readout + quick Remove / Snap action
      SizedBox(
        height: 20,
        child: Row(children: [
          Expanded(
            child: Text(
              selected != null
                  ? 'In ${(selected[0] * 100).round()}%  ·  Out ${(selected[1] * 100).round()}%'
                  : 'Click curve to add · Double-click to remove',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: editorText(
                context,
                size: TextSizes.caption,
                color: selected != null ? palette.text : palette.muted,
              ),
            ),
          ),
          if (selectedIsInterior)
            GestureDetector(
              onTap: () => _deleteIndex(_selectedIndex!),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Text(
                  'Remove',
                  style: editorText(
                    context,
                    size: TextSizes.caption,
                    color: _kRed,
                    weight: FontWeight.w600,
                  ),
                ),
              ),
            )
          else if (_selectedIndex != null &&
              ((_selectedIndex == 0 && (selected![0] > 0.001 || selected[1] > 0.001)) ||
                  (_selectedIndex == pts.length - 1 &&
                      (selected![0] < 0.999 || selected[1] < 0.999))))
            GestureDetector(
              onTap: () => _snapEndpoint(_selectedIndex!),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Text(
                  'Snap',
                  style: editorText(
                    context,
                    size: TextSizes.caption,
                    color: palette.accent,
                    weight: FontWeight.w600,
                  ),
                ),
              ),
            ),
        ]),
      ),
      const SizedBox(height: 6),

      // Curve Preset picker
      PickerField<String>(
        label: 'Curve Preset',
        value: presetId,
        options: [
          for (final p in toneCurvePresets) PickerOption(p.id, p.label),
          if (presetId == 'custom') const PickerOption('custom', 'Custom'),
        ],
        onChanged: (id) {
          if (id == 'custom') return;
          final preset = toneCurvePresets.firstWhere((p) => p.id == id);
          setState(() => _selectedIndex = null);
          widget.onChanged(
            _channel,
            [for (final pt in preset.points) [...pt]],
            commit: true,
          );
        },
      ),
    ]);
  }
}

class _ChannelDot extends StatelessWidget {
  const _ChannelDot({
    required this.channel,
    required this.color,
    required this.selected,
    required this.modified,
    required this.onTap,
  });

  final String channel;
  final Color color;
  final bool selected;
  final bool modified;
  final VoidCallback onTap;

  String get _tooltip => switch (channel) {
        'r' => 'Red channel curve',
        'g' => 'Green channel curve',
        'b' => 'Blue channel curve',
        _ => 'Master linked luminance curve (RGB)',
      };

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return HoverTip(
      message: _tooltip,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          key: ValueKey('curve-channel-$channel'),
          width: 19,
          height: 18,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? palette.gray300.withValues(alpha: 0.35) : const Color(0x00000000),
            borderRadius: BorderRadius.circular(9),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 9,
                height: 9,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: selected ? color : color.withValues(alpha: 0.55),
                  border: Border.all(
                    color: selected ? palette.text : color.withValues(alpha: 0.8),
                    width: selected ? 1.4 : 0.8,
                  ),
                ),
              ),
              if (modified) ...[
                const SizedBox(height: 1.5),
                Container(
                  width: 3,
                  height: 3,
                  decoration: BoxDecoration(shape: BoxShape.circle, color: color),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _ToneCurveEditorPainter extends CustomPainter {
  _ToneCurveEditorPainter({
    required this.points,
    required this.ghosts,
    required this.channelColor,
    required this.isMaster,
    required this.selectedIndex,
    required this.hoveredIndex,
    required this.dragIndex,
    required this.dragDeleting,
    required this.precisionMode,
    required this.hoverCurvePoint,
    required this.histBins,
    required this.histMaxD,
    required this.dMin,
    required this.dMax,
    required this.palette,
    required this.pillStyle,
  });

  final List<List<double>> points;
  final List<(List<List<double>>, Color)> ghosts;
  final Color channelColor;
  final bool isMaster;
  final int? selectedIndex;
  final int? hoveredIndex;
  final int? dragIndex;
  final bool dragDeleting;
  final bool precisionMode;
  final Offset? hoverCurvePoint;
  final List<double> histBins;
  final double histMaxD;
  final double dMin;
  final double dMax;
  final Palette palette;
  final TextStyle pillStyle;

  static const _padLeft = 10.0;
  static const _padRight = 6.0;
  static const _padTop = 6.0;
  static const _padBottom = 10.0;

  @override
  void paint(Canvas canvas, Size size) {
    final plot = Rect.fromLTRB(
      _padLeft,
      _padTop,
      math.max(_padLeft + 20, size.width - _padRight),
      math.max(_padTop + 20, size.height - _padBottom),
    );
    Offset toCanvas(double x, double y) =>
        Offset(plot.left + x * plot.width, plot.bottom - y * plot.height);

    // 1. Subtle tonal gradient bars along bottom (input) and left (output) axes.
    const barThick = 3.5;
    final bottomBar = Rect.fromLTWH(plot.left, plot.bottom + 2.5, plot.width, barThick);
    canvas.drawRRect(
      RRect.fromRectAndRadius(bottomBar, const Radius.circular(1.5)),
      Paint()
        ..shader = const LinearGradient(
          colors: [Color(0xFF181818), Color(0xFFE6E6E6)],
        ).createShader(bottomBar),
    );
    final leftBar = Rect.fromLTWH(plot.left - barThick - 2.5, plot.top, barThick, plot.height);
    canvas.drawRRect(
      RRect.fromRectAndRadius(leftBar, const Radius.circular(1.5)),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Color(0xFF181818), Color(0xFFE6E6E6)],
        ).createShader(leftBar),
    );

    // Clip grid, histogram, and curves neatly inside plot rectangle.
    canvas.save();
    canvas.clipRect(plot);

    // 2. Live negative density histogram stretched across the active [dMin, dMax] window.
    if (histBins.isNotEmpty) {
      final span = math.max(dMax - dMin, 0.15);
      final binSpanD = histMaxD / histBins.length;
      const samples = 64;
      final vals = List<double>.filled(samples, 0.0);
      var peak = 0.0;
      for (var i = 0; i < samples; i++) {
        final u = (i + 0.5) / samples;
        final d = dMin + u * span;
        if (d < 0 || d > histMaxD) continue;
        final pos = (d / binSpanD) - 0.5;
        final lo = pos.floor().clamp(0, histBins.length - 1);
        final hi = (lo + 1).clamp(0, histBins.length - 1);
        final f = (pos - lo).clamp(0.0, 1.0);
        final v = histBins[lo] * (1.0 - f) + histBins[hi] * f;
        vals[i] = v;
        if (v > peak) peak = v;
      }
      if (peak > 1e-4) {
        final fill = Path()..moveTo(plot.left, plot.bottom);
        for (var i = 0; i < samples; i++) {
          final x = plot.left + ((i + 0.5) / samples) * plot.width;
          final h = math.pow(vals[i] / peak, 0.65).toDouble() * plot.height * 0.82;
          fill.lineTo(x, plot.bottom - h);
        }
        fill
          ..lineTo(plot.right, plot.bottom)
          ..close();
        canvas.drawPath(
          fill,
          Paint()
            ..color = (isMaster ? palette.gray700 : channelColor)
                .withValues(alpha: isMaster ? 0.22 : 0.14),
        );
      }
    }

    // 3. 4x4 Lightroom grid + subtle center crosshair + identity diagonal.
    final gridFine = Paint()
      ..color = palette.border.withValues(alpha: 0.45)
      ..strokeWidth = 0.8;
    final gridMid = Paint()
      ..color = palette.border.withValues(alpha: 0.85)
      ..strokeWidth = 1.0;
    for (var q = 1; q <= 3; q++) {
      final frac = q / 4.0;
      final paint = q == 2 ? gridMid : gridFine;
      final gx = plot.left + frac * plot.width;
      final gy = plot.top + frac * plot.height;
      canvas.drawLine(Offset(gx, plot.top), Offset(gx, plot.bottom), paint);
      canvas.drawLine(Offset(plot.left, gy), Offset(plot.right, gy), paint);
    }

    // Dashed diagonal identity line (0,0) -> (1,1).
    final diagPaint = Paint()
      ..color = palette.muted.withValues(alpha: 0.36)
      ..strokeWidth = 1.0;
    const dashes = 26;
    for (var i = 0; i < dashes; i += 2) {
      final t0 = i / dashes;
      final t1 = math.min((i + 1) / dashes, 1.0);
      canvas.drawLine(toCanvas(t0, t0), toCanvas(t1, t1), diagPaint);
    }

    // Helper to stroke any monotone cubic spline smoothly at 128 samples.
    void paintSpline(List<List<double>> pts, Color color, double width) {
      final slopes = toneCurveSlopes(pts);
      final path = Path();
      const steps = 128;
      for (var i = 0; i <= steps; i++) {
        final u = i / steps;
        final y = evaluateToneCurve(pts, slopes, u);
        final p = toCanvas(u, y);
        if (i == 0) {
          path.moveTo(p.dx, p.dy);
        } else {
          path.lineTo(p.dx, p.dy);
        }
      }
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = color
          ..strokeWidth = width
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
    }

    // 4. Ghost curves for inactive edited channels.
    for (final (gPts, gColor) in ghosts) {
      paintSpline(gPts, gColor.withValues(alpha: 0.36), 1.3);
    }

    // 5. Active curve (if dragging a point off-canvas to delete, preview the curve without it!).
    final effectivePts = (dragDeleting && dragIndex != null && dragIndex! > 0 && dragIndex! < points.length - 1)
        ? [for (var i = 0; i < points.length; i++) if (i != dragIndex) points[i]]
        : points;
    // Soft glow under active curve for crisp Lightroom contrast against histogram.
    paintSpline(effectivePts, channelColor.withValues(alpha: 0.22), 4.2);
    paintSpline(effectivePts, channelColor, 2.0);

    // 6. Dashed alignment crosshairs for dragged / selected handle.
    final focusIdx = dragIndex ?? selectedIndex;
    if (focusIdx != null && focusIdx < points.length && !dragDeleting) {
      final fp = toCanvas(points[focusIdx][0], points[focusIdx][1]);
      final crossPaint = Paint()
        ..color = channelColor.withValues(alpha: 0.40)
        ..strokeWidth = 0.9;
      for (var y = plot.top; y < plot.bottom; y += 6) {
        canvas.drawLine(Offset(fp.dx, y), Offset(fp.dx, math.min(y + 3, plot.bottom)), crossPaint);
      }
      for (var x = plot.left; x < plot.right; x += 6) {
        canvas.drawLine(Offset(x, fp.dy), Offset(math.min(x + 3, plot.right), fp.dy), crossPaint);
      }
    }

    // 7. Hover-to-add preview ring on curve.
    if (hoverCurvePoint != null && dragIndex == null) {
      final hp = toCanvas(hoverCurvePoint!.dx, hoverCurvePoint!.dy);
      canvas.drawCircle(
        hp,
        4.2,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = channelColor.withValues(alpha: 0.65)
          ..strokeWidth = 1.5,
      );
    }

    canvas.restore();

    // Crisp plot border frame.
    canvas.drawRect(
      plot,
      Paint()
        ..style = PaintingStyle.stroke
        ..color = palette.border.withValues(alpha: 0.7)
        ..strokeWidth = 0.8,
    );

    // 8. Control point handles (drawn unclipped so corner endpoints render clean full circles).
    for (var i = 0; i < points.length; i++) {
      final center = toCanvas(points[i][0], points[i][1]);
      final isSelected = i == selectedIndex || i == dragIndex;
      final isHovered = i == hoveredIndex;
      final isDeletingThis = dragDeleting && i == dragIndex;

      if (isDeletingThis) {
        canvas.drawCircle(
          center,
          5.5,
          Paint()
            ..color = _kRed.withValues(alpha: 0.28)
            ..style = PaintingStyle.fill,
        );
        final xPaint = Paint()
          ..color = _kRed
          ..strokeWidth = 1.6
          ..strokeCap = StrokeCap.round;
        canvas.drawLine(center + const Offset(-3, -3), center + const Offset(3, 3), xPaint);
        canvas.drawLine(center + const Offset(3, -3), center + const Offset(-3, 3), xPaint);
        continue;
      }

      if (isSelected || isHovered) {
        canvas.drawCircle(
          center,
          isSelected ? 8.5 : 7.0,
          Paint()..color = channelColor.withValues(alpha: isSelected ? 0.22 : 0.14),
        );
      }
      final radius = isSelected ? 4.8 : (isHovered ? 4.4 : 3.8);
      canvas.drawCircle(
        center,
        radius,
        Paint()..color = isSelected ? channelColor : palette.page,
      );
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = isSelected ? palette.page : channelColor
          ..strokeWidth = isSelected ? 1.5 : 1.8,
      );
    }

    // 9. Floating coordinate pill while dragging.
    if (dragIndex != null && dragIndex! < points.length) {
      final pt = points[dragIndex!];
      final label = dragDeleting
          ? 'Release to remove'
          : '${(pt[0] * 100).round()}% → ${(pt[1] * 100).round()}%${precisionMode ? ' · Fine' : ''}';
      final tp = TextPainter(
        text: TextSpan(
          text: label,
          style: dragDeleting ? pillStyle.copyWith(color: _kRed) : pillStyle,
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final anchor = toCanvas(pt[0], pt[1]);
      final pillW = tp.width + 12;
      final pillH = tp.height + 6;
      var px = anchor.dx - pillW / 2;
      var py = anchor.dy - pillH - 12;
      if (py < plot.top + 2) py = anchor.dy + 12;
      px = px.clamp(plot.left + 3, math.max(plot.left + 3, plot.right - pillW - 3));
      py = py.clamp(plot.top + 2, math.max(plot.top + 2, plot.bottom - pillH - 2));
      final pillRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(px, py, pillW, pillH),
        const Radius.circular(5),
      );
      canvas.drawRRect(
        pillRect,
        Paint()..color = palette.panel.withValues(alpha: 0.92),
      );
      canvas.drawRRect(
        pillRect,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = (dragDeleting ? _kRed : palette.border).withValues(alpha: 0.8)
          ..strokeWidth = 0.8,
      );
      tp.paint(canvas, Offset(px + 6, py + 3));
    }
  }

  static bool _samePoints(List<List<double>> a, List<List<double>> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i][0] != b[i][0] || a[i][1] != b[i][1]) return false;
    }
    return true;
  }

  static bool _sameGhosts(
    List<(List<List<double>>, Color)> a,
    List<(List<List<double>>, Color)> b,
  ) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].$2 != b[i].$2 || !_samePoints(a[i].$1, b[i].$1)) return false;
    }
    return true;
  }

  @override
  bool shouldRepaint(_ToneCurveEditorPainter old) =>
      !_samePoints(old.points, points) ||
      !_sameGhosts(old.ghosts, ghosts) ||
      old.channelColor != channelColor ||
      old.isMaster != isMaster ||
      old.selectedIndex != selectedIndex ||
      old.hoveredIndex != hoveredIndex ||
      old.dragIndex != dragIndex ||
      old.dragDeleting != dragDeleting ||
      old.precisionMode != precisionMode ||
      old.hoverCurvePoint != hoverCurvePoint ||
      old.histBins != histBins ||
      old.histMaxD != histMaxD ||
      old.dMin != dMin ||
      old.dMax != dMax ||
      old.palette != palette;
}
