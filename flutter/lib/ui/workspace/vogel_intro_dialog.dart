// Fotufilm 2.0's one-time question to returning users: develop on Vogel, or keep Halide.
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';
import 'app_dialogs.dart';

/// What Vogel brings, one line each.
const vogelPoints = [
  'Sensor-native spectral upsampling',
  'Better film simulation',
  'A grounded grain algorithm',
  'More than 2× the speed of Halide, with lower memory use',
  'A unified architecture',
];

class VogelIntroDialog extends StatelessWidget {
  const VogelIntroDialog({super.key, required this.editor});
  final EditorModel editor;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final intro = editor.vogelIntro;
    final body = editorText(context, height: 1.5);
    return AppDialogCard(
      title: 'Meet Vogel',
      width: 420,
      actions: [
        PillButton('Keep Halide', onPressed: () => intro.choose('halide').ignore()),
        PillButton('Use Vogel',
            variant: ButtonVariant.accent, onPressed: () => intro.choose('vogel').ignore()),
      ],
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: Center(child: Glyph('fotu.engine.vogel', size: 64, color: palette.accent)),
        ),
        Text('Fotufilm 2.0 develops your photos on Vogel, our new film engine.', style: body),
        const SizedBox(height: 8),
        for (final point in vogelPoints)
          Padding(
            padding: const EdgeInsets.only(left: 4, top: 2),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('•  ', style: body.copyWith(color: palette.accent)),
              Expanded(child: Text(point, style: body)),
            ]),
          ),
        const SizedBox(height: 12),
        Text(
          'Halide stays available in Settings for the next couple of releases.',
          style: editorText(context, size: TextSizes.label, height: 1.4, color: palette.muted),
        ),
      ],
    );
  }
}
