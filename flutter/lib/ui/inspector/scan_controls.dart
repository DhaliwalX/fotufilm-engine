// What the negative's and the roll's panels show beyond the kit: a ProgressBar with its label, and
// a hint under a section's controls.
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';

/// Spectrum's ProgressBar at size S: its label and percentage over a thin track.
class ScanProgress extends StatelessWidget {
  const ScanProgress({super.key, required this.label, required this.value});
  final String label;

  /// 0 to 1.
  final double value;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final style = editorText(context, size: TextSizes.label);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(child: Text(label, style: style)),
        Text('${(value * 100).round()}%', style: style),
      ]),
      const SizedBox(height: 4),
      ClipRRect(
        borderRadius: BorderRadius.circular(2),
        child: SizedBox(
          height: 4,
          child: Stack(fit: StackFit.expand, children: [
            ColoredBox(color: palette.gray300),
            FractionallySizedBox(
              alignment: Alignment.centerLeft,
              widthFactor: value.clamp(0, 1),
              child: ColoredBox(color: palette.gray800),
            ),
          ]),
        ),
      ),
    ]);
  }
}

/// A muted hint under a section's controls (`.inspector-hint`).
class ScanHint extends StatelessWidget {
  const ScanHint(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Text(text,
            style: editorText(context,
                size: TextSizes.label, color: Palette.of(context).muted, height: 1.6)),
      );
}
