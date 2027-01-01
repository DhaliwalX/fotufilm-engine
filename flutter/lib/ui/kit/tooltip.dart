// Spectrum's tooltip: a small dark label under a control after a short hover.
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'popover.dart' show Appear;

class HoverTip extends StatefulWidget {
  const HoverTip({super.key, required this.message, required this.child});
  final String? message;
  final Widget child;

  @override
  State<HoverTip> createState() => _HoverTipState();
}

class _HoverTipState extends State<HoverTip> {
  static const _delay = Duration(milliseconds: 600);
  final _link = LayerLink();
  OverlayEntry? _entry;
  bool _hovering = false;

  void _show() {
    if (_entry != null || widget.message == null || !mounted) return;
    final palette = Palette.of(context);
    // Under the middle of the control, or from its side where the window ends near it.
    final overlay = Overlay.of(context), room = overlay.context.findRenderObject() as RenderBox;
    final box = context.findRenderObject() as RenderBox;
    final middle = box.localToGlobal(box.size.center(Offset.zero), ancestor: room).dx;
    final side = middle < 80 ? -1.0 : (middle > room.size.width - 80 ? 1.0 : 0.0);
    _entry = OverlayEntry(
      builder: (_) => Positioned(
        left: 0,
        top: 0,
        child: CompositedTransformFollower(
          link: _link,
          targetAnchor: Alignment(side, 1),
          followerAnchor: Alignment(side, -1),
          offset: const Offset(0, 6),
          child: IgnorePointer(
            child: Appear(
              rise: -2,
              child: Container(
                constraints: const BoxConstraints(maxWidth: 240),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: palette.tooltip,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(widget.message!,
                    style: editorText(context, size: TextSizes.body, color: palette.onSelected)),
              ),
            ),
          ),
        ),
      ),
    );
    overlay.insert(_entry!);
  }

  void _hide() {
    _entry?.remove();
    _entry = null;
  }

  @override
  void dispose() {
    _hide();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CompositedTransformTarget(
        link: _link,
        child: MouseRegion(
          onEnter: (_) {
            _hovering = true;
            Future.delayed(_delay, () {
              if (_hovering) _show();
            });
          },
          onExit: (_) {
            _hovering = false;
            _hide();
          },
          child: Listener(onPointerDown: (_) => _hide(), child: widget.child),
        ),
      );
}
