// Fotufilm 2.0's one-time word to returning users: Vogel is the new default. They may keep Halide
// where the app still has it.
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';
import 'app_dialogs.dart';

/// What Vogel brings, one line each. The speed was measured on the Mac, against Halide on Metal;
/// it does not hold against Halide on CUDA.
List<String> get vogelPoints => [
      'Sensor-native spectral upsampling',
      'Better film simulation',
      'A grounded grain algorithm',
      if (defaultTargetPlatform == TargetPlatform.macOS)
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
    final choice = intro.offersChoice;
    final body = editorText(context, height: 1.5);
    return AppDialogCard(
      title: 'Meet Vogel',
      width: 420,
      actions: [
        if (choice) ...[
          PillButton('Keep Halide', onPressed: () => intro.choose('halide').ignore()),
          PillButton('Use Vogel',
              variant: ButtonVariant.accent, onPressed: () => intro.choose('vogel').ignore()),
        ] else
          PillButton('Continue', variant: ButtonVariant.accent, onPressed: intro.acknowledge),
      ],
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: Center(child: Glyph('fotu.engine.vogel', size: 64, color: palette.accent)),
        ),
        Text(
          choice
              ? 'Vogel, our new film engine, is now the default in Fotufilm 2.0.'
              : 'Fotufilm 2.0 now develops your photos on Vogel, our new film engine.',
          style: body,
        ),
        const SizedBox(height: 8),
        for (final point in vogelPoints)
          Padding(
            padding: const EdgeInsets.only(left: 4, top: 2),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('•  ', style: body.copyWith(color: palette.accent)),
              Expanded(child: Text(point, style: body)),
            ]),
          ),
        if (choice) ...[
          const SizedBox(height: 12),
          Text(
            'Halide stays available in Settings for the next couple of releases.',
            style: editorText(context, size: TextSizes.label, height: 1.4, color: palette.muted),
          ),
        ],
      ],
    );
  }
}
