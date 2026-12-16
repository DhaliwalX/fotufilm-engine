// Debug-build-only canvas overlay painting detected negative frame boundaries over the scan.
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../../model/frame_boundary_debug.dart';
import '../theme/theme.dart';

class FrameBoundaryOverlay extends StatelessWidget {
  const FrameBoundaryOverlay({super.key, required this.editor});
  final EditorModel editor;

  @override
  Widget build(BuildContext context) {
    if (!kDebugMode) return const SizedBox.shrink();
    final tool = editor.frameDebug;
    final report = tool.report;
    if (report == null) return const SizedBox.shrink();

    final edit = editor.edit;
    final windowQuad = tool.showWindow ? orientScanQuad(report.windowQuad, edit) : null;
    final filmQuad = tool.showFilm ? orientScanQuad(report.filmQuad, edit) : null;
    final pictureQuad = tool.showPicture ? orientScanQuad(report.pictureQuad, edit) : null;
    final rebateQuads = tool.showRebate
        ? [for (final q in report.rebateQuads) orientScanQuad(q, edit)]
        : const <List<Offset>>[];
    final legacyQuad = (tool.showLegacy && report.legacyBounds != null)
        ? orientScanRect(report.legacyBounds!, edit)
        : null;

    final lampSummary = [
      for (final e in const [('L', 'left'), ('R', 'right'), ('T', 'top'), ('B', 'bottom')])
        if ((report.lampTrim[e.$2] ?? 0) > 0) '${e.$1}:${report.lampTrim[e.$2]}',
    ].join(',');
    final rebSummary = [
      for (final e in const [('L', 'left'), ('R', 'right'), ('T', 'top'), ('B', 'bottom')])
        if ((report.rebateTrim[e.$2] ?? 0) > 0) '${e.$1}:${report.rebateTrim[e.$2]}',
    ].join(',');
    final badge = [
      '${report.angleDegrees >= 0 ? '+' : ''}${report.angleDegrees.toStringAsFixed(1)}°',
      if (lampSummary.isNotEmpty) 'lamp $lampSummary',
      if (rebSummary.isNotEmpty) 'rebate $rebSummary',
      'base: ${report.baseSource}',
    ].join('  •  ');

    return IgnorePointer(
      child: Stack(fit: StackFit.expand, children: [
        CustomPaint(
          size: Size.infinite,
          painter: _FrameBoundaryPainter(
            windowQuad: windowQuad,
            filmQuad: filmQuad,
            pictureQuad: pictureQuad,
            rebateQuads: rebateQuads,
            legacyQuad: legacyQuad,
          ),
        ),
        Positioned(
          top: 10,
          left: 10,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
            decoration: BoxDecoration(
              color: const Color(0xCC181A1F),
              borderRadius: BorderRadius.circular(5),
              border: Border.all(color: const Color(0x38FFFFFF)),
            ),
            child: Text(
              badge,
              style: editorText(
                context,
                size: TextSizes.caption,
                color: const Color(0xFFF0F2F5),
              ),
            ),
          ),
        ),
      ]),
    );
  }
}

class _FrameBoundaryPainter extends CustomPainter {
  const _FrameBoundaryPainter({
    this.windowQuad,
    this.filmQuad,
    this.pictureQuad,
    this.rebateQuads = const [],
    this.legacyQuad,
  });

  final List<Offset>? windowQuad;
  final List<Offset>? filmQuad;
  final List<Offset>? pictureQuad;
  final List<List<Offset>> rebateQuads;
  final List<Offset>? legacyQuad;

  static const colorWindow = Color(0xFF38D9F5); // Cyan
  static const colorLegacy = Color(0xFFFF9F2E); // Orange
  static const colorFilm = Color(0xFFFFDC28); // Yellow
  static const colorRebate = Color(0xFFFF3CDC); // Magenta
  static const colorPicture = Color(0xFF3CFF5A); // Lime

  Path _pathFor(List<Offset> q, Size size) {
    final pts = [for (final p in q) Offset(p.dx * size.width, p.dy * size.height)];
    return Path()..addPolygon(pts, true);
  }

  void _strokeQuad(Canvas canvas, Size size, List<Offset> quad, Color color, double width,
      {bool dashed = false, Color? fill}) {
    final path = _pathFor(quad, size);
    if (fill != null) {
      canvas.drawPath(path, Paint()..color = fill);
    }
    final halo = Paint()
      ..color = const Color(0x99000000)
      ..style = PaintingStyle.stroke
      ..strokeWidth = width + 1.8
      ..strokeJoin = StrokeJoin.miter;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeJoin = StrokeJoin.miter;
    if (!dashed) {
      canvas.drawPath(path, halo);
      canvas.drawPath(path, stroke);
      return;
    }
    for (final metric in path.computeMetrics()) {
      for (var d = 0.0; d < metric.length; d += 11.0) {
        final seg = metric.extractPath(d, math.min(d + 6.5, metric.length));
        canvas.drawPath(seg, halo);
        canvas.drawPath(seg, stroke);
      }
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 1 || size.height <= 1) return;
    if (windowQuad != null) {
      _strokeQuad(canvas, size, windowQuad!, colorWindow, 1.4, dashed: true);
    }
    if (legacyQuad != null) {
      _strokeQuad(canvas, size, legacyQuad!, colorLegacy, 1.5, dashed: true);
    }
    if (filmQuad != null) {
      _strokeQuad(canvas, size, filmQuad!, colorFilm, 1.5);
    }
    for (final rq in rebateQuads) {
      _strokeQuad(canvas, size, rq, colorRebate, 1.6, fill: const Color(0x33FF3CDC));
    }
    if (pictureQuad != null) {
      _strokeQuad(canvas, size, pictureQuad!, colorPicture, 2.2);
    }
  }

  @override
  bool shouldRepaint(_FrameBoundaryPainter old) =>
      old.windowQuad != windowQuad ||
      old.filmQuad != filmQuad ||
      old.pictureQuad != pictureQuad ||
      old.rebateQuads != rebateQuads ||
      old.legacyQuad != legacyQuad;
}
