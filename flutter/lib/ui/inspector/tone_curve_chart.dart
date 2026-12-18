// The inspector's tone curve, above its heading: how the edit's film, output medium and grade
// carry each input tone, per channel, over the developed picture's tones, which follow the edit
// as the curve does.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../../model/histogram.dart' show smoothHistogram;
import '../../model/tone_curve.dart';
import '../theme/theme.dart';
import '../workspace/histogram_panel.dart' show histogramColors;

class ToneCurveChart extends StatefulWidget {
  const ToneCurveChart({super.key, required this.editor, this.padding = EdgeInsets.zero});
  final EditorModel editor;

  /// Around the chart while it is drawn; it takes no room while it has no curve.
  final EdgeInsets padding;

  @override
  State<ToneCurveChart> createState() => _ToneCurveChartState();
}

class _ToneCurveChartState extends State<ToneCurveChart> {
  // The curve, and the editor for the picture's tones as the renderer measures them.
  late Listenable _changes;

  @override
  void initState() {
    super.initState();
    _watch();
  }

  @override
  void didUpdateWidget(ToneCurveChart old) {
    super.didUpdateWidget(old);
    if (identical(old.editor, widget.editor)) return;
    old.editor.toneCurve.chart(false);
    _watch();
  }

  void _watch() {
    final editor = widget.editor;
    _changes = Listenable.merge([editor.toneCurve, editor]);
    // While the chart is shown the renderer measures the developed picture for it.
    editor.toneCurve.chart(true);
  }

  @override
  void dispose() {
    widget.editor.toneCurve.chart(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: _changes,
        builder: (context, _) {
          final editor = widget.editor;
          final curve = (editor.toneCurve..follow()).curve;
          if (curve == null) return const SizedBox.shrink();
          final palette = Palette.of(context);
          return Padding(
            padding: widget.padding,
            child: Semantics(
              label: 'Tone curve',
              value: _description(curve),
              child: Container(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                decoration: BoxDecoration(
                  color: palette.page,
                  borderRadius: BorderRadius.circular(Metrics.radius),
                  border: Border.all(color: palette.gray300.withValues(alpha: 0.45)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(children: [
                      Text(
                        'Tone Curve',
                        style: editorText(context, size: TextSizes.caption, weight: FontWeight.w600),
                      ),
                      const Spacer(),
                      Text(
                        '${(curve.green.first * 255).round()} – ${(curve.green.last * 255).round()}',
                        style: editorText(
                          context,
                          size: TextSizes.caption,
                          color: palette.muted,
                          weight: FontWeight.w600,
                        ),
                      ),
                    ]),
                    const SizedBox(height: 6),
                    AspectRatio(
                      aspectRatio: 260 / 138,
                      child: RepaintBoundary(
                        child: CustomPaint(
                          painter: ToneCurvePainter(
                            curve: curve,
                            tones: editor.histogram?.sdrLuma,
                            palette: palette,
                            colors: histogramColors(palette.dark),
                            labelStyle: editorText(context, size: 8, color: palette.muted),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );

  /// Where black and white land, for a reader that cannot see the chart.
  static String _description(ToneCurveData curve) {
    String code(double v) => '${(v * 255).round()}';
    return 'Black prints at ${code(curve.green.first)}, white at ${code(curve.green.last)}';
  }
}

class ToneCurvePainter extends CustomPainter {
  ToneCurvePainter({
    required this.curve,
    required this.tones,
    required this.palette,
    required this.colors,
    required this.labelStyle,
  });

  final ToneCurveData curve;

  /// The developed picture's pixels at each code, by luma; null until they are measured.
  final Uint32List? tones;
  final Palette palette;
  final Map<String, Color> colors;
  final TextStyle labelStyle;

  @override
  void paint(Canvas canvas, Size size) {
    const barThick = 3.5;
    const barGap = 2.5;
    final plot = Rect.fromLTRB(
      barThick + barGap,
      2.0,
      size.width - 2.0,
      size.height - barThick - barGap,
    );
    if (plot.width <= 4 || plot.height <= 4) return;

    double xOf(double u) => plot.left + u.clamp(0.0, 1.0) * plot.width;
    double yOf(double v) => plot.bottom - v.clamp(0.0, 1.0) * plot.height;

    // 1. Tonal gradient ramps along bottom (input) and left (output), matching NegativeToneCurveEditor.
    final bottomBar = Rect.fromLTWH(plot.left, plot.bottom + barGap, plot.width, barThick);
    canvas.drawRRect(
      RRect.fromRectAndRadius(bottomBar, const Radius.circular(1.5)),
      Paint()
        ..shader = const LinearGradient(
          colors: [Color(0xFF181818), Color(0xFFE6E6E6)],
        ).createShader(bottomBar),
    );
    final leftBar = Rect.fromLTWH(plot.left - barThick - barGap, plot.top, barThick, plot.height);
    canvas.drawRRect(
      RRect.fromRectAndRadius(leftBar, const Radius.circular(1.5)),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Color(0xFF181818), Color(0xFFE6E6E6)],
        ).createShader(leftBar),
    );

    final plotRRect = RRect.fromRectAndRadius(plot, const Radius.circular(4));
    canvas.drawRRect(plotRRect, Paint()..color = palette.gray300.withValues(alpha: 0.16));

    canvas.save();
    canvas.clipRRect(plotRRect);

    // 2. Smooth luminance histogram silhouette using the negative-style 0.65 gamma compression.
    final counts = smoothHistogram(tones ?? const <int>[]);
    final peak = counts.fold<double>(0, (m, v) => math.max(m, v.toDouble()));
    if (peak > 0 && counts.length > 1) {
      final fill = Path()..moveTo(plot.left, plot.bottom);
      final denom = (counts.length - 1).toDouble();
      for (var i = 0; i < counts.length; i++) {
        final x = xOf(i / denom);
        final h = math.pow(counts[i] / peak, 0.65).toDouble() * plot.height * 0.82;
        fill.lineTo(x, plot.bottom - h);
      }
      fill
        ..lineTo(plot.right, plot.bottom)
        ..close();
      canvas.drawPath(fill, Paint()..color = palette.gray700.withValues(alpha: 0.28));
    }

    // 3. 4x4 grid with subtle center crosshair + dashed diagonal identity line.
    final gridFine = Paint()
      ..color = palette.border.withValues(alpha: 0.45)
      ..strokeWidth = 0.8;
    final gridMid = Paint()
      ..color = palette.border.withValues(alpha: 0.85)
      ..strokeWidth = 1.0;
    for (var q = 1; q <= 3; q++) {
      final frac = q / 4.0;
      final paint = q == 2 ? gridMid : gridFine;
      final gx = xOf(frac);
      final gy = yOf(frac);
      canvas.drawLine(Offset(gx, plot.top), Offset(gx, plot.bottom), paint);
      canvas.drawLine(Offset(plot.left, gy), Offset(plot.right, gy), paint);
    }

    final diagPaint = Paint()
      ..color = palette.muted.withValues(alpha: 0.36)
      ..strokeWidth = 1.0;
    const dashes = 26;
    for (var i = 0; i < dashes; i += 2) {
      final t0 = i / dashes;
      final t1 = math.min((i + 1) / dashes, 1.0);
      canvas.drawLine(Offset(xOf(t0), yOf(t0)), Offset(xOf(t1), yOf(t1)), diagPaint);
    }

    // 4. Per-channel film response curves.
    for (final (values, name) in [
      (curve.red, 'red'),
      (curve.green, 'green'),
      (curve.blue, 'blue'),
    ]) {
      final path = Path()..moveTo(xOf(0), yOf(values[0]));
      final denom = (values.length - 1).toDouble();
      for (var i = 1; i < values.length; i++) {
        path.lineTo(xOf(i / denom), yOf(values[i]));
      }
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = colors[name]!
          ..strokeWidth = 1.5
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
    }

    canvas.restore();
  }

  @override
  bool shouldRepaint(ToneCurvePainter old) =>
      !identical(old.curve, curve) ||
      !identical(old.tones, tones) ||
      old.palette != palette ||
      old.colors != colors;
}
