// Spectrum's ProgressBar at size S: a thin rounded track, filled to `value`, or a segment going
// from end to end of it while the amount is unknown (null).
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'spring.dart';

class ProgressBar extends StatelessWidget {
  const ProgressBar({super.key, this.value});

  /// 0 to 1; null while indeterminate.
  final double? value;

  /// The segment's part of the track.
  static const _segment = .4;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final fill = ColoredBox(color: palette.gray800, child: const SizedBox.expand());
    Widget filled(double from, double part) => Align(
          alignment: Alignment(part >= 1 ? -1 : 2 * from / (1 - part) - 1, 0),
          child: FractionallySizedBox(widthFactor: part, child: fill),
        );
    final value = this.value;
    return SizedBox(
      height: 4,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(2),
        child: ColoredBox(
          color: palette.gray300,
          child: value == null
              ? SpringLoop(builder: (context, steps, _) {
                  final there = steps % 2;
                  return filled((there > 1 ? 2 - there : there) * (1 - _segment), _segment);
                })
              : SpringBuilder(
                  value: value.clamp(0.0, 1.0),
                  builder: (context, value, _) => filled(0, value.clamp(0.0, 1.0)),
                ),
        ),
      ),
    );
  }
}
