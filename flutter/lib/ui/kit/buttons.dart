// Spectrum's buttons at size S: the quiet ActionButton and ToggleButton the toolbars use, and the
// filled pill Button of dialogs and inspector actions.
import 'package:flutter/gestures.dart' show kPrimaryButton;
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'focus.dart';
import 'icons.dart';
import 'pointers.dart';
import 'progress_ring.dart';
import 'spring.dart';
import 'tooltip.dart';

/// Tracks hover and press for a control that tints itself. A control that opens a menu or a
/// popover acts as the press starts (`opensMenu`), the rest as it ends.
mixin PointerTint<T extends StatefulWidget> on State<T> {
  bool hovered = false, pressed = false;

  /// The control under the pointer and the keyboard (KeyTarget): `label` and the states are
  /// what VoiceOver reads.
  Widget tinted({
    required Widget child,
    VoidCallback? onTap,
    bool opensMenu = false,
    String? label,
    String? value,
    bool? selected,
    bool? expanded,
    double radius = Metrics.radius,
  }) =>
      KeyTarget(
        onActivate: onTap,
        label: label,
        value: value,
        selected: selected,
        expanded: expanded,
        radius: radius,
        child: MouseRegion(
          onEnter: (_) => setState(() => hovered = true),
          onExit: (_) => setState(() => hovered = pressed = false),
          child: opensMenu
              ? PressTrigger(onPress: onTap, child: child)
              : GestureDetector(
                  onTapDown: onTap == null ? null : (_) => setState(() => pressed = true),
                  onTapUp: (_) => setState(() => pressed = false),
                  onTapCancel: () => setState(() => pressed = false),
                  onTap: onTap,
                  child: child,
                ),
        ),
      );
}

/// Runs `onPress` as the primary button goes down, as Spectrum's menu triggers and pickers open
/// (react-aria `usePress` onPressStart). It reads the pointer outside the gesture arena, so a
/// scroll view or a double-click around the control adds no wait.
///
/// A finger's or a stylus's press may be the start of a scroll, so those open it with a tap, as
/// the finger lifts where it landed.
class PressTrigger extends StatelessWidget {
  const PressTrigger({super.key, required this.onPress, required this.child});
  final VoidCallback? onPress;
  final Widget child;

  @override
  Widget build(BuildContext context) => Listener(
        onPointerDown: onPress == null
            ? null
            : (event) {
                if (event.buttons == kPrimaryButton && !fingerDevices.contains(event.kind)) onPress!();
              },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          supportedDevices: fingerDevices,
          onTap: onPress,
          child: child,
        ),
      );
}

/// A quiet button: transparent at rest, a soft tint on hover and press, and the neutral fill
/// when it is a selected toggle. An icon, or a text `label`.
class QuietButton extends StatefulWidget {
  const QuietButton({
    super.key,
    this.icon,
    this.label,
    this.tooltip,
    this.onPressed,
    this.selected = false,
    this.size = Metrics.control,
    this.iconSize = Metrics.icon,
    this.upsideDown = false,
    this.opensMenu = false,
    this.expanded,
    this.busy = false,
    this.color,
    this.fill,
    this.radius,
  });

  /// Its corners', where it lies in something rounder than a bar.
  final double? radius;

  final String? icon, label, tooltip;
  final VoidCallback? onPressed;
  final bool selected;

  /// It opens a menu or popover, so it acts as the press starts.
  final bool opensMenu;
  final double size, iconSize;

  /// Whether what it discloses is open, for a button that shows and hides something.
  final bool? expanded;

  /// A turning ring in the icon's place while its work runs.
  final bool busy;

  /// The icon's colour, where it says more than the text's (muted, or the accent while open).
  final Color? color;

  /// A colour behind it at rest, in a squircle, for a button over the page rather than in a bar
  /// of its own (the phone's top buttons).
  final Color? fill;

  /// The icon turned half round (a chevron pointing up).
  final bool upsideDown;

  @override
  State<QuietButton> createState() => _QuietButtonState();
}

class _QuietButtonState extends State<QuietButton> with PointerTint {
  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final enabled = widget.onPressed != null;
    final fg = !enabled
        ? palette.text.withValues(alpha: .3)
        : widget.selected
            ? palette.onSelected
            : widget.color ?? palette.text;
    final tint = pressed
        ? palette.pressed
        : hovered && enabled
            ? palette.hover
            : null;
    final fill = widget.fill;
    final bg = widget.selected
        ? palette.gray800
        : fill == null || tint == null
            ? tint ?? fill
            : Color.alphaBlend(tint, fill);
    final radius =
        widget.radius ?? (fill == null ? Metrics.radius : widget.size * Metrics.squircle);
    return HoverTip(
      message: widget.tooltip,
      child: tinted(
        onTap: widget.onPressed,
        opensMenu: widget.opensMenu,
        label: widget.label ?? widget.tooltip,
        selected: widget.selected ? true : null,
        expanded: widget.expanded,
        radius: radius,
        // Chosen, pointed to or no longer offered, it changes over rather than at once.
        child: SpringColor(
          color: bg ?? palette.hover.withValues(alpha: 0),
          child: SpringColor(
            color: fg,
            // Centred in its own width, so a text button under a stretching column stays its size.
            builder: (context, fg, _) => Center(
              widthFactor: 1,
              child: Row(mainAxisSize: MainAxisSize.min, spacing: 5, children: [
                if (widget.busy)
                  ProgressRing(size: widget.iconSize * .8)
                else if (widget.icon case final icon?)
                  RotatedBox(
                      quarterTurns: widget.upsideDown ? 2 : 0,
                      child: AppIcon(icon, size: widget.iconSize, color: fg)),
                if (widget.label case final label?)
                  Flexible(child: Text(label, style: editorText(context, color: fg))),
              ]),
            ),
          ),
          builder: (context, bg, child) => Container(
            height: widget.size,
            constraints: BoxConstraints(minWidth: widget.size),
            padding: widget.label == null ? null : const EdgeInsets.symmetric(horizontal: 8),
            decoration: fill == null
                ? BoxDecoration(color: bg, borderRadius: BorderRadius.circular(radius))
                : ShapeDecoration(
                    color: bg,
                    shape: RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(radius))),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// A small text action in the accent colour, on the line of the control it acts on: Auto beside
/// Print Exposure, as a camera's or a raw developer's Auto sits beside its exposure.
class InlineButton extends StatefulWidget {
  const InlineButton(this.label, {super.key, this.onPressed, this.tooltip});
  final String label;
  final String? tooltip;
  final VoidCallback? onPressed;

  @override
  State<InlineButton> createState() => _InlineButtonState();
}

class _InlineButtonState extends State<InlineButton> with PointerTint {
  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final enabled = widget.onPressed != null;
    return HoverTip(
      message: widget.tooltip,
      child: tinted(
        onTap: widget.onPressed,
        label: widget.label,
        radius: 5,
        child: Container(
          height: 20,
          padding: const EdgeInsets.symmetric(horizontal: 7),
          decoration: BoxDecoration(
            color: pressed && enabled
                ? palette.pressed
                : hovered && enabled
                    ? palette.hover
                    : null,
            borderRadius: BorderRadius.circular(5),
          ),
          child: Center(
            widthFactor: 1,
            child: Text(widget.label,
                style: editorText(context,
                    size: TextSizes.label,
                    weight: FontWeight.w600,
                    color: enabled ? palette.accent : palette.text.withValues(alpha: .35))),
          ),
        ),
      ),
    );
  }
}

enum ButtonVariant { secondary, accent, negative, quiet }

/// A filled pill: secondary grey, the accent, or the negative red; quiet has no fill at rest.
/// The one button for an action with a name, in dialogs, panels and notices alike.
class PillButton extends StatefulWidget {
  const PillButton(
    this.label, {
    super.key,
    this.onPressed,
    this.variant = ButtonVariant.secondary,
    this.expand = false,
    this.selected = false,
    this.icon,
    this.busy = false,
  });
  final String label;
  final VoidCallback? onPressed;
  final ButtonVariant variant;
  final bool expand;

  /// A toggle that is on: the neutral fill.
  final bool selected;

  /// An icon before the label, for a tool that acts on the photograph (the eyedropper).
  final String? icon;

  /// A turning ring in the icon's place while its work runs.
  final bool busy;

  @override
  State<PillButton> createState() => _PillButtonState();
}

class _PillButtonState extends State<PillButton> with PointerTint {
  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final enabled = widget.onPressed != null;
    const white = Color(0xFFFFFFFF);
    final (Color bg, Color fg) = widget.selected
        ? (palette.gray800, palette.onSelected)
        : switch (widget.variant) {
            ButtonVariant.accent => (palette.accentFill, palette.onAccentFill),
            ButtonVariant.negative => (
                palette.dark ? const Color(0xFFFC432E) : const Color(0xFFD73220),
                white
              ),
            ButtonVariant.secondary => (palette.gray100, palette.text),
            ButtonVariant.quiet => (palette.gray100.withValues(alpha: 0), palette.text),
          };
    final tint = !enabled
        ? 0.0
        : pressed
            ? .12
            : hovered
                ? .06
                : 0.0;
    final text = Text(widget.label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: editorText(context, weight: FontWeight.w700, color: fg));
    return tinted(
      onTap: widget.onPressed,
      label: widget.label,
      selected: widget.selected ? true : null,
      radius: Metrics.control / 2,
      child: Opacity(
        opacity: enabled || widget.busy ? 1 : .45,
        child: Container(
          height: Metrics.control,
          width: widget.expand ? double.infinity : null,
          // One that fills its place may be narrow, a few to a row.
          padding: EdgeInsets.symmetric(horizontal: widget.expand ? 6 : 12),
          decoration: BoxDecoration(
            color: tint == 0 ? bg : Color.alphaBlend(fg.withValues(alpha: tint), bg),
            borderRadius: BorderRadius.circular(Metrics.control / 2),
          ),
          // Its own width unless it expands, even under a stretching column.
          child: Center(
            widthFactor: widget.expand ? null : 1,
            child: widget.icon == null && !widget.busy
                ? text
                : Row(mainAxisSize: MainAxisSize.min, children: [
                    if (widget.busy)
                      const ProgressRing(size: 13)
                    else
                      AppIcon(widget.icon!, size: 16, color: fg),
                    const SizedBox(width: 6),
                    Flexible(child: text),
                  ]),
          ),
        ),
      ),
    );
  }
}
