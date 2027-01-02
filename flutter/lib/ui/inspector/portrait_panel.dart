// The Portrait tool's panel: the lens and how far it opens, where it is focused, and the depth model
// that tells it how far away everything is.
import 'package:flutter/widgets.dart';

import '../../model/catalogue.dart';
import '../../model/portrait.dart';
import '../kit/kit.dart';
import 'controls.dart';

String _megabytes(num bytes) => '${(bytes / 1e6).round()} MB';

List<Widget> portraitPanel(InspectorControls c) {
  final tool = c.editor.portrait;
  if (!tool.available) return const [];
  final spec = tool.spec, settings = tool.settings, on = tool.enabled, shown = tool.shown;
  final focal = spec['focalLength'] as Json, edges = spec['edges'] as Json;
  final pending = tool.pending, missing = tool.missing;
  Widget button(String label, VoidCallback? onPressed) =>
      Align(alignment: Alignment.centerLeft, child: PillButton(label, onPressed: onPressed));
  final picker = PickerField<String>(
    label: spec['model'] as String,
    detail: spec['modelDetail'] as String,
    value: tool.model,
    options: [
      for (final model in tool.models)
        PickerOption(
          model['id'] as String,
          model['name'] as String,
          enabled: model['state'] != 'unavailable',
          detail: model['state'] != 'ready' && model['size'] is num
              ? _megabytes(model['size'] as num)
              : null,
        ),
    ],
    onChanged: tool.chooseModel,
  );
  final download = [
    if (pending != null && pending['state'] != 'failed') ...[
      Note(pending['state'] == 'installing'
          ? spec['installing'] as String
          : '${spec['download']} ${pending['name']}: '
              '${_megabytes(pending['bytes'] as num? ?? 0)} / ${_megabytes(pending['size'] as num)}'),
      ProgressBar(
          value: pending['state'] == 'installing'
              ? null
              : (pending['bytes'] as num? ?? 0) / (pending['size'] as num)),
      button(spec['cancel'] as String, pending['state'] == 'installing' ? null : tool.cancelDownload),
    ],
    if (pending?['state'] == 'failed') Note(pending!['message'] as String? ?? ''),
  ];
  return [
    Section(title: spec['title'] as String, children: [
      SwitchRow(
        label: spec['on'] as String,
        detail: spec['onDetail'] as String,
        value: on,
        enabled: tool.canUse,
        onChanged: tool.setEnabled,
      ),
      if (on && missing != null) ...[
        Note((spec['needed'] as String).replaceFirst('%@', missing['name'] as String)),
        ...download,
        if (pending == null || pending['state'] == 'failed')
          button('${spec['get']} ${_megabytes(missing['size'] as num)}',
              () => tool.chooseModel(missing['id'] as String)),
        picker,
      ],
      if (on && missing == null) ...[
        PickerField<String>(
          label: spec['lens'] as String,
          value: tool.lens['id'] as String,
          options: [
            for (final lens in tool.lenses)
              PickerOption(lens['id'] as String, lens['name'] as String),
          ],
          onChanged: (id) => tool.change({'lens': id}),
        ),
        AdjustmentRow(
          key: const ValueKey('portrait-aperture'),
          label: spec['aperture'] as String,
          value: tool.apertureStep.toDouble(),
          range: SliderRange(min: 0, max: tool.apertureSteps.toDouble(), step: 1, def: 0),
          named: (step) => fNumber(tool.apertureAt(step)),
          onChanged: (step) => tool.change(
              {'aperture': step == 0 ? null : tool.apertureAt(step)}, group: 'portrait-aperture'),
          onEnd: c.editor.endEdit,
        ),
        AdjustmentRow(
          key: const ValueKey('portrait-edges'),
          label: edges['label'] as String,
          detail: edges['detail'] as String,
          value: tool.edges,
          range: SliderRange(
              min: (edges['min'] as num).toDouble(),
              max: (edges['max'] as num).toDouble(),
              step: (edges['step'] as num).toDouble(),
              def: (edges['def'] as num).toDouble()),
          onChanged: tool.setEdges,
          onEnd: c.editor.endEdit,
        ),
        FieldLabel(spec['focus'] as String, detail: spec['focusDetail'] as String),
        Note(shown == null
            ? spec['working'] as String
            : focusDistance((shown['metres'] as num).toDouble())),
        if (settings['focus'] != null)
          button(spec['findSubject'] as String, () => tool.change({'focus': null})),
        SwitchRow(
          label: spec['depth'] as String,
          detail: spec['depthDetail'] as String,
          value: tool.showDepth,
          onChanged: tool.setShowDepth,
        ),
        if (tool.showDepth)
          PickerField<String>(
            label: spec['depthColors'] as String,
            detail: spec['depthColorsDetail'] as String,
            value: tool.depthColors,
            options: [
              for (final colors in tool.depthColorSchemes)
                PickerOption(colors['id'] as String, colors['label'] as String),
            ],
            onChanged: tool.setDepthColors,
          ),
        picker,
        if (tool.efforts.length > 1) ...[
          FieldLabel(spec['effort'] as String, detail: spec['effortDetail'] as String),
          SegmentedControl<String>(
            items: [
              for (final Map effort in spec['efforts'] as List)
                if (tool.efforts.contains(effort['id'])) (effort['id'] as String, effort['label'] as String),
            ],
            selected: tool.effort,
            onChanged: (id) => tool.change({'effort': id}),
          ),
        ],
        ...download,
        // A photograph that names its lens needs no telling.
        if (settings['focalLength'] != null || shown?['focalLengthStated'] == false)
          AdjustmentRow(
            key: const ValueKey('portrait-focal'),
            label: focal['label'] as String,
            detail: focal['detail'] as String,
            unit: focal['unit'] as String,
            value: ((settings['focalLength'] ?? shown?['focalLength']) as num).toDouble(),
            range: SliderRange(
                min: (focal['min'] as num).toDouble(),
                max: (focal['max'] as num).toDouble(),
                step: 1,
                def: tool.assumedFocalLength),
            onChanged: (mm) => tool.change({'focalLength': mm}, group: 'portrait-focal'),
            onEnd: c.editor.endEdit,
          ),
      ],
    ]),
  ];
}
