// A choice among a few options that each have a picture: every option shown at once as a tile,
// its glyph over its name, the chosen one raised as in a SegmentedControl. For choices that are
// told apart by what they look like, where a menu would hide the pictures behind a tap.
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'focus.dart';
import 'icons.dart';

class TileSelector<T> extends StatelessWidget {
  const TileSelector({
    super.key,
    required this.items,
    required this.selected,
    required this.onChanged,
    this.enabled = true,
  });

  /// Each option's value, name and glyph (an icon's app name or a glyph's own name).
  final List<(T, String, String)> items;
  final T? selected;
  final ValueChanged<T> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return Opacity(
      opacity: enabled ? 1 : .45,
      child: Container(
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(color: palette.gray100, borderRadius: BorderRadius.circular(10)),
        child: IntrinsicHeight(
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            for (final (value, label, glyph) in items)
              Expanded(
                child: KeyTarget(
                  onActivate: enabled ? () => onChanged(value) : null,
                  label: label,
                  selected: value == selected,
                  radius: 8,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: enabled ? () => onChanged(value) : null,
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(4, 8, 4, 7),
                      decoration: value == selected
                          ? BoxDecoration(
                              color: palette.gray25,
                              borderRadius: BorderRadius.circular(8),
                              boxShadow: const [
                                BoxShadow(color: Color(0x29000000), blurRadius: 3, offset: Offset(0, 1)),
                                BoxShadow(color: Color(0x0F000000), spreadRadius: .5),
                              ],
                            )
                          : null,
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        AppIcon(glyph,
                            size: 26,
                            color: value == selected ? palette.text : palette.text.withValues(alpha: .6)),
                        const SizedBox(height: 4),
                        Text(label,
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: editorText(context,
                                size: TextSizes.label,
                                height: 1.15,
                                color: value == selected
                                    ? palette.text
                                    : palette.text.withValues(alpha: .7))),
                      ]),
                    ),
                  ),
                ),
              ),
          ]),
        ),
      ),
    );
  }
}
