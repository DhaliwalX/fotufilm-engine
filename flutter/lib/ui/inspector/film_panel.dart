// The Film panel: the loaded film, its format chosen by eye, its condition and its glow. A film
// with a fixed profile has none of its settings.
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../kit/kit.dart';
import 'controls.dart';
import 'format_picker.dart';

/// A chosen format goes back to the camera's or the film's; otherwise which one is followed.
List<Widget> _following(EditorModel editor) {
  final camera = editor.active?.sensorGauge != null;
  if (editor.edit['format'] != null) {
    return [
      Align(
        alignment: Alignment.centerLeft,
        child: PillButton(camera ? 'Match the Camera' : 'Match the Film',
            onPressed: () => editor.change({'format': null})),
      ),
    ];
  }
  if (!camera) return const [Note('Following the film.')];
  final followed = followedFormat(editor);
  final name = editor.catalogue.filmFormats
      .where((f) => f['id'] == followed)
      .map((f) => f['name'] as String)
      .firstOrNull;
  return [Note('Following the camera: ${name ?? followed}.')];
}

List<Widget> filmPanel(InspectorControls c) {
  if (!c.hasFilm) {
    return const [
      Section(title: 'Normal', children: [InfoRow('Stock', 'None')]),
    ];
  }
  final fixed = c.fixedSettings;
  return [
    Section(title: 'Loaded Film', children: [
      if (fixed) const Note('Fixed profile: film settings are off.'),
      InfoRow('Stock', c.stock?['name'] as String? ?? ''),
    ]),
    ?filmFormatSection(c),
    ?filmConditionSection(c),
    ?glowSection(c),
  ];
}

/// The format chosen by eye; a fixed profile has none.
Section? filmFormatSection(InspectorControls c) {
  if (c.fixedSettings) return null;
  final editor = c.editor;
  return Section(title: 'Film Format', children: [
    FormatPicker(editor: editor),
    SwitchRow(
      label: 'Magnified Detail',
      value: editor.formatDetail,
      onChanged: editor.setFormatDetail,
    ),
    ..._following(editor),
  ]);
}

Section? filmConditionSection(InspectorControls c) => c.fixedSettings
    ? null
    : Section(title: 'Film Condition', children: c.profileControls(const ['expired']));

/// The light that spreads round bright areas: scattered in the emulsion, returned by the base
/// as halation, and added by a taking lens. Vogel has one halation model, so the choice of model
/// stands only while Halide renders.
Section? glowSection(InspectorControls c) {
  final controls = c.profileControls(const [
    'emulsionGlow',
    'halation',
    'halationReturn',
    'halationColour',
    'halationHaze',
    'antiHalation',
    'baseThickness',
    'pressurePlate',
    'estimatedHalation',
    'lensSoftness',
  ]);
  final vogel = c.editor.isVogelEngine;
  if (vogel && controls.isEmpty) return null;
  return Section(title: 'Glow', children: [
    if (!vogel)
      PickerField<String>(
        label: 'Halation Model',
        detail: c.catalogue.detail('halationModel'),
        value: c.edit['halationModel'] as String? ?? 'legacy',
        options: const [
          PickerOption('legacy', 'Legacy'),
          PickerOption('layered', 'Layered Transport'),
        ],
        onChanged: (v) => c.editor.change({'halationModel': v}),
      ),
    ...controls,
  ]);
}
