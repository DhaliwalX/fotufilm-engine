// The Crop tool's panel: Auto Crop, crop shape, aspect and straightening with its size,
// perspective, and Reset and Done. On desktop, Rotate and Flip live in the top toolbar for
// instant access; the phone's page and the compact layout have them here, with the crop's own
// tools, as a row of icons.
import 'package:flutter/widgets.dart';

import '../kit/kit.dart';
import '../theme/theme.dart';
import 'controls.dart';

List<Widget> cropPanel(InspectorControls c) {
  final crop = c.editor.crop;
  final compact = c.editor.layout.compact;
  return [
    Section(title: 'Crop', children: [
      if (compact)
        _tools(c)
      else
        PillButton(
          crop.autoCropping ? 'Detecting…' : 'Auto Crop',
          key: const ValueKey('crop-auto-crop'),
          icon: 'autoCrop',
          expand: true,
          busy: crop.autoCropping,
          onPressed: _autoCrop(c),
        ),
      if (crop.autoCropNote case final note?) Note(note),
      if (!compact)
        PillButton(
          'Four-Corner Crop',
          icon: 'fourCorners',
          expand: true,
          selected: crop.shape == 'corners',
          onPressed: crop.fourCorners,
        ),
      _ratio(c),
      _geometry(c, 'straighten'),
      _size(c),
    ]),
    Section(title: 'Perspective', children: [
      _geometry(c, 'perspectiveVertical', key: 'perspectiveV'),
      _geometry(c, 'perspectiveHorizontal', key: 'perspectiveH'),
    ]),
    Section(title: 'Finish', children: [
      PillButton('Reset Crop', expand: true, onPressed: crop.reset),
      PillButton('Done', expand: true, variant: ButtonVariant.accent, onPressed: crop.done),
    ]),
  ];
}

/// The phone's Crop page: the tools as a row of icons, then the controls under no headings.
/// The page's Done follows it (phone_editor.dart).
List<Widget> cropPage(InspectorControls c) {
  final crop = c.editor.crop;
  return [
    _tools(c),
    if (crop.autoCropNote case final note?) Note(note),
    _ratio(c),
    _geometry(c, 'straighten'),
    _geometry(c, 'perspectiveVertical', key: 'perspectiveV', label: 'Vertical Perspective'),
    _geometry(c, 'perspectiveHorizontal', key: 'perspectiveH', label: 'Horizontal Perspective'),
    _size(c),
    PillButton('Reset Crop', expand: true, onPressed: crop.reset),
  ];
}

VoidCallback? _autoCrop(InspectorControls c) {
  final editor = c.editor;
  final can = editor.active != null && editor.engine != null && !editor.crop.autoCropping;
  return can ? editor.crop.autoCrop : null;
}

/// Rotate, flip, Auto Crop and Four-Corner Crop, as icons.
Widget _tools(InspectorControls c) {
  final crop = c.editor.crop;
  Widget tool(String icon, String label, VoidCallback? onPressed,
          {Key? key, bool selected = false, bool busy = false}) =>
      QuietButton(
        key: key,
        icon: icon,
        tooltip: label,
        size: PhoneMetrics.toolButton,
        iconSize: PhoneMetrics.toolIcon,
        selected: selected,
        busy: busy,
        onPressed: onPressed,
      );
  return Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
    tool('rotateLeft', 'Rotate Left', crop.rotateLeft),
    tool('rotateRight', 'Rotate Right', crop.rotateRight),
    tool('flipHorizontal', 'Flip Horizontal', crop.flipHorizontal),
    tool('flipVertical', 'Flip Vertical', crop.flipVertical),
    tool('autoCrop', crop.autoCropping ? 'Detecting…' : 'Auto Crop', _autoCrop(c),
        key: const ValueKey('crop-auto-crop'), busy: crop.autoCropping),
    tool('fourCorners', 'Four-Corner Crop', crop.fourCorners, selected: crop.shape == 'corners'),
  ]);
}

Widget _ratio(InspectorControls c) {
  final crop = c.editor.crop;
  return PickerField<String>(
    label: 'Aspect ratio',
    value: crop.ratio,
    options: [
      for (final r in crop.ratioChoices)
        PickerOption(r, switch (r) { 'free' => 'Free', 'original' => 'Original', _ => r }),
    ],
    onChanged: crop.setRatio,
  );
}

Widget _size(InspectorControls c) {
  final size = c.editor.crop.cropSize;
  return InfoRow('Crop size', '${size.width.round()} × ${size.height.round()}');
}

/// A geometry slider: the catalogue's control, kept at the edit's top level under `key`.
Widget _geometry(InspectorControls c, String field, {String? key, String? label}) {
  final s = c.catalogue.catalogueSlider(field, '', 0.1);
  final at = key ?? field;
  return AdjustmentRow(
    key: ValueKey(at),
    label: label ?? s.label,
    detail: s.detail,
    value: (c.edit[at] as num?)?.toDouble() ?? 0,
    range: SliderRange(min: s.min, max: s.max, step: s.step, def: s.def),
    ends: c.catalogue.sliderEnds(field),
    onChanged: (v) => c.editor.crop.setGeometry(at, v),
    onEnd: c.editor.endEdit,
  );
}
