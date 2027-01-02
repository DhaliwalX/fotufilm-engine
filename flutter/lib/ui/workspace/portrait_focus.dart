// Portrait mode over the viewer: a click on the photograph, or on its depth, focuses there, and a mark
// shows where it is focused. Dragging, holding and zooming stay the viewer's.
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../../model/portrait.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';

/// Said over the picture while the system makes a depth model ready, the first time it is used.
class PortraitPreparingCard extends StatelessWidget {
  const PortraitPreparingCard({super.key, required this.editor, required this.model});
  final EditorModel editor;
  final String model;

  @override
  Widget build(BuildContext context) {
    final spec = editor.portrait.spec, palette = Palette.of(context);
    return Center(
      child: SizedBox(
        width: 280,
        child: PopoverSurface(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text((spec['preparing'] as String).replaceFirst('%@', model),
                    style: editorText(context, color: palette.text)),
                const SizedBox(height: 10),
                const ProgressBar(value: null),
                const SizedBox(height: 10),
                Text(spec['preparingDetail'] as String,
                    style: editorText(context, size: TextSizes.caption, color: palette.muted)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class PortraitFocusOverlay extends StatefulWidget {
  const PortraitFocusOverlay({super.key, required this.editor, required this.photo});
  final EditorModel editor;

  /// The picture's rectangle in the viewer.
  final Rect photo;

  @override
  State<PortraitFocusOverlay> createState() => _PortraitFocusOverlayState();
}

class _PortraitFocusOverlayState extends State<PortraitFocusOverlay> {
  /// How far and how long a press may go and still be a click: a hold compares with the original.
  static const _slop = 6.0, _long = Duration(milliseconds: 250);

  PointerDownEvent? _down;

  void _up(PointerUpEvent event) {
    final down = _down;
    _down = null;
    final photo = widget.photo, at = event.localPosition;
    if (down == null ||
        down.pointer != event.pointer ||
        (at - down.localPosition).distance > _slop ||
        event.timeStamp - down.timeStamp > _long ||
        !photo.contains(at)) {
      return;
    }
    widget.editor.portrait.focusAt([(at.dx - photo.left) / photo.width, (at.dy - photo.top) / photo.height]);
  }

  @override
  Widget build(BuildContext context) {
    final editor = widget.editor, photo = widget.photo;
    final framed = editor.portrait.shown?['framed'] as List?;
    final mark = framed == null || editor.comparing
        ? null
        : frameShownPoint([for (final v in framed) (v as num).toDouble()],
            editor.active?.shownAnswer?['framePlan'] as Map?);
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) =>
          _down = event.buttons & kPrimaryButton != 0 && _down == null ? event : null,
      onPointerUp: _up,
      onPointerCancel: (_) => _down = null,
      child: MouseRegion(
        opaque: false,
        cursor: SystemMouseCursors.precise,
        hitTestBehavior: HitTestBehavior.translucent,
        child: mark == null || !(mark[0] >= 0 && mark[0] <= 1 && mark[1] >= 0 && mark[1] <= 1)
            ? null
            : CustomPaint(
                painter: _FocusMark(photo.topLeft + Offset(mark[0] * photo.width, mark[1] * photo.height))),
      ),
    );
  }
}

/// Four corners around the point, light over a dark line so they show on anything.
class _FocusMark extends CustomPainter {
  const _FocusMark(this.at);
  final Offset at;

  @override
  void paint(Canvas canvas, Size size) {
    const half = 15.0, arm = 7.0;
    final path = Path();
    for (final (sx, sy) in const [(-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)]) {
      path
        ..moveTo(at.dx + sx * half, at.dy + sy * (half - arm))
        ..lineTo(at.dx + sx * half, at.dy + sy * half)
        ..lineTo(at.dx + sx * (half - arm), at.dy + sy * half);
    }
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(path, paint..strokeWidth = 3.5..color = const Color(0x66000000));
    canvas.drawPath(path, paint..strokeWidth = 1.75..color = const Color(0xFFFFC24A));
  }

  @override
  bool shouldRepaint(_FocusMark old) => old.at != at;
}
