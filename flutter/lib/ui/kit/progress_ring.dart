// A ring that fills with how far something has come, or turns while that is not known.
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'spring.dart';

/// A small ring filled to `value`, or a turning arc while the amount is unknown (null).
class ProgressRing extends StatelessWidget {
  const ProgressRing({super.key, this.value, this.size = 16});
  final double? value;
  final double size;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    Widget ring(double? value, double turn) => CustomPaint(
          size: Size.square(size),
          painter: _Ring(value: value, turn: turn, track: palette.gray300, fill: palette.accent),
        );
    final value = this.value;
    return value == null
        ? SpringLoop(builder: (context, turns, _) => ring(null, turns))
        : SpringBuilder(value: value, builder: (context, value, _) => ring(value, 0));
  }
}

class _Ring extends CustomPainter {
  _Ring({required this.value, required this.turn, required this.track, required this.fill});
  final double? value;
  final double turn;
  final Color track, fill;

  @override
  void paint(Canvas canvas, Size size) {
    const stroke = 2.0;
    final rect = (Offset.zero & size).deflate(stroke / 2);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect, 0, 2 * math.pi, false, paint..color = track);
    final value = this.value;
    final (start, sweep) = value == null
        ? (2 * math.pi * turn - math.pi / 2, math.pi / 2)
        : (-math.pi / 2, 2 * math.pi * value.clamp(0.02, 1.0));
    canvas.drawArc(rect, start, sweep, false, paint..color = fill);
  }

  @override
  bool shouldRepaint(_Ring old) =>
      old.value != value || old.turn != turn || old.track != track || old.fill != fill;
}
