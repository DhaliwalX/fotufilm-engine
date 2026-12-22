// Temporary side-by-side viewfinder comparison between Halide (left) and Vogel (right)
// with an interactive vertical swipe divider.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../kit/pointers.dart';
import '../theme/theme.dart';
import 'picture.dart';

/// Visible portion of the photograph inside the viewer viewport.
Rect visiblePhotoRect(Rect photoRect, Size viewerSize) {
  final viewport = Offset.zero & viewerSize;
  final clipped = photoRect.intersect(viewport);
  return clipped.isEmpty ? photoRect : clipped;
}

/// X coordinate (in viewer coordinates) of the swipe divider.
double engineCompareDividerX(EditorModel editor, Rect photoRect, Size viewerSize) {
  final visible = visiblePhotoRect(photoRect, viewerSize);
  return visible.left + visible.width * editor.engineCompareSplit;
}

/// Renders Halide on the left and Vogel clipped on the right of [dividerX],
/// supporting both fitted previews and magnified full-resolution detail regions.
class EngineCompareCanvas extends StatelessWidget {
  const EngineCompareCanvas({
    super.key,
    required this.editor,
    required this.doc,
    required this.photoRect,
    required this.viewerSize,
  });

  final EditorModel editor;
  final PhotoDocument doc;
  final Rect photoRect;
  final Size viewerSize;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final dividerX = engineCompareDividerX(editor, photoRect, viewerSize);

    final photo = editor.photoSize;
    final hasDetail = editor.view.magnified(photo) &&
        doc.compareDetailScale == editor.scale &&
        doc.compareDetailRegion != null &&
        doc.compareHalideDetailImage != null &&
        doc.compareVogelDetailImage != null;
    final detailRect = hasDetail ? doc.compareDetailRegion!.shift(photoRect.topLeft) : null;

    Widget buildSide(ui.Image? preview, ui.Image? detail, {required bool fallbackToImport}) {
      final base = preview ?? (fallbackToImport ? doc.importPicture : null);
      return Stack(children: [
        Positioned.fromRect(
          rect: photoRect,
          child: DecoratedBox(
            decoration: const BoxDecoration(boxShadow: [
              BoxShadow(color: Color(0x18000000), blurRadius: 12, offset: Offset(0, 2)),
            ]),
            child: base != null
                ? EnginePicture(base)
                : ColoredBox(color: palette.panel),
          ),
        ),
        if (detail != null && detailRect != null)
          Positioned.fromRect(rect: detailRect, child: EnginePicture(detail)),
      ]);
    }

    return Stack(children: [
      Positioned.fill(
        child: buildSide(doc.compareHalideImage, doc.compareHalideDetailImage, fallbackToImport: true),
      ),
      Positioned.fill(
        child: ClipRect(
          clipper: _RightOfXClipper(dividerX),
          child: buildSide(doc.compareVogelImage, doc.compareVogelDetailImage, fallbackToImport: false),
        ),
      ),
    ]);
  }
}

/// Interactive vertical swipe divider, grab handle, and Halide / Vogel corner badges.
class EngineCompareOverlay extends StatelessWidget {
  const EngineCompareOverlay({
    super.key,
    required this.editor,
    required this.doc,
    required this.photoRect,
    required this.viewerSize,
  });

  final EditorModel editor;
  final PhotoDocument doc;
  final Rect photoRect;
  final Size viewerSize;

  static const double hitWidth = 44;
  static const double _knobSize = 30;

  @override
  Widget build(BuildContext context) {
    final visible = visiblePhotoRect(photoRect, viewerSize);
    if (visible.width < 4 || visible.height < 4) return const SizedBox.shrink();

    final dividerX = visible.left + visible.width * editor.engineCompareSplit;
    final leftWidth = dividerX - visible.left;
    final rightWidth = visible.right - dividerX;

    void updateFromGlobalDelta(double dx) {
      if (visible.width <= 0) return;
      editor.setEngineCompareSplit(editor.engineCompareSplit + dx / visible.width);
    }

    String labelWithMs(String name, double? ms) =>
        ms != null && ms > 0 ? '$name · ${ms.round()} ms' : name;

    final knobTop = visible.top + (visible.height - _knobSize) * 0.5;

    return Stack(children: [
      // Translucent engine pills inside the top corners of the visible photograph.
      if (leftWidth > 72)
        Positioned(
          left: visible.left + 12,
          top: visible.top + 12,
          child: IgnorePointer(
            child: _EnginePill(
              label: labelWithMs('Halide', doc.compareHalideMs),
              accent: const Color(0xFF94A3B8),
            ),
          ),
        ),
      if (rightWidth > 84)
        Positioned(
          right: math.max(0, viewerSize.width - visible.right) + 12,
          top: visible.top + 12,
          child: IgnorePointer(
            child: _EnginePill(
              label: labelWithMs('Vogel (Beta)', doc.compareVogelMs),
              accent: const Color(0xFF38BDF8),
            ),
          ),
        ),
      // Crisp 1.5px split line with subtle shadow for visibility on both dark & bright frames.
      Positioned(
        left: dividerX - 1.5,
        top: visible.top,
        width: 3,
        height: visible.height,
        child: IgnorePointer(
          child: Center(
            child: Container(
              width: 1.5,
              height: visible.height,
              decoration: const BoxDecoration(
                color: Color(0xE6FFFFFF),
                boxShadow: [
                  BoxShadow(color: Color(0x88000000), blurRadius: 3),
                ],
              ),
            ),
          ),
        ),
      ),
      // Draggable hit strip & centered grab handle.
      Positioned(
        left: dividerX - hitWidth * 0.5,
        top: visible.top,
        width: hitWidth,
        height: visible.height,
        child: MouseRegion(
          cursor: SystemMouseCursors.resizeLeftRight,
          child: GestureDetector(
            supportedDevices: pressDevices,
            behavior: HitTestBehavior.opaque,
            onHorizontalDragStart: (_) {},
            onHorizontalDragUpdate: (d) => updateFromGlobalDelta(d.delta.dx),
            onDoubleTap: () => editor.setEngineCompareSplit(0.5),
            child: Stack(children: [
              Positioned(
                left: (hitWidth - _knobSize) * 0.5,
                top: knobTop - visible.top,
                width: _knobSize,
                height: _knobSize,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: const Color(0xCC141416),
                    shape: BoxShape.circle,
                    border: Border.all(color: const Color(0xE6FFFFFF), width: 1.5),
                    boxShadow: const [
                      BoxShadow(color: Color(0x66000000), blurRadius: 6, offset: Offset(0, 1)),
                    ],
                  ),
                  child: const Center(
                    child: CustomPaint(
                      size: Size(14, 10),
                      painter: _ArrowsPainter(),
                    ),
                  ),
                ),
              ),
            ]),
          ),
        ),
      ),
    ]);
  }
}

class _RightOfXClipper extends CustomClipper<Rect> {
  const _RightOfXClipper(this.dividerX);
  final double dividerX;

  @override
  Rect getClip(Size size) {
    final x = dividerX.clamp(0.0, size.width);
    return Rect.fromLTRB(x, 0, size.width, size.height);
  }

  @override
  bool shouldReclip(_RightOfXClipper oldClipper) => oldClipper.dividerX != dividerX;
}

class _EnginePill extends StatelessWidget {
  const _EnginePill({required this.label, required this.accent});
  final String label;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: const Color(0xBA121316),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: const Color(0x33FFFFFF)),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Text(
          label,
          style: editorText(context, size: 11, color: const Color(0xF0FFFFFF)),
        ),
      ]),
    );
  }
}

class _ArrowsPainter extends CustomPainter {
  const _ArrowsPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0xF2FFFFFF)
      ..style = PaintingStyle.fill;
    final cy = size.height * 0.5;
    final left = Path()
      ..moveTo(0, cy)
      ..lineTo(5, cy - 4)
      ..lineTo(5, cy + 4)
      ..close();
    final right = Path()
      ..moveTo(size.width, cy)
      ..lineTo(size.width - 5, cy - 4)
      ..lineTo(size.width - 5, cy + 4)
      ..close();
    canvas.drawPath(left, paint);
    canvas.drawPath(right, paint);
  }

  @override
  bool shouldRepaint(_ArrowsPainter oldDelegate) => false;
}
