// Live explanatory darkroom visuals for scanned negative conversion:
// 1. FlareMaskVisual — shows whether the opaque film holder was detected (green dot only when
//    auto-measuring it) and exact R/G/B flare % (1 decimal, matching sliders).
// 2. DensityWindowVisual — interactive net-density histogram with draggable Dmin and Dmax
//    handles plus a live Tone Curve / gamma overlay.
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../model/negative_document.dart';
import '../kit/help.dart';
import '../kit/pointers.dart';
import '../theme/theme.dart';

const _kRed = Color(0xFFE05A4F);
const _kGreen = Color(0xFF4FB86A);
const _kBlue = Color(0xFF4D94F0);

Widget _emptyCard(BuildContext context, {required String title, required String message, required String detail}) {
  final palette = Palette.of(context);
  return Container(
    padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
    decoration: BoxDecoration(
      color: palette.page,
      borderRadius: BorderRadius.circular(Metrics.radius),
      border: Border.all(color: palette.gray300.withValues(alpha: 0.45)),
    ),
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(
          child: Row(children: [
            Flexible(
              child: Text(title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: editorText(context, size: TextSizes.caption, weight: FontWeight.w600)),
            ),
            HelpButton(detail: detail, size: 13),
          ]),
        ),
      ]),
      const SizedBox(height: 4),
      Text(message, style: editorText(context, size: TextSizes.caption, color: palette.muted)),
    ]),
  );
}

/// Visual indicator for dark holder detection and per-channel RGB stray light (flare) subtraction.
class FlareMaskVisual extends StatelessWidget {
  const FlareMaskVisual({super.key, this.diagnostics, required this.autoMeasured});
  final Map? diagnostics;
  final bool autoMeasured;

  static const _flareVisualDetail =
      'Green dot indicates the opaque negative holder was detected around the frame edges and is '
      'actively measuring stray light per channel. Bars show the R, G, and B veiling-glare shares '
      'subtracted before computing negative density (0–2% scale).';

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final diag = diagnostics;
    if (diag == null) {
      return _emptyCard(
        context,
        title: autoMeasured ? 'Flare · Auto' : 'Manual Flare',
        message: 'Waiting for flare reading…',
        detail: _flareVisualDetail,
      );
    }

    final holderDetected = diag['holderDetected'] == true;
    final activeAutoHolder = holderDetected && autoMeasured;
    final rawShares = diag['flareSharesRGB'] as List?;
    final shares = rawShares != null && rawShares.length == 3
        ? [for (final v in rawShares) ((v as num?)?.toDouble() ?? 0).clamp(0.0, 0.05)]
        : const [0.0, 0.0, 0.0];
    const labels = ['R', 'G', 'B'];
    const colors = [_kRed, _kGreen, _kBlue];

    final statusLabel = holderDetected
        ? (autoMeasured ? 'Holder · Auto' : 'Holder Masked · Manual')
        : (autoMeasured ? 'No Holder' : 'Manual Flare');

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: palette.page,
        borderRadius: BorderRadius.circular(Metrics.radius),
        border: Border.all(color: palette.gray300.withValues(alpha: 0.45)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: activeAutoHolder ? _kGreen : palette.muted,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Row(children: [
              Flexible(
                child: Text(
                  statusLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: editorText(context, size: TextSizes.caption, weight: FontWeight.w500),
                ),
              ),
              const HelpButton(detail: _flareVisualDetail, size: 13),
            ]),
          ),
        ]),
        const SizedBox(height: 6),
        Row(children: [
          for (var i = 0; i < 3; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                  Text(labels[i],
                      style: editorText(context, size: TextSizes.caption, color: colors[i], weight: FontWeight.w600)),
                  Text('${(shares[i] * 100).toStringAsFixed(1)}%',
                      style: editorText(context, size: TextSizes.caption, color: palette.muted)),
                ]),
                const SizedBox(height: 2),
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: SizedBox(
                    height: 4,
                    child: Stack(fit: StackFit.expand, children: [
                      ColoredBox(color: palette.gray300.withValues(alpha: 0.4)),
                      FractionallySizedBox(
                        alignment: Alignment.centerLeft,
                        widthFactor: (shares[i] / 0.02).clamp(0.0, 1.0),
                        child: ColoredBox(color: colors[i]),
                      ),
                    ]),
                  ),
                ),
              ]),
            ),
          ],
        ]),
      ]),
    );
  }
}

/// Interactive negative net-density histogram (-1.25…3.5 D) showing auto-measured frame bounds
/// (`p01`–`p99`), directly draggable `Dmin` (shadow floor) and `Dmax` (highlight ceiling) handles,
/// and a live preview of the active Tone Curve / gamma transfer across `[Dmin, Dmax]`.
class DensityWindowVisual extends StatefulWidget {
  const DensityWindowVisual({
    super.key,
    required this.dMin,
    required this.dMax,
    this.gamma = 1.0,
    this.curvePoints,
    required this.manual,
    this.diagnostics,
    required this.onChangedDMin,
    required this.onChangedDMax,
    this.onChangedGamma,
    this.onEnd,
  });

  final double dMin;
  final double dMax;
  final double gamma;
  final List<List<double>>? curvePoints;
  final bool manual;
  final Map? diagnostics;
  final ValueChanged<double> onChangedDMin;
  final ValueChanged<double> onChangedDMax;
  final ValueChanged<double>? onChangedGamma;
  final VoidCallback? onEnd;

  static const _detail =
      'Histogram of the frame\'s luminance net optical density above clear film base (in D). '
      'Drag the left (Dmin) and right (Dmax) handles, use the sliders, or sample directly on '
      'the picture to map [Dmin, Dmax] onto the stock\'s usable tone span; shape tones smoothly '
      'with the Tone Curve editor below while keeping colour balance separate.';

  @override
  State<DensityWindowVisual> createState() => _DensityWindowVisualState();
}

/// Smooth soft-toe gamma curve matching `ApproximateNegativeScan.DensityWindow.shapeGamma`.
double _shapeGamma(double u, double gamma) {
  if ((gamma - 1.0).abs() < 1e-4) return u;
  const eps = 0.02;
  final p = 1.0 / gamma;
  final b = math.pow(eps, p).toDouble();
  final denom = math.pow(1.0 + eps, p).toDouble() - b;
  if (denom <= 1e-9) return u;
  return ((math.pow(u.clamp(0.0, 1.0) + eps, p).toDouble() - b) / denom).clamp(0.0, 1.0);
}

class _DensityWindowVisualState extends State<DensityWindowVisual> {
  /// Which handle is currently being dragged: `'min'`, `'gamma'`, `'max'`, or `null`.
  String? _dragging;
  double? _dragAxisMinD;
  double? _dragAxisMaxD;

  double get _axisMinD {
    if (_dragAxisMinD != null) return _dragAxisMinD!;
    if (widget.dMin >= -0.005) return 0.0;
    return math.max(-1.5, (widget.dMin * 2.0).floor() / 2.0);
  }

  double get _axisMaxD {
    if (_dragAxisMaxD != null) return _dragAxisMaxD!;
    final histMax = (widget.diagnostics?['densityHistogramMaxD'] as num?)?.toDouble() ?? 1.5;
    if (widget.dMax <= histMax) return math.max(histMax, 1.0);
    final expanded = (widget.dMax * 2.0).ceil() / 2.0;
    return math.min(3.5, math.max(histMax, expanded));
  }

  double _densityAt(double dx, double width) {
    if (width <= 0) return 0;
    final minD = _axisMinD;
    final maxD = _axisMaxD;
    return minD + (dx / width).clamp(0.0, 1.0) * math.max(maxD - minD, 0.5);
  }

  double _xOf(double d, double width) {
    final minD = _axisMinD;
    final maxD = _axisMaxD;
    return ((d - minD) / math.max(maxD - minD, 0.5)).clamp(0.0, 1.0) * width;
  }

  void _startDrag(double dx, double width) {
    _dragAxisMinD = _axisMinD;
    _dragAxisMaxD = _axisMaxD;
    final xMin = _xOf(widget.dMin, width);
    final xMax = _xOf(widget.dMax, width);
    final distMin = (dx - xMin).abs();
    final distMax = (dx - xMax).abs();
    if (widget.onChangedGamma != null && (xMax - xMin) >= 24.0) {
      final midFrac = math.pow(0.5, widget.gamma.clamp(0.4, 2.5)).toDouble();
      final xMid = xMin + midFrac * (xMax - xMin);
      final distMid = (dx - xMid).abs();
      if (distMid < distMin && distMid < distMax) {
        _dragging = 'gamma';
        _updateDrag(dx, width);
        return;
      }
    }
    _dragging = distMin <= distMax ? 'min' : 'max';
    _updateDrag(dx, width);
  }

  void _updateDrag(double dx, double width) {
    if (_dragging == 'gamma') {
      final xMin = _xOf(widget.dMin, width);
      final xMax = _xOf(widget.dMax, width);
      final spanPx = xMax - xMin;
      if (spanPx <= 4.0) return;
      final t = ((dx - xMin) / spanPx).clamp(0.17, 0.76);
      final g = ((math.log(t) / math.log(0.5)).clamp(0.4, 2.5) * 100).round() / 100.0;
      widget.onChangedGamma?.call(g);
      return;
    }
    final d = (_densityAt(dx, width) * 100).round() / 100.0;
    if (_dragging == 'min') {
      widget.onChangedDMin(d.clamp(-1.25, 2.5));
    } else if (_dragging == 'max') {
      widget.onChangedDMax(d.clamp(0.05, 3.5));
    }
  }

  void _endDrag() {
    if (_dragging == null) return;
    _dragging = null;
    _dragAxisMinD = null;
    _dragAxisMaxD = null;
    widget.onEnd?.call();
  }

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final diag = widget.diagnostics;
    final rawHist = diag?['densityHistogram'] as List?;
    final bins = rawHist != null && rawHist.isNotEmpty
        ? [for (final v in rawHist) ((v as num?)?.toDouble() ?? 0.0).clamp(0.0, 1.0)]
        : const <double>[];
    final histMaxD = (diag?['densityHistogramMaxD'] as num?)?.toDouble() ?? 1.5;
    final measuredMin = (diag?['measuredDMin'] as num?)?.toDouble();
    final measuredMax = (diag?['measuredDMax'] as num?)?.toDouble();
    final axisMin = _axisMinD;
    final axisMax = _axisMaxD;
    final hasCurve = widget.curvePoints != null && !isIdentityCurve(widget.curvePoints!);
    final shapeTag = hasCurve
        ? ' · Curve'
        : ((widget.gamma - 1.0).abs() >= 0.005 ? ' · γ ${widget.gamma.toStringAsFixed(2)}' : '');
    final readout = '${widget.dMin.toStringAsFixed(2)} – ${widget.dMax.toStringAsFixed(2)} D$shapeTag';

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
      decoration: BoxDecoration(
        color: palette.page,
        borderRadius: BorderRadius.circular(Metrics.radius),
        border: Border.all(
          color: widget.manual
              ? palette.accent.withValues(alpha: 0.55)
              : palette.gray300.withValues(alpha: 0.45),
        ),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(
            child: Row(children: [
              Flexible(
                child: Text(
                  widget.manual ? 'Density Window · Manual' : 'Density Window · Auto',
                  overflow: TextOverflow.ellipsis,
                  style: editorText(context, size: TextSizes.caption, weight: FontWeight.w600),
                ),
              ),
              const HelpButton(detail: DensityWindowVisual._detail, size: 13),
            ]),
          ),
          const SizedBox(width: 6),
          Text(
            readout,
            style: editorText(
              context,
              size: TextSizes.caption,
              color: widget.manual ? palette.accent : palette.muted,
              weight: FontWeight.w600,
            ),
          ),
        ]),
        const SizedBox(height: 6),
        SizedBox(
          height: 54,
          child: LayoutBuilder(builder: (context, constraints) {
            final w = constraints.maxWidth;
            return MouseRegion(
              cursor: SystemMouseCursors.resizeLeftRight,
              child: GestureDetector(
                supportedDevices: pressDevices,
                behavior: HitTestBehavior.opaque,
                onHorizontalDragStart: (d) => _startDrag(d.localPosition.dx, w),
                onHorizontalDragUpdate: (d) => _updateDrag(d.localPosition.dx, w),
                onHorizontalDragEnd: (_) => _endDrag(),
                onHorizontalDragCancel: _endDrag,
                onTapUp: (d) {
                  _startDrag(d.localPosition.dx, w);
                  _endDrag();
                },
                child: RepaintBoundary(
                  child: CustomPaint(
                    size: Size(w, 54),
                    painter: _DensityWindowPainter(
                      bins: bins,
                      histMaxD: histMaxD,
                      axisMinD: axisMin,
                      axisMaxD: axisMax,
                      dMin: widget.dMin,
                      dMax: widget.dMax,
                      gamma: widget.gamma,
                      curvePoints: widget.curvePoints,
                      showGammaHandle: widget.onChangedGamma != null,
                      measuredMin: measuredMin,
                      measuredMax: measuredMax,
                      manual: widget.manual,
                      trackColor: palette.gray300.withValues(alpha: 0.30),
                      barColor: palette.gray700.withValues(alpha: 0.72),
                      outsideShade: palette.page.withValues(alpha: 0.58),
                      accentColor: palette.accent,
                      minHandleColor: palette.text,
                      mutedColor: palette.muted,
                      labelStyle: editorText(context, size: TextSizes.caption, color: palette.muted),
                    ),
                  ),
                ),
              ),
            );
          }),
        ),
      ]),
    );
  }
}

class _DensityWindowPainter extends CustomPainter {
  _DensityWindowPainter({
    required this.bins,
    required this.histMaxD,
    required this.axisMinD,
    required this.axisMaxD,
    required this.dMin,
    required this.dMax,
    required this.gamma,
    required this.curvePoints,
    required this.showGammaHandle,
    required this.measuredMin,
    required this.measuredMax,
    required this.manual,
    required this.trackColor,
    required this.barColor,
    required this.outsideShade,
    required this.accentColor,
    required this.minHandleColor,
    required this.mutedColor,
    required this.labelStyle,
  });

  final List<double> bins;
  final double histMaxD;
  final double axisMinD;
  final double axisMaxD;
  final double dMin;
  final double dMax;
  final double gamma;
  final List<List<double>>? curvePoints;
  final bool showGammaHandle;
  final double? measuredMin;
  final double? measuredMax;
  final bool manual;
  final Color trackColor;
  final Color barColor;
  final Color outsideShade;
  final Color accentColor;
  final Color minHandleColor;
  final Color mutedColor;
  final TextStyle labelStyle;

  double _x(double d, double w) =>
      ((d - axisMinD) / math.max(axisMaxD - axisMinD, 0.5)).clamp(0.0, 1.0) * w;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    const plotTop = 4.0;
    const plotH = 34.0;
    const plotBottom = plotTop + plotH;

    final plotRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(0, plotTop, w, plotH),
      const Radius.circular(4),
    );
    canvas.drawRRect(plotRect, Paint()..color = trackColor);

    canvas.save();
    canvas.clipRRect(plotRect);

    // Subtle vertical density grid at 0.5 D (narrow span) or 1.0 D (wide span).
    final span = math.max(axisMaxD - axisMinD, 0.5);
    final gridStep = span <= 2.5 ? 0.5 : 1.0;
    final gridPaint = Paint()
      ..color = mutedColor.withValues(alpha: 0.22)
      ..strokeWidth = 1;
    final firstGrid = (axisMinD / gridStep).ceil() * gridStep;
    for (var d = firstGrid; d < axisMaxD - 0.05; d += gridStep) {
      if (d <= axisMinD + 0.05) continue;
      final gx = _x(d, w);
      final isZero = d.abs() < 0.01;
      canvas.drawLine(
        Offset(gx, plotTop),
        Offset(gx, plotBottom),
        isZero
            ? (Paint()
              ..color = mutedColor.withValues(alpha: 0.48)
              ..strokeWidth = 1.2)
            : gridPaint,
      );
    }

    // Draw 48-bin density histogram silhouette (starting at clear film base 0.0 D).
    if (bins.isNotEmpty) {
      final path = Path()..moveTo(_x(0.0, w), plotBottom);
      final binSpanD = histMaxD / bins.length;
      for (var i = 0; i < bins.length; i++) {
        final cx = _x((i + 0.5) * binSpanD, w);
        final h = math.pow(bins[i], 0.65).toDouble() * (plotH - 4.0);
        path.lineTo(cx, plotBottom - h);
      }
      path
        ..lineTo(_x(histMaxD, w), plotBottom)
        ..close();
      canvas.drawPath(path, Paint()..color = barColor);
    }

    final xMin = _x(dMin, w);
    final xMax = _x(dMax, w);

    // Dim areas outside the active [Dmin, Dmax] window when manual window is active.
    if (manual) {
      final shadePaint = Paint()..color = outsideShade;
      if (xMin > 0) {
        canvas.drawRect(Rect.fromLTRB(0, plotTop, xMin, plotBottom), shadePaint);
      }
      if (xMax < w) {
        canvas.drawRect(Rect.fromLTRB(xMax, plotTop, w, plotBottom), shadePaint);
      }
      canvas.drawRect(
        Rect.fromLTRB(xMin, plotTop, xMax, plotTop + 2),
        Paint()..color = accentColor.withValues(alpha: 0.7),
      );
    }

    // Tone Curve / gamma transfer overlay across [xMin, xMax].
    if (xMax - xMin > 8.0) {
      const steps = 32;
      final curve = Path();
      final pts = curvePoints;
      final curveActive = pts != null && !isIdentityCurve(pts);
      final slopes = curveActive ? toneCurveSlopes(pts) : null;
      final gammaActive = (gamma - 1.0).abs() >= 0.005;
      final shaped = curveActive || gammaActive;
      for (var i = 0; i <= steps; i++) {
        final u = i / steps;
        var v = _shapeGamma(u, gamma);
        if (curveActive && slopes != null) {
          v = evaluateToneCurve(pts, slopes, v);
        }
        final x = xMin + u * (xMax - xMin);
        final y = (plotBottom - 1.5) - v.clamp(0.0, 1.0) * (plotH - 3.0);
        if (i == 0) {
          curve.moveTo(x, y);
        } else {
          curve.lineTo(x, y);
        }
      }
      canvas.drawPath(
        curve,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = (shaped ? accentColor : mutedColor)
              .withValues(alpha: shaped ? 0.85 : 0.42)
          ..strokeWidth = shaped ? 1.6 : 1.1,
      );
    }
    canvas.restore();

    // Subtle measured p01 / p99 ticks along the bottom border of the plot.
    final tickPaint = Paint()
      ..color = mutedColor.withValues(alpha: 0.65)
      ..strokeWidth = 1.2;
    if (measuredMin != null) {
      final tx = _x(measuredMin!, w);
      canvas.drawLine(Offset(tx, plotBottom - 4), Offset(tx, plotBottom + 2), tickPaint);
    }
    if (measuredMax != null) {
      final tx = _x(measuredMax!, w);
      canvas.drawLine(Offset(tx, plotBottom - 4), Offset(tx, plotBottom + 2), tickPaint);
    }

    // Draw draggable Dmin (left), Gamma (center diamond), and Dmax (right) handles.
    void drawHandle(double x, Color color) {
      final clampedX = x.clamp(1.5, math.max(1.5, w - 1.5)).toDouble();
      canvas.drawLine(
        Offset(clampedX, plotTop - 1),
        Offset(clampedX, plotBottom + 1),
        Paint()
          ..color = color
          ..strokeWidth = manual ? 2.0 : 1.4,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(center: Offset(clampedX, plotTop + 3), width: 7, height: 7),
          const Radius.circular(2),
        ),
        Paint()..color = color,
      );
    }

    if (showGammaHandle && xMax - xMin >= 24.0) {
      final midFrac = math.pow(0.5, gamma.clamp(0.4, 2.5)).toDouble();
      final xMid = (xMin + midFrac * (xMax - xMin)).clamp(4.0, math.max(4.0, w - 4.0)).toDouble();
      final gammaActive = (gamma - 1.0).abs() >= 0.005;
      final midColor = gammaActive ? accentColor : mutedColor.withValues(alpha: 0.85);
      canvas.drawLine(
        Offset(xMid, plotTop + 3),
        Offset(xMid, plotBottom + 1),
        Paint()
          ..color = midColor.withValues(alpha: 0.55)
          ..strokeWidth = 1.1,
      );
      final cy = plotBottom - 3.5;
      final diamond = Path()
        ..moveTo(xMid, cy - 4.0)
        ..lineTo(xMid + 4.0, cy)
        ..lineTo(xMid, cy + 4.0)
        ..lineTo(xMid - 4.0, cy)
        ..close();
      canvas.drawPath(diamond, Paint()..color = midColor);
    }

    drawHandle(xMin, manual ? minHandleColor : mutedColor.withValues(alpha: 0.75));
    drawHandle(xMax, manual ? accentColor : mutedColor.withValues(alpha: 0.75));

    // Axis ticks spanning axisMinD..axisMaxD.
    const labelY = plotBottom + 4.0;
    void paintLabel(String text, double x, {double align = 0.5}) {
      final tp = TextPainter(
        text: TextSpan(text: text, style: labelStyle),
        textDirection: TextDirection.ltr,
      )..layout();
      final dx = (x - tp.width * align).clamp(0.0, math.max(0.0, w - tp.width)).toDouble();
      tp.paint(canvas, Offset(dx, labelY));
    }

    paintLabel(axisMinD.toStringAsFixed(1), 0, align: 0.0);
    for (var d = firstGrid; d <= axisMaxD - gridStep * 0.45; d += gridStep) {
      if (d <= axisMinD + gridStep * 0.45) continue;
      paintLabel(d.abs() < 0.01 ? '0.0' : d.toStringAsFixed(1), _x(d, w), align: 0.5);
    }
    paintLabel('${axisMaxD.toStringAsFixed(1)} D', w, align: 1.0);
  }

  @override
  bool shouldRepaint(_DensityWindowPainter old) =>
      old.bins != bins ||
      old.dMin != dMin ||
      old.dMax != dMax ||
      old.gamma != gamma ||
      old.curvePoints != curvePoints ||
      old.showGammaHandle != showGammaHandle ||
      old.manual != manual ||
      old.measuredMin != measuredMin ||
      old.measuredMax != measuredMax ||
      old.axisMinD != axisMinD ||
      old.axisMaxD != axisMaxD;
}
