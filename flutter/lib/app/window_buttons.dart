// Windows' minimise, maximise and close buttons, drawn by the editor: its window has no title bar
// of the system's (windows/runner/title_bar.cpp), so the toolbar moves the window and these stand
// in the toolbar's corner. They sit above everything else, dialogs too, as the system's own do.
import 'package:flutter/widgets.dart';

import '../ui/theme/theme.dart';
import 'host_window.dart';

/// `child` with the window's buttons in its top right corner, where the editor draws them.
class WindowButtons extends StatelessWidget {
  const WindowButtons({super.key, required this.palette, required this.child});
  final Palette palette;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!HostWindow.drawsWindowButtons) return child;
    return Stack(fit: StackFit.expand, children: [
      child,
      Positioned(
        top: 0,
        right: 0,
        child: ValueListenableBuilder(
          valueListenable: HostWindow.maximized,
          builder: (context, maximized, _) => Row(mainAxisSize: MainAxisSize.min, children: [
            _button('', 'Minimize', HostWindow.minimize),
            _button(maximized ? '' : '', maximized ? 'Restore' : 'Maximize',
                HostWindow.zoom),
            _button('', 'Close', HostWindow.close, closes: true),
          ]),
        ),
      ),
    ]);
  }

  Widget _button(String glyph, String label, VoidCallback onPressed, {bool closes = false}) =>
      _WindowButton(
          palette: palette, glyph: glyph, label: label, onPressed: onPressed, closes: closes);
}

class _WindowButton extends StatefulWidget {
  const _WindowButton({
    required this.palette,
    required this.glyph,
    required this.label,
    required this.onPressed,
    required this.closes,
  });
  final Palette palette;
  final String glyph, label;
  final VoidCallback onPressed;

  /// Close turns red under the pointer, as every Windows app's does.
  final bool closes;

  @override
  State<_WindowButton> createState() => _WindowButtonState();
}

class _WindowButtonState extends State<_WindowButton> {
  bool _over = false, _down = false;

  @override
  Widget build(BuildContext context) {
    final ink = widget.palette.text;
    final Color fill;
    if (!_over) {
      fill = const Color(0x00000000);
    } else if (widget.closes) {
      fill = Color(_down ? 0xE6C42B1C : 0xFFC42B1C);
    } else {
      fill = ink.withValues(alpha: _down ? 0.05 : 0.09);
    }
    return Semantics(
      button: true,
      label: widget.label,
      excludeSemantics: true,
      onTap: widget.onPressed,
      child: MouseRegion(
        onEnter: (_) => setState(() => _over = true),
        onExit: (_) => setState(() => _over = _down = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _down = true),
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: widget.onPressed,
          child: Container(
            width: Metrics.windowButtonWidth,
            height: Metrics.toolbarHeight,
            alignment: Alignment.center,
            color: fill,
            child: Text(
              widget.glyph,
              textDirection: TextDirection.ltr,
              textScaler: TextScaler.noScaling,
              // The system's own glyphs: Windows 11's font, then Windows 10's.
              style: TextStyle(
                inherit: false,
                fontFamily: 'Segoe Fluent Icons',
                fontFamilyFallback: const ['Segoe MDL2 Assets'],
                fontSize: 10,
                color: _over && widget.closes ? const Color(0xFFFFFFFF) : ink,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
