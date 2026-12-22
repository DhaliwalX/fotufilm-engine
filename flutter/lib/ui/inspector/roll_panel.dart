// A scanned negative's Roll panel: what the frames of its roll share. The roll is the strip's
// negatives from the frame's folder; what they share is measured on all of them and kept with
// each, every frame still timed on its own highlights. A frame is balanced on its measured roll
// unless its Balance, with the light's white balance, says otherwise; an edit saved with an
// earlier reading is balanced on its roll while it keeps one.
import 'package:flutter/widgets.dart';

import '../kit/kit.dart';
import 'controls.dart';
import 'scan_controls.dart';

List<Widget> rollPanel(InspectorControls c) {
  final scans = c.editor.negatives;
  final negative = scans.negative;
  if (negative == null) return const [];
  final roll = negative['roll'] as Map?;
  final count = scans.rollFrameCount;
  final measuring = scans.measuring;
  final disabled = measuring != null;
  final enough = count >= 2;
  final current = scans.readsCurrent;
  final inGallery = c.editor.gallery.available;
  return [
    Section(title: 'Roll', children: [
      InfoRow('Frames', count == 0 ? (inGallery ? 'Not in a roll' : 'Not in a folder') : '$count'),
    ]),
    Section(title: 'Colour Balance', children: [
      if (current)
        InfoRow('Measured on', roll != null ? '${roll['frames']} frames' : 'Not measured')
      else
        InfoRow('Balanced on', roll != null ? 'Roll of ${roll['frames']} frames' : 'This frame'),
      if (measuring != null) ...[
        ScanProgress(
          label: 'Measuring frame ${(measuring.done + 1).clamp(1, measuring.total)} of '
              '${measuring.total}',
          value: measuring.done / measuring.total,
        ),
        PillButton('Cancel', expand: true, onPressed: scans.cancelMeasure),
      ] else
        PillButton(roll != null ? 'Measure Roll Again' : 'Measure Roll', expand: true,
            onPressed: disabled || !enough ? null : scans.measureRoll),
      if (current)
        PillButton('Clear Roll Measurement', expand: true,
            onPressed: disabled || roll == null ? null : scans.clearRoll)
      else ...[
        PillButton('Balance This Frame Alone', expand: true,
            onPressed: disabled || roll == null ? null : scans.unrollFrame),
        PillButton('Balance Every Frame Alone', expand: true,
            onPressed: disabled || !enough ? null : scans.clearRoll),
      ],
      ScanHint(!enough
          ? (inGallery
              ? 'Add at least two frames to a roll in the gallery to measure the roll together.'
              : 'Open a frame from a library folder of negatives: its roll is every negative in that '
                  'folder.')
          : current
              ? 'Frames shot on one roll share its clear film, what its pictures come to '
                  'taken together, and how steep its colours read against each other. Each '
                  'frame is balanced on those unless its Balance, with the white balance, says '
                  'Frame or None. The steepness is used once six frames show it. Each frame '
                  'keeps its own exposure. Measure again after cropping or adding frames.'
              : 'Frames shot on one roll under one light share the colour of the roll\'s '
                  'highlights. Each frame keeps its own exposure. Measure again after cropping '
                  'or adding frames.'),
    ]),
  ];
}
