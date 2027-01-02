// The Print panel's Print Frame: the frames this film and medium offer around the finished picture,
// and how a transparency's frame is viewed. Folded until wanted.
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../kit/kit.dart';

class PrintFrameSection extends StatelessWidget {
  const PrintFrameSection({super.key, required this.editor});
  final EditorModel editor;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: editor.printFrame,
        builder: (context, _) => _build(),
      );

  Widget _build() {
    final frames = editor.printFrame..follow();
    final control = editor.catalogue.control('printFrame');
    final value = editor.edit['printFrame'] as String? ?? 'none';
    final plan = frames.offers;
    final available = ((plan?['available'] as List?) ?? const []).cast<String>();
    final error = frames.error;
    final pending = plan == null && error == null;
    final shown = (plan?['configuration'] as Map?)?['frame'];
    final renderMedium = plan?['renderMedium'] as String?;
    final margin = editor.catalogue.control('printFrameMargin');
    final margins = margin['scale'] as Map;
    final edgePrinting = editor.catalogue.control('printFrameEdgePrinting');
    final frameNumber = editor.catalogue.control('printFrameNumber');
    final frameCount = editor.catalogue.control('printFrameCount');
    final camera = editor.catalogue.control('printFrameCamera');
    final printsEdge = editor.edit['printFrameEdgePrinting'] as bool? ?? true;
    return Section(
        title: 'Print Frame',
        initiallyOpen: false,
        changed: value != 'none',
        onReset: () => editor.change({'printFrame': 'none'}),
        children: [
      PickerField<String>(
        label: control['title'] as String,
        detail: control['detail'] as String?,
        value: value,
        enabled: !pending && error == null,
        options: [
          for (final c in (control['choices'] as List).cast<Json>())
            if (c['id'] == value || available.contains(c['id']))
              PickerOption(c['id'] as String, c['label'] as String),
        ],
        onChanged: (frame) => editor.change({
          'printFrame': frame,
          // A film border or slide mount develops on Legacy halation, as the web editor's do.
          if (frame == 'film' || frame == 'slideMount') 'halationModel': 'legacy',
          // A film border shows a RAW as its sensor captured it (RAW Corrections).
          if (frame == 'film' || frame == 'filmPositive') 'rawCorrections': false,
        }),
      ),
      if (frames.adjustsMargin)
        AdjustmentRow(
          key: const ValueKey('printFrameMargin'),
          label: margin['title'] as String,
          detail: margin['detail'] as String?,
          value: (editor.edit['printFrameMargin'] as num? ?? 1) * 100,
          range: SliderRange(
            min: (margins['min'] as num) * 100,
            max: (margins['max'] as num) * 100,
            step: 1,
            def: (margins['neutral'] as num) * 100,
          ),
          ends: editor.catalogue.sliderEnds('printFrameMargin'),
          unit: '%',
          displayUnitOnDesktop: true,
          onChanged: (v) =>
              editor.patch({'printFrameMargin': v / 100}, group: 'printFrameMargin'),
          onEnd: editor.endEdit,
        ),
      // The stock's edge printing on a film border, and the frame of the roll it is cut from.
      if (plan?['edgePrinting'] == true && (shown == 'film' || shown == 'filmPositive')) ...[
        SwitchRow(
          label: edgePrinting['title'] as String,
          detail: edgePrinting['detail'] as String?,
          value: printsEdge,
          enabled: !pending,
          onChanged: (on) => editor.change({'printFrameEdgePrinting': on}),
        ),
        if (printsEdge && plan?['frameNumber'] == true)
          PickerField<int>(
            label: frameNumber['title'] as String,
            detail: frameNumber['detail'] as String?,
            value: (editor.edit['printFrameNumber'] as num? ?? 1).toInt(),
            enabled: !pending,
            options: [
              for (final c in (frameNumber['choices'] as List).cast<Json>())
                PickerOption((c['value'] as num).toInt(), c['label'] as String),
            ],
            onChanged: (number) => editor.change({'printFrameNumber': number}),
          ),
      ],
      // A panorama across consecutive frames of the roll.
      if (plan?['spansFrames'] == true && (shown == 'film' || shown == 'filmPositive'))
        PickerField<int>(
          label: frameCount['title'] as String,
          detail: frameCount['detail'] as String?,
          value: (editor.edit['printFrameCount'] as num? ?? 1).toInt(),
          enabled: !pending,
          options: [
            for (final c in (frameCount['choices'] as List).cast<Json>())
              PickerOption((c['value'] as num).toInt(), c['label'] as String),
          ],
          onChanged: (count) => editor.change({'printFrameCount': count}),
        ),
      // 135 in a 35mm or panoramic camera's gate, or across its width in a medium-format back.
      if (plan?['camera'] == true && (shown == 'film' || shown == 'filmPositive'))
        PickerField<String>(
          label: camera['title'] as String,
          detail: camera['detail'] as String?,
          value: editor.edit['printFrameCamera'] as String? ?? 'panoramic',
          enabled: !pending,
          options: [
            for (final c in (camera['choices'] as List).cast<Json>())
              PickerOption(c['id'] as String, c['label'] as String),
          ],
          onChanged: (choice) => editor.change({'printFrameCamera': choice}),
        ),
      if (frames.framable) const Note('Drag the picture to choose the part the film shows.'),
      if (error != null || pending) Note(error ?? 'Loading frame options…'),
      if (plan != null && shown != value) const Note('Shown once the film and medium support it.'),
      if (renderMedium != null)
        Note(switch (renderMedium) {
          'negative' => 'Viewed on a light box.',
          'lab-scan' => 'Photograph shown as a lab scan.',
          _ => 'Viewed by transmission.',
        }),
    ]);
  }
}
