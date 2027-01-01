// The toolbar's Export, which stands out from the quiet buttons round it: the one filled with the
// accent, with its name where the window has the room. Once something was exported, an arrow joined
// to its end opens the recent exports (recent_exports.dart), also with no photograph open.
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';
import 'recent_exports.dart';

class ExportButton extends StatelessWidget {
  const ExportButton(
      {super.key,
      required this.editor,
      required this.tooltip,
      required this.onPressed,
      this.label,
      this.size = Metrics.control});
  final EditorModel editor;
  final String tooltip;
  final VoidCallback? onPressed;

  /// Its name, or null for the icon alone.
  final String? label;

  /// The height that takes a press; what is drawn is no taller than [_tallest].
  final double size;

  static const _tallest = 28.0;

  @override
  Widget build(BuildContext context) {
    final arrow = editor.exporter.recent.list.isNotEmpty;
    final height = size < _tallest ? size : _tallest;
    final round = Radius.circular(height / 2);
    const square = Radius.circular(2);
    return Row(mainAxisSize: MainAxisSize.min, children: [
      _Part(
        tooltip: tooltip,
        label: label ?? tooltip,
        onPressed: onPressed,
        size: size,
        height: height,
        corners: BorderRadius.horizontal(left: round, right: arrow ? square : round),
        padding: EdgeInsets.only(left: 9, right: arrow ? 7 : (label == null ? 9 : 11)),
        builder: (color) => Row(mainAxisSize: MainAxisSize.min, children: [
          AppIcon('export', size: 16, color: color),
          if (label case final label?) ...[
            const SizedBox(width: 5),
            Text(label, style: editorText(context, weight: FontWeight.w700, color: color)),
          ],
        ]),
      ),
      SpringSlot(
        child: !arrow
            ? null
            : Padding(
                padding: const EdgeInsets.only(left: 1),
                child: Builder(
                  builder: (anchor) => _Part(
                    tooltip: 'Recent exports',
                    label: 'Recent exports',
                    onPressed: () => showRecentExports(anchor, editor),
                    opensMenu: true,
                    size: size,
                    height: height,
                    corners: BorderRadius.horizontal(left: square, right: round),
                    padding: const EdgeInsets.only(left: 4, right: 6),
                    builder: (color) => AppIcon('chevronDown', size: 14, color: color),
                  ),
                ),
              ),
      ),
    ]);
  }
}

/// One of the button's two parts, each pressed by itself.
class _Part extends StatefulWidget {
  const _Part(
      {required this.tooltip,
      required this.label,
      required this.onPressed,
      required this.size,
      required this.height,
      required this.corners,
      required this.padding,
      required this.builder,
      this.opensMenu = false});
  final String tooltip, label;
  final VoidCallback? onPressed;
  final double size, height;
  final BorderRadius corners;
  final EdgeInsets padding;
  final Widget Function(Color color) builder;
  final bool opensMenu;

  @override
  State<_Part> createState() => _PartState();
}

class _PartState extends State<_Part> with PointerTint {
  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final enabled = widget.onPressed != null;
    final tint = !enabled ? 0.0 : (pressed ? .2 : (hovered ? .1 : 0.0));
    return HoverTip(
      message: widget.tooltip,
      child: tinted(
        onTap: widget.onPressed,
        opensMenu: widget.opensMenu,
        label: widget.label,
        radius: widget.height / 2,
        child: Container(
          height: widget.size,
          color: const Color(0x00000000),
          alignment: Alignment.center,
          child: Opacity(
            opacity: enabled ? 1 : .45,
            child: Container(
              height: widget.height,
              padding: widget.padding,
              decoration: BoxDecoration(
                color: Color.alphaBlend(
                    palette.onAccentFill.withValues(alpha: tint), palette.accentFill),
                borderRadius: widget.corners,
              ),
              child: Center(widthFactor: 1, child: widget.builder(palette.onAccentFill)),
            ),
          ),
        ),
      ),
    );
  }
}
