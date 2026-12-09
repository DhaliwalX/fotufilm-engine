// Live explanatory darkroom visuals for scanned negative conversion:
// 1. FilmBaseAnchorVisual — shows the sampled anchor swatch, backlight->film base subtraction,
//    clipped-lamp warning, and optical base densities (D).
// 2. FlareMaskVisual — shows whether the opaque film holder was detected (green dot only when
//    auto-measuring it) and exact R/G/B flare % (1 decimal, matching sliders).
// 3. CrossoverCurveVisual — live before-vs-after R-G & B-G colour residual curves along neutral
//    grey, showing convergence on 0, shadow/neutral markers, and truthful lock/clamped/rejected
//    diagnostics.
// 4. TimingMeterVisual — negative tonal zone bar (-4..+5 EV) with exact stop-aligned axis ticks
//    (-4, Mid at 44.4%, +2.3 at 70.2%, +5 EV) and the active print white anchor pin.
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../kit/help.dart';
import '../theme/theme.dart';

const _kRed = Color(0xFFE05A4F);
const _kGreen = Color(0xFF4FB86A);
const _kBlue = Color(0xFF4D94F0);
const _kAmber = Color(0xFFD99438);

/// Tone-maps a linear Rec. 2020/display RGB triplet into a legible sRGB swatch colour.
Color _swatchColor(List? rgb, {Color fallback = const Color(0xFF777777)}) {
  if (rgb == null || rgb.length < 3) return fallback;
  final r = (rgb[0] as num?)?.toDouble() ?? 0;
  final g = (rgb[1] as num?)?.toDouble() ?? 0;
  final b = (rgb[2] as num?)?.toDouble() ?? 0;
  final peak = math.max(r, math.max(g, b));
  if (!peak.isFinite || peak <= 1e-6) return fallback;
  // Normalize brightness so very dim or >1 linear scans still show their true chromaticity cleanly.
  final scale = peak > 0.95 ? 0.92 / peak : (peak < 0.25 ? 0.65 / peak : 1.0);
  int enc(double v) {
    final c = (v * scale).clamp(0.0, 1.0);
    final srgb = c <= 0.0031308 ? 12.92 * c : 1.055 * math.pow(c, 1.0 / 2.4) - 0.055;
    return (srgb.clamp(0.0, 1.0) * 255).round();
  }
  return Color.fromARGB(255, enc(r), enc(g), enc(b));
}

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

/// Visual explanation of the Clear Film / Backlight anchor and orange-mask optical base density.
class FilmBaseAnchorVisual extends StatelessWidget {
  const FilmBaseAnchorVisual({
    super.key,
    required this.anchor,
    required this.sampled,
    this.diagnostics,
  });

  /// `'filmBase'` or `'backlight'`.
  final String anchor;
  final bool sampled;
  final Map? diagnostics;

  static const _anchorDetail =
      'Clear Film measures unexposed film base directly on a rebate or gap between frames—best '
      'for expired or fogged rolls whose real base tint differs from fresh film. '
      'Backlight measures bare unobstructed lamp light (an empty carrier or sprocket hole) and '
      'subtracts the chosen film\'s standard orange mask automatically. Avoid sensor-clipped '
      'lamp highlights. The R, G, and B bars show base optical density (0–1.2 D).';

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final isBacklight = anchor == 'backlight';
    final diag = diagnostics;
    if (diag == null) {
      return _emptyCard(
        context,
        title: isBacklight ? 'Backlight' : 'Clear Film',
        message: 'Waiting for scan reading…',
        detail: _anchorDetail,
      );
    }

    final anchorRGB = diag['anchorRGB'] as List?;
    final effBorder = diag['effectiveBorder'] as List?;
    final clipped = diag['anchorClipped'] == true;
    final showSubtract = isBacklight && sampled;
    final anchorSwatch = _swatchColor(anchorRGB);
    final baseSwatch = _swatchColor(effBorder);

    // Prefer true optical base densities (D, 0..1.2 scale) when emitted by the engine.
    final rawDensities = diag['baseDensities'] as List?;
    List<double>? densities;
    if (rawDensities != null && rawDensities.length == 3) {
      densities = [for (final v in rawDensities) ((v as num?)?.toDouble() ?? 0).clamp(0.0, 3.0)];
    }

    // Fallback relative transmission bars if legacy diagnostics lack baseDensities.
    List<double>? fallbackRatios;
    if (densities == null && effBorder != null && effBorder.length == 3) {
      final vals = [for (final v in effBorder) ((v as num?)?.toDouble() ?? 0).clamp(0.0, 1e9)];
      final peak = vals.reduce(math.max);
      if (peak > 1e-6) fallbackRatios = [for (final v in vals) (v / peak).clamp(0.05, 1.0)];
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: palette.page,
        borderRadius: BorderRadius.circular(Metrics.radius),
        border: Border.all(
          color: clipped ? _kAmber.withValues(alpha: 0.7) : palette.gray300.withValues(alpha: 0.45),
        ),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          _SwatchChip(
            color: anchorSwatch,
            title: showSubtract ? 'Backlight' : (sampled ? 'Sampled Base' : 'Est. Base'),
          ),
          if (showSubtract) ...[
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Column(children: [
                  Text('− mask',
                      style: editorText(context, size: TextSizes.caption, color: palette.muted)),
                  const SizedBox(height: 2),
                  Container(height: 1.5, color: palette.border),
                ]),
              ),
            ),
            _SwatchChip(color: baseSwatch, title: 'Base'),
          ] else
            const Spacer(),
          if (clipped) ...[
            const SizedBox(width: 6),
            _StatusBadge(label: 'Clipped', color: _kAmber),
          ] else if (isBacklight && !sampled) ...[
            const SizedBox(width: 6),
            _StatusBadge(label: 'Pick lamp', color: palette.muted, fill: palette.gray100),
          ],
          const SizedBox(width: 4),
          const HelpButton(detail: _anchorDetail, size: 13),
        ]),
        if (densities != null) ...[
          const SizedBox(height: 7),
          _MiniRgbDensityBars(densities: densities),
        ] else if (fallbackRatios != null) ...[
          const SizedBox(height: 7),
          _MiniRgbBars(values: fallbackRatios),
        ],
      ]),
    );
  }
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

class _SwatchChip extends StatelessWidget {
  const _SwatchChip({required this.color, required this.title});
  final Color color;
  final String title;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Container(
        width: 24,
        height: 24,
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(5),
          border: Border.all(color: palette.border),
        ),
      ),
      const SizedBox(width: 6),
      Text(title, style: editorText(context, size: TextSizes.caption, weight: FontWeight.w500)),
    ]);
  }
}

class _MiniRgbDensityBars extends StatelessWidget {
  const _MiniRgbDensityBars({required this.densities});
  final List<double> densities;

  @override
  Widget build(BuildContext context) {
    const colors = [_kRed, _kGreen, _kBlue];
    const labels = ['R', 'G', 'B'];
    final palette = Palette.of(context);
    return Row(children: [
      for (var i = 0; i < 3; i++) ...[
        if (i > 0) const SizedBox(width: 8),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              Text(labels[i],
                  style: editorText(context, size: TextSizes.caption, color: colors[i], weight: FontWeight.w600)),
              Text('${densities[i].toStringAsFixed(2)} D',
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
                    widthFactor: (densities[i] / 1.2).clamp(0.04, 1.0),
                    child: ColoredBox(color: colors[i]),
                  ),
                ]),
              ),
            ),
          ]),
        ),
      ],
    ]);
  }
}

class _MiniRgbBars extends StatelessWidget {
  const _MiniRgbBars({required this.values});
  final List<double> values;

  @override
  Widget build(BuildContext context) {
    const colors = [_kRed, _kGreen, _kBlue];
    const labels = ['R', 'G', 'B'];
    final palette = Palette.of(context);
    return Row(children: [
      for (var i = 0; i < 3; i++) ...[
        if (i > 0) const SizedBox(width: 6),
        Text(labels[i], style: editorText(context, size: TextSizes.caption, color: palette.muted)),
        const SizedBox(width: 3),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: SizedBox(
              height: 5,
              child: Stack(fit: StackFit.expand, children: [
                ColoredBox(color: palette.gray300.withValues(alpha: 0.4)),
                FractionallySizedBox(
                  alignment: Alignment.centerLeft,
                  widthFactor: values[i].clamp(0.0, 1.0),
                  child: ColoredBox(color: colors[i]),
                ),
              ]),
            ),
          ),
        ),
      ],
    ]);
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
