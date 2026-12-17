// The Crop tool's panel: Auto Crop, crop shape, aspect and straightening with its size,
// perspective, and Reset and Done. On desktop, Rotate and Flip live in the top toolbar for
// instant access; compact (phone) layouts keep them here since the phone toolbar omits them.
import 'package:flutter/widgets.dart';

import '../kit/kit.dart';
import '../theme/theme.dart';
import '../workspace/export_progress.dart' show ProgressRing;
import 'controls.dart';

List<Widget> cropPanel(InspectorControls c) {
  final editor = c.editor;
  final crop = editor.crop;
  final size = crop.cropSize;
  final canAutoCrop = editor.active != null && editor.engine != null && !crop.autoCropping;
  return [
    if (editor.layout.compact)
      Section(title: 'Orientation', children: [
        Row(children: [
          Expanded(
              child: _ActionButton(
                  icon: 'rotateLeft', label: 'Left', onPressed: crop.rotateLeft)),
          const SizedBox(width: 6),
          Expanded(
              child: _ActionButton(
                  icon: 'rotateRight', label: 'Right', onPressed: crop.rotateRight)),
        ]),
        Row(children: [
          Expanded(
              child: _ActionButton(
                  icon: 'flipHorizontal', label: 'Flip H', onPressed: crop.flipHorizontal)),
          const SizedBox(width: 6),
          Expanded(
              child: _ActionButton(
                  icon: 'flipVertical', label: 'Flip V', onPressed: crop.flipVertical)),
        ]),
      ]),
    Section(title: 'Crop', children: [
      _ActionButton(
        key: const ValueKey('crop-auto-crop'),
        icon: 'autoCrop',
        label: crop.autoCropping ? 'Detecting…' : 'Auto Crop',
        busy: crop.autoCropping,
        onPressed: canAutoCrop ? crop.autoCrop : null,
      ),
      if (crop.autoCropNote case final note?) Note(note),
      _ToggleButton(
        label: 'Four-Corner Crop',
        selected: crop.shape == 'corners',
        onPressed: crop.fourCorners,
      ),
      PickerField<String>(
        label: 'Aspect ratio',
        value: crop.ratio,
        options: [
          for (final r in crop.ratioChoices)
            PickerOption(r, switch (r) { 'free' => 'Free', 'original' => 'Original', _ => r }),
        ],
        onChanged: crop.setRatio,
      ),
      _geometry(c, 'straighten'),
      InfoRow('Crop size', '${size.width.round()} × ${size.height.round()}'),
    ]),
    Section(title: 'Perspective', children: [
      _geometry(c, 'perspectiveVertical', 'perspectiveV'),
      _geometry(c, 'perspectiveHorizontal', 'perspectiveH'),
    ]),
    Section(title: 'Finish', children: [
      PillButton('Reset Crop', expand: true, onPressed: crop.reset),
      PillButton('Done', expand: true, variant: ButtonVariant.accent, onPressed: crop.done),
    ]),
  ];
}

/// A geometry slider: the catalogue's control, kept at the edit's top level under `key`.
Widget _geometry(InspectorControls c, String field, [String? key]) {
  final s = c.catalogue.catalogueSlider(field, '', 0.1);
  final at = key ?? field;
  return AdjustmentRow(
    key: ValueKey(at),
    label: s.label,
    detail: s.detail,
    value: (c.edit[at] as num?)?.toDouble() ?? 0,
    range: SliderRange(min: s.min, max: s.max, step: s.step, def: s.def),
    ends: c.catalogue.sliderEnds(field),
    onChanged: (v) => c.editor.crop.setGeometry(at, v),
    onEnd: c.editor.endEdit,
  );
}

/// Spectrum's secondary Button at size S with an icon (Auto Crop, and compact orientation actions).
class _ActionButton extends StatefulWidget {
  const _ActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.busy = false,
  });
  final String icon, label;
  final VoidCallback? onPressed;
  final bool busy;

  @override
  State<_ActionButton> createState() => _ActionButtonState();
}

class _ActionButtonState extends State<_ActionButton> with PointerTint {
  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final enabled = widget.onPressed != null;
    final bg = palette.gray100;
    final fg = enabled ? palette.text : palette.text.withValues(alpha: .45);
    return tinted(
      onTap: widget.onPressed,
      label: widget.label,
      child: Container(
        height: Metrics.control,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: !enabled
              ? bg
              : pressed
                  ? Color.lerp(bg, palette.text, .12)
                  : hovered
                      ? Color.lerp(bg, palette.text, .06)
                      : bg,
          borderRadius: BorderRadius.circular(Metrics.control / 2),
        ),
        child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          if (widget.busy)
            ProgressRing(size: 13)
          else
            AppIcon(widget.icon, size: 16, color: fg),
          const SizedBox(width: 5),
          Flexible(
            child: Text(widget.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: editorText(context, size: TextSizes.label, weight: FontWeight.w700, color: fg)),
          ),
        ]),
      ),
    );
  }
}

/// Spectrum's ToggleButton at size S: grey at rest, the neutral fill while selected.
class _ToggleButton extends StatefulWidget {
  const _ToggleButton({required this.label, required this.selected, required this.onPressed});
  final String label;
  final bool selected;
  final VoidCallback onPressed;

  @override
  State<_ToggleButton> createState() => _ToggleButtonState();
}

class _ToggleButtonState extends State<_ToggleButton> with PointerTint {
  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final bg = widget.selected ? palette.gray800 : palette.gray100;
    return tinted(
      onTap: widget.onPressed,
      selected: widget.selected,
      child: Container(
        height: Metrics.control,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: hovered ? Color.lerp(bg, palette.text, .06) : bg,
          borderRadius: BorderRadius.circular(Metrics.radius),
        ),
        child: Text(widget.label,
            style: editorText(context,
                weight: FontWeight.w700,
                color: widget.selected ? palette.onSelected : palette.text)),
      ),
    );
  }
}
