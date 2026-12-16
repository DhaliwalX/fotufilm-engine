// Live explanatory darkroom visuals for scanned negative conversion:
// 1. FlareMaskVisual — shows whether the opaque film holder was detected (green dot only when
//    auto-measuring it) and exact R/G/B flare % (1 decimal, matching sliders).
// 2. CrossoverCurveVisual — live before-vs-after R-G & B-G colour residual curves along neutral
//    grey, showing convergence on 0, shadow/neutral markers, and truthful lock/clamped/rejected
//    diagnostics.
// 3. TimingMeterVisual — negative tonal zone bar (-4..+5 EV) with exact stop-aligned axis ticks
//    (-4, Mid at 44.4%, +2.3 at 70.2%, +5 EV) and the active print white anchor pin.
// 4. DensityWindowVisual — interactive net-density histogram with draggable Dmin and Dmax
//    handles plus a live Tone Curve / gamma overlay.
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../model/negative_document.dart';
import '../kit/help.dart';
import '../theme/theme.dart';

const _kRed = Color(0xFFE05A4F);
const _kGreen = Color(0xFF4FB86A);
const _kBlue = Color(0xFF4D94F0);
const _kAmber = Color(0xFFD99438);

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

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.label, required this.color, this.fill});
  final String label;
  final Color color;
  final Color? fill;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: fill ?? color.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: editorText(context, size: TextSizes.caption, color: color, weight: FontWeight.w600),
      ),
    );
  }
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

/// Live before-vs-after R-G & B-G colour residual chart along neutral grey (shadows to highlights),
/// with truthful 2-point crossover lock/clamped/rejected badges and Shadow (●) / Neutral (○) pins.
class CrossoverCurveVisual extends StatelessWidget {
  const CrossoverCurveVisual({
    super.key,
    required this.redSlope,
    required this.blueSlope,
    required this.balanceStrength,
    required this.balanceMode,
    required this.hasNeutral,
    required this.hasShadowNeutral,
    this.diagnostics,
  });

  final double redSlope;
  final double blueSlope;
  final double balanceStrength;
  final String balanceMode;
  final bool hasNeutral;
  final bool hasShadowNeutral;
  final Map? diagnostics;

  static const _curveDetail =
      'Red (R−G) and Blue (B−G) colour residuals along a neutral grey wedge from shadows (left) to '
      'highlights (right). Faint dashed lines show the scan before balancing; bold solid lines show '
      'the result after—lines converging onto the dashed 0 centerline mean neutral greys from '
      'shadow to highlight. Pick a bright Neutral (○) and dark Shadow Neutral (●) at least 0.20 D '
      'apart to remove shadow/highlight crossover. Lowering Balance Strength keeps scene warmth '
      'without re-introducing crossover tilt.';

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final diag = diagnostics;
    if (diag == null) {
      return _emptyCard(
        context,
        title: balanceMode == 'none' ? 'Unbalanced' : 'Colour Balance',
        message: 'Waiting for balance reading…',
        detail: _curveDetail,
      );
    }

    final locked = diag['crossoverLocked'] == true;
    final clamped = diag['crossoverClamped'] == true;
    final rejected = diag['crossoverRejected'] as String?;
    final gains = (diag['gains'] as List?)?.map((v) => (v as num).toDouble()).toList() ??
        [redSlope, 1.0, blueSlope];
    final rawRes = _parseResidualPair(diag['rawResiduals'] as List?);
    final corrRes = _parseResidualPair(diag['correctedResiduals'] as List?) ??
        _fallbackResidualsFromCurves(diag['curveSamples'] as List?);
    final neutralD = _greenOf(diag['neutralDensity'] as List?);
    final shadowD = _greenOf(diag['shadowNeutralDensity'] as List?);

    String status;
    if (balanceMode == 'none') {
      status = 'Unbalanced';
    } else if (locked && clamped) {
      status = '2-pt Clamped';
    } else if (locked) {
      status = '2-pt Crossover';
    } else if (rejected == 'tooThin') {
      status = 'Shadow too thin';
    } else if (rejected == 'tooClose') {
      status = 'Pick wider tones';
    } else if (balanceStrength < 0.995) {
      status = '${(balanceStrength * 100).round()}% Balanced';
    } else {
      status = hasNeutral ? 'Picked Neutral' : (balanceMode == 'roll' ? 'Roll Balance' : 'Frame Balance');
    }

    String slopeSummary() {
      if (rejected == 'tooThin' || rejected == 'tooClose') return 'Needs 2 tones';
      final rPct = ((gains[0] - 1.0) * 100).round();
      final bPct = ((gains[2] - 1.0) * 100).round();
      if (rPct == 0 && bPct == 0) return 'Neutral';
      final rs = rPct >= 0 ? '+$rPct%' : '$rPct%';
      final bs = bPct >= 0 ? '+$bPct%' : '$bPct%';
      return 'R $rs · B $bs';
    }

    final Color badgeColor;
    final Color badgeFill;
    if (locked && !clamped) {
      badgeColor = _kGreen;
      badgeFill = _kGreen.withValues(alpha: 0.18);
    } else if ((locked && clamped) || rejected != null) {
      badgeColor = _kAmber;
      badgeFill = _kAmber.withValues(alpha: 0.18);
    } else {
      badgeColor = palette.muted;
      badgeFill = palette.gray100;
    }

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
                child: Text(status,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: editorText(context, size: TextSizes.caption, weight: FontWeight.w600)),
              ),
              const HelpButton(detail: _curveDetail, size: 13),
            ]),
          ),
          const SizedBox(width: 6),
          _StatusBadge(label: slopeSummary(), color: badgeColor, fill: badgeFill),
        ]),
        const SizedBox(height: 6),
        SizedBox(
          height: 92,
          child: CustomPaint(
            painter: _CrossoverResidualPainter(
              rawResiduals: rawRes,
              correctedResiduals: corrRes,
              neutralGreen: neutralD,
              shadowGreen: shadowD,
              gridColor: palette.gray300.withValues(alpha: 0.45),
              refColor: palette.muted.withValues(alpha: 0.65),
              markerFill: palette.panel,
              labelStyle: editorText(context, size: 9, color: palette.muted),
            ),
          ),
        ),
        const SizedBox(height: 4),
        Row(children: [
          Expanded(
            child: Text('Shadows',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: editorText(context, size: 9.5, color: palette.muted)),
          ),
          Expanded(
            child: Text('0 = Neutral',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: editorText(context, size: 9.5, color: palette.muted)),
          ),
          Expanded(
            child: Text('Highlights',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
                style: editorText(context, size: 9.5, color: palette.muted)),
          ),
        ]),
      ]),
    );
  }

  static double? _greenOf(List? v) =>
      v != null && v.length >= 2 && v[1] is num ? (v[1] as num).toDouble() : null;

  static List<List<double>>? _parseResidualPair(List? raw) {
    if (raw == null || raw.length != 2) return null;
    final parsed = <List<double>>[];
    for (final ch in raw) {
      if (ch is! List || ch.length < 2) return null;
      parsed.add([for (final v in ch) (v as num).toDouble()]);
    }
    return parsed;
  }

  static List<List<double>> _fallbackResidualsFromCurves(List? curves) {
    if (curves != null && curves.length == 3) {
      final r = curves[0], g = curves[1], b = curves[2];
      if (r is List && g is List && b is List && r.length == g.length && b.length == g.length && g.length >= 2) {
        return [
          [for (var i = 0; i < g.length; i++) (r[i] as num).toDouble() - (g[i] as num).toDouble()],
          [for (var i = 0; i < g.length; i++) (b[i] as num).toDouble() - (g[i] as num).toDouble()],
        ];
      }
    }
    return [List<double>.filled(17, 0.0), List<double>.filled(17, 0.0)];
  }
}

class _CrossoverResidualPainter extends CustomPainter {
  _CrossoverResidualPainter({
    required this.rawResiduals,
    required this.correctedResiduals,
    required this.neutralGreen,
    required this.shadowGreen,
    required this.gridColor,
    required this.refColor,
    required this.markerFill,
    required this.labelStyle,
  });

  final List<List<double>>? rawResiduals;
  final List<List<double>> correctedResiduals;
  final double? neutralGreen;
  final double? shadowGreen;
  final Color gridColor;
  final Color refColor;
  final Color markerFill;
  final TextStyle labelStyle;

  static const double _maxD = 1.8;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final midY = h * 0.5;
    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 1;

    // 4 vertical tonal divisions + upper/lower half-scale reference lines.
    for (var i = 1; i < 4; i++) {
      final gx = w * i / 4;
      canvas.drawLine(Offset(gx, 0), Offset(gx, h), gridPaint);
    }
    canvas.drawLine(Offset(0, h * 0.25), Offset(w, h * 0.25), gridPaint);
    canvas.drawLine(Offset(0, h * 0.75), Offset(w, h * 0.75), gridPaint);

    // Dashed 0 = Neutral grey centerline.
    final dashPaint = Paint()
      ..color = refColor
      ..strokeWidth = 1.1;
    const dashes = 22;
    for (var i = 0; i < dashes; i += 2) {
      final x0 = w * i / dashes;
      final x1 = w * math.min(i + 1, dashes) / dashes;
      canvas.drawLine(Offset(x0, midY), Offset(x1, midY), dashPaint);
    }

    // Dynamic symmetric vertical range so subtle casts remain legible and large ones don't clip.
    var peak = 0.0;
    void scan(List<List<double>>? pair) {
      if (pair == null) return;
      for (final ch in pair) {
        for (final v in ch) {
          if (v.isFinite) peak = math.max(peak, v.abs());
        }
      }
    }
    scan(rawResiduals);
    scan(correctedResiduals);
    final maxAbs = math.max(0.28, math.min(peak * 1.18, 0.85));

    double yFor(double residual) {
      final norm = (residual / maxAbs).clamp(-1.0, 1.0);
      return midY - norm * (h * 0.44);
    }

    const colors = [_kRed, _kBlue];

    // Faint dashed "before" residuals (original scan cast + crossover).
    if (rawResiduals != null) {
      for (var c = 0; c < 2; c++) {
        final pts = rawResiduals![c];
        final paint = Paint()
          ..color = colors[c].withValues(alpha: 0.36)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.3
          ..strokeCap = StrokeCap.round;
        for (var i = 0; i < pts.length - 1; i++) {
          if (i.isOdd) continue;
          final x0 = w * i / (pts.length - 1);
          final y0 = yFor(pts[i]);
          final x1 = w * (i + 1) / (pts.length - 1);
          final y1 = yFor(pts[i + 1]);
          canvas.drawLine(Offset(x0, y0), Offset(x1, y1), paint);
        }
      }
    }

    // Bold solid "after" residuals (showing convergence onto 0).
    for (var c = 0; c < 2; c++) {
      final pts = correctedResiduals[c];
      final path = Path();
      for (var i = 0; i < pts.length; i++) {
        final x = w * i / (pts.length - 1);
        final y = yFor(pts[i]);
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      canvas.drawPath(
        path,
        Paint()
          ..color = colors[c].withValues(alpha: 0.94)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
    }

    // Subtle ±D scale readout at top-left.
    final tp = TextPainter(
      text: TextSpan(text: '±${maxAbs.toStringAsFixed(2)} D', style: labelStyle),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, const Offset(3, 2));

    // Draw picked shadow neutral (●) and bright neutral (○) along the 0 neutral axis.
    void drawPin(double? d, bool filled) {
      if (d == null || !d.isFinite) return;
      final t = (d / _maxD).clamp(0.03, 0.97);
      final pos = Offset(w * t, midY);
      canvas.drawCircle(
        pos,
        4.5,
        Paint()..color = filled ? const Color(0xFFFFFFFF) : markerFill,
      );
      canvas.drawCircle(
        pos,
        4.5,
        Paint()
          ..color = const Color(0xFFFFFFFF)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6,
      );
    }

    drawPin(shadowGreen, true);
    drawPin(neutralGreen, false);
  }

  @override
  bool shouldRepaint(_CrossoverResidualPainter old) =>
      old.rawResiduals != rawResiduals ||
      old.correctedResiduals != correctedResiduals ||
      old.neutralGreen != neutralGreen ||
      old.shadowGreen != shadowGreen;
}

/// Visual negative tonal zone meter (-4..+5 EV) showing measured midtones, highlights, and
/// where the active Auto-Timing strategy anchors print diffuse white, with stop-accurate labels.
class TimingMeterVisual extends StatelessWidget {
  const TimingMeterVisual({
    super.key,
    required this.timing,
    this.diagnostics,
  });

  final String timing;
  final Map? diagnostics;

  static const _modeNames = {
    'standard': 'Standard',
    'highlights': 'Highlights',
    'night': 'Night',
    'fixed': 'Fixed',
  };

  static const _modeDetails = {
    'standard':
        'Standard: anchors print white on the frame\'s highlights unless they sit more than 4 stops '
        'over midtones (such as a lamp or window in a dim room), keeping ordinary scenes natural.',
    'highlights':
        'Protect Highlights: anchors strictly on the densest highlights to preserve bright skies, '
        'snow, and clouds.',
    'night':
        'Night / Low-Key: behaves like Standard for bright frames, but floors the print white '
        'anchor at diffuse white (+2.3 EV) so dark scenes stay rich instead of lifting to grey.',
    'fixed':
        'Fixed Exposure: locks +0.0 EV auto-timing across every frame—ideal for stitched panoramas '
        'and exposure series.',
  };

  static const _meterLegend =
      'The shaded bar spans the frame\'s Midtone (white dot) to its densest Highlights. '
      'The vertical tick marks diffuse white (+2.3 EV) and the blue pin shows the active Print '
      'White Anchor; the EV readout is the automatic print shift (+2.3 − anchor) applied before '
      'your Exposure slider.';

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final modeName = _modeNames[timing] ?? 'Standard';
    final helpText = '${_modeDetails[timing] ?? _modeDetails['standard']!}\n\n$_meterLegend';
    final diag = diagnostics;

    if (diag == null && timing != 'fixed') {
      return _emptyCard(
        context,
        title: 'Timing · $modeName',
        message: 'Waiting for tone reading…',
        detail: helpText,
      );
    }

    final mid = (diag?['midtoneStops'] as num?)?.toDouble();
    final hi = (diag?['highlightStops'] as num?)?.toDouble();
    final timed = (diag?['timedHighlightStops'] as num?)?.toDouble() ??
        (timing == 'fixed' ? 2.3219 : null);
    final rawShift = (timed != null) ? (2.3219 - timed) : null;
    final shift = (rawShift != null && rawShift.abs() < 0.05) ? 0.0 : rawShift;
    final shiftText = shift != null
        ? '${shift >= 0 ? '+' : ''}${shift.toStringAsFixed(1)} EV'
        : '—';

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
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
                child: Text('Timing · $modeName',
                    overflow: TextOverflow.ellipsis,
                    style: editorText(context, size: TextSizes.caption, weight: FontWeight.w600)),
              ),
              HelpButton(detail: helpText, size: 13),
            ]),
          ),
          const SizedBox(width: 6),
          Text(shiftText,
              style: editorText(context, size: TextSizes.caption, color: palette.accent, weight: FontWeight.w600)),
        ]),
        const SizedBox(height: 5),
        SizedBox(
          height: 44,
          child: CustomPaint(
            painter: _TimingMeterPainter(
              midStops: mid,
              hiStops: hi,
              timedStops: timed,
              trackColor: palette.gray300.withValues(alpha: 0.45),
              bandColor: palette.gray700.withValues(alpha: 0.55),
              pinColor: palette.accent,
              diffuseColor: palette.muted,
              labelStyle: editorText(context, size: TextSizes.caption, color: palette.muted),
            ),
          ),
        ),
      ]),
    );
  }
}

class _TimingMeterPainter extends CustomPainter {
  _TimingMeterPainter({
    required this.midStops,
    required this.hiStops,
    required this.timedStops,
    required this.trackColor,
    required this.bandColor,
    required this.pinColor,
    required this.diffuseColor,
    required this.labelStyle,
  });

  final double? midStops;
  final double? hiStops;
  final double? timedStops;
  final Color trackColor;
  final Color bandColor;
  final Color pinColor;
  final Color diffuseColor;
  final TextStyle labelStyle;

  static const double _minEv = -4.0;
  static const double _maxEv = 5.0;
  static const double _diffuseWhiteEv = 2.3219;

  double _x(double ev, double w) => ((ev - _minEv) / (_maxEv - _minEv)).clamp(0.0, 1.0) * w;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    const barTop = 10.0;
    const barH = 10.0;
    final barRect = RRect.fromRectAndRadius(Rect.fromLTWH(0, barTop, w, barH), const Radius.circular(4));
    canvas.drawRRect(barRect, Paint()..color = trackColor);

    // Stop ticks at integer EV values (-3..+4).
    final tickPaint = Paint()
      ..color = diffuseColor.withValues(alpha: 0.35)
      ..strokeWidth = 1;
    for (var ev = -3; ev <= 4; ev++) {
      final tx = _x(ev.toDouble(), w);
      canvas.drawLine(Offset(tx, barTop), Offset(tx, barTop + barH), tickPaint);
    }

    // Frame tonal span from midtone to dense highlights.
    if (midStops != null || hiStops != null) {
      final lo = _x(midStops ?? (hiStops! - 2.3), w);
      final hi = _x(hiStops ?? (midStops! + 2.3), w);
      final left = math.min(lo, hi);
      final width = math.max((hi - lo).abs(), 6.0);
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTWH(left, barTop, width, barH), const Radius.circular(4)),
        Paint()..color = bandColor,
      );
      if (midStops != null) {
        final mx = _x(midStops!, w);
        canvas.drawCircle(Offset(mx, barTop + barH / 2), 3.2, Paint()..color = const Color(0xFFFFFFFF));
      }
    }

    // Reference diffuse white marker (+2.32 EV at 70.24% width).
    final dwX = _x(_diffuseWhiteEv, w);
    canvas.drawLine(
      Offset(dwX, barTop - 2),
      Offset(dwX, barTop + barH + 3),
      Paint()
        ..color = diffuseColor
        ..strokeWidth = 1.2,
    );

    // Active Print White Anchor pin.
    if (timedStops != null) {
      final px = _x(timedStops!, w);
      final pinPaint = Paint()..color = pinColor;
      canvas.drawLine(Offset(px, 3), Offset(px, barTop + barH + 5), pinPaint..strokeWidth = 2.0);
      final tri = Path()
        ..moveTo(px, barTop - 1)
        ..lineTo(px - 4.5, 2)
        ..lineTo(px + 4.5, 2)
        ..close();
      canvas.drawPath(tri, Paint()..color = pinColor);
    }

    // Stop-accurate axis labels directly aligned to _x(ev, w):
    // -4 (0%), Mid (0 EV = 44.4%), +2.3 (+2.32 EV = 70.2%), +5 EV (100%).
    const labelY = barTop + barH + 8.0;
    void paintLabel(String text, double x, {double align = 0.5}) {
      final tp = TextPainter(
        text: TextSpan(text: text, style: labelStyle),
        textDirection: TextDirection.ltr,
      )..layout();
      final dx = (x - tp.width * align).clamp(0.0, math.max(0.0, w - tp.width)).toDouble();
      tp.paint(canvas, Offset(dx, labelY));
    }

    paintLabel('−4', 0, align: 0.0);
    paintLabel('Mid', _x(0.0, w), align: 0.5);
    paintLabel('+2.3', dwX, align: 0.5);
    paintLabel('+5 EV', w, align: 1.0);
  }

  @override
  bool shouldRepaint(_TimingMeterPainter old) =>
      old.midStops != midStops || old.hiStops != hiStops || old.timedStops != timedStops;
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
