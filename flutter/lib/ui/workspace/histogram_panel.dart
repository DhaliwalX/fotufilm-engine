// Lightroom-style HDR Histogram: docked at the top of the right inspector (collapsible + pop-out
// float) and as a floating panel over the canvas. Renders Fotufilm's clean curve/fill multi-view
// plot (`RGB`, `Luma`, `Chroma`, `OKLab L`, `OKLab a/b`) with a split SDR (~60%) | 0 EV | HDR
// (~40%, +1/+2/+3/+4 EV) axis when HDR is active, a live Display Capability Bar + Target Headroom
// marker, clickable Shadow & Highlight/HDR Clipping Warning Triangles, and a synchronized HDR Zone
// Color Bar when the HDR Zone Overlay is active.
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../model/capture.dart';
import '../../model/editor.dart';
import '../../model/histogram.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';

/// False-color stops matching Vogel's `HdrPreviewComposite.slang` and `HostHDR.swift`:
/// `+0..+1` cyan, `+1..+2` green, `+2..+3` yellow, `+3..+4` orange, `>+4` red.
const hdrZoneColors = [
  Color(0xFF00B8D4), // +0..+1 EV
  Color(0xFF4CAF50), // +1..+2 EV
  Color(0xFFFFC107), // +2..+3 EV
  Color(0xFFFF7043), // +3..+4 EV
  Color(0xFFE53935), // >+4 EV
];

const _histogramViews = [
  {'id': 'rgb', 'label': 'RGB'},
  {'id': 'luma', 'label': 'Luma'},
  {'id': 'chroma', 'label': 'Chroma'},
  {'id': 'oklab-l', 'label': 'OKLab L'},
  {'id': 'oklab-ab', 'label': 'OKLab a/b'},
];

/// Determines Lightroom's clipping triangle indicator colour from per-channel `[R, G, B]`
/// clipped pixel counts: white (all 3), yellow/cyan/magenta (2), red/green/blue (1), or null.
Color? clippingIndicatorColor(List<int> rgb, int totalPixels) {
  if (rgb.length < 3 || totalPixels <= 0) return null;
  // Require at least 1 clipped pixel (or >0.005% on large samples) to avoid noise flicker.
  final threshold = math.max(1, (totalPixels * 0.00005).floor());
  final r = rgb[0] >= threshold;
  final g = rgb[1] >= threshold;
  final b = rgb[2] >= threshold;
  if (r && g && b) return const Color(0xFFFFFFFF);
  if (r && g) return const Color(0xFFFFD54F); // Yellow
  if (g && b) return const Color(0xFF4DD0E1); // Cyan
  if (r && b) return const Color(0xFFF06292); // Magenta
  if (r) return const Color(0xFFEF5350); // Red
  if (g) return const Color(0xFF66BB6A); // Green
  if (b) return const Color(0xFF42A5F5); // Blue
  return null;
}

/// Lightroom-style Histogram card docked at the top of the right Inspector column.
class DockedHistogramCard extends StatefulWidget {
  const DockedHistogramCard({super.key, required this.editor});
  final EditorModel editor;

  @override
  State<DockedHistogramCard> createState() => _DockedHistogramCardState();
}

class _DockedHistogramCardState extends State<DockedHistogramCard> {
  bool _log = true;

  @override
  void initState() {
    super.initState();
    HistogramPanel.view.addListener(_viewChanged);
    widget.editor.attachDockedHistogram(true);
  }

  @override
  void didUpdateWidget(DockedHistogramCard old) {
    super.didUpdateWidget(old);
    if (!identical(old.editor, widget.editor)) {
      old.editor.attachDockedHistogram(false);
      widget.editor.attachDockedHistogram(true);
    }
  }

  @override
  void dispose() {
    widget.editor.attachDockedHistogram(false);
    HistogramPanel.view.removeListener(_viewChanged);
    super.dispose();
  }

  void _viewChanged() => setState(() {});

  @override
  Widget build(BuildContext context) {
    final editor = widget.editor;
    final palette = Palette.of(context);
    final collapsed = editor.histogramCollapsed;
    final data = editor.histogram;
    final view = HistogramView.all[HistogramPanel.view.value] ?? HistogramView.all['rgb']!;
    final hdrActive = (data?.hdrActive ?? false) || (editor.hdrActive && editor.printHdrEnabled);
    final labels = editor.catalogue.module['HISTOGRAM'] as Json? ?? const {};
    final views = ((labels['views'] as List?) ?? _histogramViews).cast<Map>();
    final muted = editorText(context, size: TextSizes.caption, color: palette.muted);

    return Container(
      decoration: BoxDecoration(
        color: palette.panel,
        border: Border(bottom: BorderSide(color: palette.border)),
      ),
      padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: editor.toggleHistogramCollapsed,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                AppIcon(collapsed ? 'chevronRight' : 'chevronDown',
                    size: 14, color: palette.text),
                const SizedBox(width: 4),
                Text(labels['title'] as String? ?? 'Histogram',
                    style: editorText(context, size: TextSizes.section, weight: FontWeight.w700)),
              ]),
            ),
          ),
          if (hdrActive) ...[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: palette.accent.withValues(alpha: .18),
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: palette.accent.withValues(alpha: .45), width: 0.7),
              ),
              child: Text(
                data != null && data.peakStops > 0.05
                    ? 'HDR +${data.peakStops.toStringAsFixed(1)}'
                    : 'HDR',
                style: editorText(context,
                    size: 9.5, weight: FontWeight.w700, color: palette.accent),
              ),
            ),
          ],
          const Spacer(),
          if (!collapsed) ...[
            SizedBox(
              width: 82,
              child: PickerField<String>(
                value: HistogramPanel.view.value,
                options: [
                  for (final v in views) PickerOption(v['id'] as String, v['label'] as String),
                ],
                onChanged: (v) => HistogramPanel.view.value = v,
              ),
            ),
            const SizedBox(width: 4),
            GestureDetector(
              onTap: () => setState(() => _log = !_log),
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                  decoration: BoxDecoration(
                    color: palette.text.withValues(alpha: .06),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(_log ? 'Log' : 'Lin', style: muted),
                ),
              ),
            ),
            const SizedBox(width: 2),
          ],
          QuietButton(
            icon: 'popOut',
            tooltip: 'Pop out floating histogram',
            onPressed: () => editor.setHistogramDocked(false),
            iconSize: 14,
          ),
        ]),
        if (!collapsed) ...[
          const SizedBox(height: 6),
          SizedBox(
            height: hdrActive && (view.id == 'rgb' || view.id == 'luma') ? 132 : 112,
            child: _LightroomHistogramPlot(
              data: data,
              view: view,
              log: _log,
              decorated: false,
              compactHeader: true,
              editor: editor,
            ),
          ),
        ],
        // Folding the histogram away keeps it.
        CaptureLines(doc: editor.active),
      ]),
    );
  }
}

/// How the photograph was taken, under the histogram: the exposure across it, then the camera and
/// the lens. A movie has none; a photograph without records says so, so nothing below it moves.
class CaptureLines extends StatelessWidget {
  const CaptureLines({super.key, required this.doc});
  final PhotoDocument? doc;

  @override
  Widget build(BuildContext context) {
    final doc = this.doc;
    if (doc == null || doc.descriptor['video'] is Map) return const SizedBox.shrink();
    final palette = Palette.of(context);
    final capture = CaptureInfo.of(doc.descriptor);
    final exposure = capture?.exposure ?? const <String>[];
    final taken = [?capture?.camera, ?capture?.lens].join('  ·  ');
    final muted = editorText(context, size: TextSizes.caption, color: palette.muted);
    return HoverTip(
      message: capture?.details,
      child: Padding(
        key: const ValueKey('capture-info'),
        padding: const EdgeInsets.only(top: 6),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 2, children: [
          if (exposure.isEmpty)
            Text('No exposure data', style: muted)
          else
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                for (final value in exposure)
                  Flexible(
                    child: Text(value,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: editorText(context, size: TextSizes.label)),
                  ),
              ],
            ),
          Text(taken, maxLines: 1, overflow: TextOverflow.ellipsis, style: muted),
        ]),
      ),
    );
  }
}

class HistogramPanel extends StatefulWidget {
  const HistogramPanel({
    super.key,
    required this.data,
    required this.onClose,
    this.labels,
    this.editor,
  });
  final HistogramData? data;
  final VoidCallback onClose;
  final EditorModel? editor;

  /// The catalogue's HISTOGRAM wording: the title, the views and modes.
  final Json? labels;

  /// The view shown, kept while the panel closes and opens again, as the web panel's is.
  static final view = ValueNotifier('rgb');

  @override
  State<HistogramPanel> createState() => _HistogramPanelState();
}

class _HistogramPanelState extends State<HistogramPanel> {
  static const _headerHeight = 38.0;
  static const _minSize = Size(220, 150);

  Rect _rect = Metrics.histogramRect;
  bool _log = true;
  bool _small = false;

  String get _view => HistogramPanel.view.value;

  @override
  void initState() {
    super.initState();
    HistogramPanel.view.addListener(_viewChanged);
  }

  @override
  void dispose() {
    HistogramPanel.view.removeListener(_viewChanged);
    super.dispose();
  }

  void _viewChanged() => setState(() {});

  void _move(Offset delta) => setState(() => _rect = _rect.shift(delta));

  /// The arrow keys move or resize it 8 points, 32 with Shift.
  static Offset _keyed(Offset direction, bool shift) => direction * (shift ? 32 : 8);

  void _resize(Offset delta) => setState(() => _rect = Rect.fromLTWH(
        _rect.left,
        _rect.top,
        math.max(_minSize.width, _rect.width + delta.dx),
        math.max(_minSize.height, _rect.height + delta.dy),
      ));

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final labels = widget.labels ?? const {};
    // A small dead band keeps the controls from flickering at the boundary.
    _small = _small
        ? _rect.width < 340 || _rect.height < 200
        : _rect.width < 320 || _rect.height < 180;
    final views = ((labels['views'] as List?) ?? _histogramViews).cast<Map>();
    final view = HistogramView.all[_view]!;
    return Positioned.fromRect(
      rect: _rect,
      child: Container(
        decoration: BoxDecoration(
          color: palette.panel,
          borderRadius: BorderRadius.circular(10),
          boxShadow: const [BoxShadow(color: Color(0x22000000), blurRadius: 30, offset: Offset(0, 8))],
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(children: [
          Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (!_small)
              MouseRegion(
                cursor: SystemMouseCursors.move,
                child: GestureDetector(
                  onPanUpdate: (d) => _move(d.delta),
                  child: Container(
                    height: _headerHeight,
                    color: const Color(0x00000000),
                    padding: const EdgeInsets.fromLTRB(12, 6, 8, 4),
                    child: Row(children: [
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: KeyTarget(
                            label: labels['move'] as String? ?? 'Move histogram',
                            onNudge: (direction, shift) => _move(_keyed(direction, shift)),
                            child: Text(labels['title'] as String? ?? 'Histogram',
                                overflow: TextOverflow.ellipsis,
                                style: editorText(context, weight: FontWeight.w700)),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 104,
                        child: PickerField<String>(
                          value: _view,
                          options: [
                            for (final v in views)
                              PickerOption(v['id'] as String, v['label'] as String),
                          ],
                          onChanged: (v) => HistogramPanel.view.value = v,
                        ),
                      ),
                      const SizedBox(width: 6),
                      SizedBox(
                        width: 80,
                        child: PickerField<bool>(
                          value: _log,
                          options: const [PickerOption(true, 'Log'), PickerOption(false, 'Linear')],
                          onChanged: (v) => setState(() => _log = v),
                        ),
                      ),
                      if (widget.editor != null) ...[
                        const SizedBox(width: 4),
                        QuietButton(
                          icon: 'dockRight',
                          tooltip: 'Dock histogram in inspector',
                          onPressed: () => widget.editor!.setHistogramDocked(true),
                          iconSize: 15,
                        ),
                      ],
                      const SizedBox(width: 4),
                      QuietButton(
                          icon: 'close',
                          tooltip: labels['close'] as String? ?? 'Close histogram',
                          onPressed: widget.onClose,
                          iconSize: 16),
                    ]),
                  ),
                ),
              ),
            Expanded(
              child: MouseRegion(
                cursor: _small ? SystemMouseCursors.move : MouseCursor.defer,
                child: GestureDetector(
                  onPanUpdate: _small ? (d) => _move(d.delta) : null,
                  child: Padding(
                    padding: _small ? const EdgeInsets.all(6) : const EdgeInsets.fromLTRB(10, 4, 16, 14),
                    child: _LightroomHistogramPlot(
                      data: widget.data,
                      view: view,
                      log: _log,
                      decorated: !_small,
                      compactHeader: _small,
                      editor: widget.editor,
                    ),
                  ),
                ),
              ),
            ),
            if (!_small)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 30, 8),
                child: CaptureLines(doc: widget.editor?.active),
              ),
          ]),
          Positioned(
            right: 2,
            bottom: 2,
            child: MouseRegion(
              cursor: SystemMouseCursors.resizeUpLeftDownRight,
              child: KeyTarget(
                label: labels['resize'] as String? ?? 'Resize histogram',
                onNudge: (direction, shift) => _resize(_keyed(direction, shift)),
                child: GestureDetector(
                  onPanUpdate: (d) => _resize(d.delta),
                  child: SizedBox(
                    width: 28,
                    height: 28,
                    // A graph-only panel keeps an invisible corner, so it can always be enlarged.
                    child: _small ? null : CustomPaint(painter: _ResizeGrip(palette.muted)),
                  ),
                ),
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

/// Shared Lightroom-style plot with split SDR/HDR axis, Display Capability Bar, synchronized HDR
/// Zone Color Bar, and clickable Shadow & Highlight/HDR Clipping Warning Triangles.
class _LightroomHistogramPlot extends StatelessWidget {
  const _LightroomHistogramPlot({
    required this.data,
    required this.view,
    required this.log,
    required this.decorated,
    required this.compactHeader,
    this.editor,
  });

  final HistogramData? data;
  final HistogramView view;
  final bool log;
  final bool decorated;
  final bool compactHeader;
  final EditorModel? editor;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final colors = histogramColors(palette.dark);
    final muted = editorText(context, size: TextSizes.caption, color: palette.muted);
    final isSplitHdr = (view.id == 'rgb' || view.id == 'luma') &&
        ((data?.hdrActive ?? false) || (editor?.hdrActive == true && editor?.printHdrEnabled == true));
    final targetStops = data?.targetHeadroomStops ?? editor?.targetHeadroomStops ?? 3.0;
    final displayStops = math.max(
        data?.displayHeadroomStops ?? 0.0, editor?.displayHeadroomStops ?? 0.0);
    final showZoneBar = isSplitHdr && (editor?.hdrZoneOverlay ?? false);

    final shadowColor = data != null ? clippingIndicatorColor(data!.shadowClip, data!.count) : null;
    final highlightCounts = data == null
        ? const [0, 0, 0]
        : (isSplitHdr ? data!.hdrTargetClip : data!.sdrClip);
    final highlightColor =
        data != null ? clippingIndicatorColor(highlightCounts, data!.count) : null;
    final shadowActive = editor?.shadowClipOverlay ?? false;
    final highlightActive = editor?.highlightClipOverlay ?? false;

    final leftInset = decorated ? 34.0 : 2.0;

    final graph = Stack(children: [
      Positioned.fill(
        child: Opacity(
          opacity: data == null ? .55 : 1,
          child: CustomPaint(
            size: Size.infinite,
            painter: _HistogramPainter(
              data,
              view,
              log,
              palette,
              colors: colors,
              decorated: decorated,
              labelStyle: muted,
              splitHdr: isSplitHdr,
              targetHeadroomStops: targetStops,
              displayHeadroomStops: displayStops,
            ),
          ),
        ),
      ),
      if (editor != null && (view.id == 'rgb' || view.id == 'luma')) ...[
        Positioned(
          left: leftInset + 2,
          top: 2,
          child: _ClippingTriangleButton(
            isShadow: true,
            clipColor: shadowColor,
            overlayActive: shadowActive,
            palette: palette,
            tooltip: shadowActive
                ? 'Hide shadow clipping overlay'
                : 'Show shadow clipping overlay (blue)',
            onTap: () => editor!.setShadowClipOverlay(!shadowActive),
          ),
        ),
        Positioned(
          right: 4,
          top: 2,
          child: _ClippingTriangleButton(
            isShadow: false,
            clipColor: highlightColor,
            overlayActive: highlightActive,
            palette: palette,
            tooltip: highlightActive
                ? 'Hide highlight clipping overlay'
                : isSplitHdr
                    ? 'Show HDR highlight clipping overlay (red)'
                    : 'Show highlight clipping overlay (red)',
            onTap: () => editor!.setHighlightClipOverlay(!highlightActive),
          ),
        ),
      ],
    ]);

    if (!decorated && !compactHeader) {
      return Semantics(label: view.description, child: graph);
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (decorated)
        SizedBox(
          height: 14,
          child: Row(children: [
            Expanded(child: Text('Pixel count', style: muted)),
            for (final (i, (label, color)) in view.legend.indexed) ...[
              if (i > 0) const SizedBox(width: 8),
              Text(label, style: muted.copyWith(color: colors[color])),
            ],
          ]),
        ),
      Expanded(
        child: Container(
          decoration: compactHeader
              ? BoxDecoration(
                  color: palette.dark
                      ? const Color(0x28000000)
                      : const Color(0x0D000000),
                  borderRadius: BorderRadius.circular(5),
                  border: Border.all(color: palette.border, width: 0.7),
                )
              : null,
          clipBehavior: compactHeader ? Clip.antiAlias : Clip.none,
          child: Semantics(
            label: '${view.description}, ${log ? 'logarithmic' : 'linear'} pixel counts',
            child: graph,
          ),
        ),
      ),
      if (isSplitHdr) ...[
        const SizedBox(height: 3),
        Padding(
          padding: EdgeInsets.only(left: leftInset, right: 3),
          child: SizedBox(
            height: showZoneBar ? 13 : 7,
            child: CustomPaint(
              painter: _DisplayCapabilityBarPainter(
                palette: palette,
                displayHeadroomStops: displayStops,
                targetHeadroomStops: targetStops,
                showZoneColors: showZoneBar,
              ),
            ),
          ),
        ),
        Padding(
          padding: EdgeInsets.only(left: leftInset, right: 3, top: 2),
          child: SizedBox(
            height: 12,
            child: CustomPaint(
              painter: _HdrScaleTicksPainter(
                style: muted.copyWith(fontSize: 8.5),
                palette: palette,
              ),
            ),
          ),
        ),
      ] else ...[
        Container(
          margin: EdgeInsets.only(left: leftInset, right: 3, top: 3),
          height: 4,
          decoration: view.centered
              ? null
              : const BoxDecoration(
                  gradient: LinearGradient(colors: [Color(0xFF000000), Color(0xFFFFFFFF)]),
                ),
          child: view.centered
              ? Center(child: Container(width: 1, color: palette.muted))
              : null,
        ),
        Padding(
          padding: EdgeInsets.only(left: leftInset, right: 3, top: 1),
          child: SizedBox(
            height: 12,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                for (final t in view.ticks) Text(t, style: muted.copyWith(fontSize: 8.5)),
              ],
            ),
          ),
        ),
      ],
    ]);
  }
}

/// Clickable Lightroom clipping warning triangle at top-left (shadows) and top-right (highlights).
class _ClippingTriangleButton extends StatelessWidget {
  const _ClippingTriangleButton({
    required this.isShadow,
    required this.clipColor,
    required this.overlayActive,
    required this.palette,
    required this.tooltip,
    required this.onTap,
  });

  final bool isShadow;
  final Color? clipColor;
  final bool overlayActive;
  final Palette palette;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => HoverTip(
        message: tooltip,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: Container(
              width: 16,
              height: 16,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: overlayActive
                    ? (isShadow ? const Color(0x443B82F6) : const Color(0x44EF4444))
                    : const Color(0x22000000),
                borderRadius: BorderRadius.circular(3),
                border: Border.all(
                  color: overlayActive
                      ? (isShadow ? const Color(0xFF60A5FA) : const Color(0xFFF87171))
                      : palette.border,
                  width: overlayActive ? 1.1 : 0.7,
                ),
              ),
              child: CustomPaint(
                size: const Size(8, 8),
                painter: _TrianglePainter(
                  fill: clipColor ?? palette.muted.withValues(alpha: .35),
                  filled: clipColor != null,
                ),
              ),
            ),
          ),
        ),
      );
}

class _TrianglePainter extends CustomPainter {
  const _TrianglePainter({required this.fill, required this.filled});
  final Color fill;
  final bool filled;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(size.width / 2, 0.5)
      ..lineTo(size.width - 0.5, size.height - 0.5)
      ..lineTo(0.5, size.height - 0.5)
      ..close();
    canvas.drawPath(
      path,
      Paint()
        ..color = fill
        ..style = filled ? PaintingStyle.fill : PaintingStyle.stroke
        ..strokeWidth = 1.1,
    );
  }

  @override
  bool shouldRepaint(_TrianglePainter old) => old.fill != fill || old.filled != filled;
}

/// Lightroom Display Capability Bar + Target Headroom marker + synchronized HDR Zone Color Bar
/// aligned directly under the 60% SDR | 40% HDR (`+1/+2/+3/+4 EV`) split.
class _DisplayCapabilityBarPainter extends CustomPainter {
  const _DisplayCapabilityBarPainter({
    required this.palette,
    required this.displayHeadroomStops,
    required this.targetHeadroomStops,
    required this.showZoneColors,
  });

  final Palette palette;
  final double displayHeadroomStops;
  final double targetHeadroomStops;
  final bool showZoneColors;

  static const sdrFraction = 0.60;

  @override
  void paint(Canvas canvas, Size size) {
    final splitX = size.width * sdrFraction;
    final hdrW = size.width - splitX;
    final barH = showZoneColors ? 6.0 : size.height;

    // SDR tonal ramp on the left 60%.
    final sdrRect = Rect.fromLTWH(0, 0, splitX - 1, barH);
    canvas.drawRect(
      sdrRect,
      Paint()
        ..shader = const LinearGradient(colors: [Color(0xFF000000), Color(0xFFFFFFFF)])
            .createShader(sdrRect),
    );

    // HDR Display Capability Bar across the right 40% (+0 .. +4 EV).
    final capFrac = (displayHeadroomStops / 4.0).clamp(0.0, 1.0);
    final capW = hdrW * capFrac;

    // Background (beyond current display capability) with subtle diagonal hatch.
    final hdrRect = Rect.fromLTWH(splitX + 1, 0, math.max(0, hdrW - 1), barH);
    canvas.drawRect(hdrRect, Paint()..color = palette.muted.withValues(alpha: .16));
    canvas.save();
    canvas.clipRect(hdrRect);
    final hatch = Paint()
      ..color = palette.muted.withValues(alpha: .32)
      ..strokeWidth = 0.8;
    for (var x = splitX + capW; x < size.width + barH; x += 4.5) {
      canvas.drawLine(Offset(x, barH), Offset(x + barH, 0), hatch);
    }
    canvas.restore();

    // Active display capability fill (0 EV .. displayHeadroomStops).
    if (capW > 1) {
      canvas.drawRect(
        Rect.fromLTWH(splitX + 1, 0, math.max(0, capW - 1), barH),
        Paint()..color = palette.accent.withValues(alpha: .82),
      );
    }

    // Target Headroom vertical marker tick.
    final targetX = splitX + hdrW * (targetHeadroomStops / 4.0).clamp(0.0, 1.0);
    canvas.drawLine(
      Offset(targetX, -1),
      Offset(targetX, barH + 1),
      Paint()
        ..color = palette.text
        ..strokeWidth = 1.5,
    );

    // Synchronized Lightroom HDR Zone Color Bar directly beneath the capability track.
    if (showZoneColors) {
      final zoneTop = barH + 2;
      final zoneH = math.max(3.0, size.height - zoneTop);
      final stopW = hdrW / 4.0;
      for (var s = 0; s < 4; s++) {
        canvas.drawRect(
          Rect.fromLTWH(splitX + 1 + s * stopW, zoneTop, math.max(0, stopW - 1), zoneH),
          Paint()..color = hdrZoneColors[s],
        );
      }
    }
  }

  @override
  bool shouldRepaint(_DisplayCapabilityBarPainter old) =>
      old.palette != palette ||
      old.displayHeadroomStops != displayHeadroomStops ||
      old.targetHeadroomStops != targetHeadroomStops ||
      old.showZoneColors != showZoneColors;
}

class _HdrScaleTicksPainter extends CustomPainter {
  const _HdrScaleTicksPainter({required this.style, required this.palette});
  final TextStyle style;
  final Palette palette;

  static const sdrFraction = 0.60;

  @override
  void paint(Canvas canvas, Size size) {
    final splitX = size.width * sdrFraction;
    final hdrW = size.width - splitX;
    void paintLabel(String text, double cx, {bool accent = false, bool leftEdge = false, bool rightEdge = false}) {
      final tp = TextPainter(
        text: TextSpan(
            text: text,
            style: accent ? style.copyWith(color: palette.text, fontWeight: FontWeight.w600) : style),
        textDirection: TextDirection.ltr,
      )..layout();
      final x = (leftEdge
          ? 0.0
          : rightEdge
              ? size.width - tp.width
              : (cx - tp.width / 2).clamp(0.0, math.max(0.0, size.width - tp.width))).toDouble();
      tp.paint(canvas, Offset(x, 0));
    }

    paintLabel('0', 0, leftEdge: true);
    paintLabel('50%', splitX * 0.5);
    paintLabel('0 EV', splitX, accent: true);
    paintLabel('+1', splitX + hdrW * 0.25);
    paintLabel('+2', splitX + hdrW * 0.50);
    paintLabel('+3', splitX + hdrW * 0.75);
    paintLabel('+4', size.width, rightEdge: true);
  }

  @override
  bool shouldRepaint(_HdrScaleTicksPainter old) => old.style != style || old.palette != palette;
}

/// The histogram's colours by name.
Map<String, Color> histogramColors(bool dark) => dark
    ? const {
        'red': Color(0xFFF08791),
        'green': Color(0xFF76C994),
        'blue': Color(0xFF89B1F4),
        'luma': Color(0xFFD6DBE5),
        'a': Color(0xFFEC90BF),
        'b': Color(0xFFE6C060),
      }
    : const {
        'red': Color(0xFFCD525C),
        'green': Color(0xFF2E8853),
        'blue': Color(0xFF467BDD),
        'luma': Color(0xFF666D78),
        'a': Color(0xFFAE457E),
        'b': Color(0xFF987019),
      };

class _HistogramPainter extends CustomPainter {
  _HistogramPainter(
    this.data,
    this.view,
    this.log,
    this.palette, {
    required this.colors,
    required this.decorated,
    required this.labelStyle,
    required this.splitHdr,
    required this.targetHeadroomStops,
    required this.displayHeadroomStops,
  });

  final HistogramData? data;
  final HistogramView view;
  final bool log;
  final Palette palette;
  final Map<String, Color> colors;

  /// The count axis and its labels; a compact panel draws the curves alone.
  final bool decorated;
  final TextStyle labelStyle;
  final bool splitHdr;
  final double targetHeadroomStops;
  final double displayHeadroomStops;

  static const _sdrFraction = 0.60;
  // Exact linear-light bin-width continuity ratio across 0 EV (L = 1.0):
  //   ΔL_SDR(255) = 1 - ((255/256 + 0.055) / 1.055)^2.4 = 0.00886728
  //   ΔL_HDR(256) = 2^(1/32) - 1                         = 0.02189715
  // Normalizing HDR bins (256..383) to SDR bin-255 density eliminates the ~2.47x step jump
  // when a continuous highlight distribution crosses SDR diffuse white into HDR.
  static const _hdrBinDensityScale = 0.00886728 / 0.02189715;

  @override
  void paint(Canvas canvas, Size size) {
    final data = this.data;
    if (data == null || data.count == 0) return;
    final left = decorated ? 34.0 : 2.0;
    final right = math.max(left + 1, size.width - 3);
    final top = decorated ? 8.0 : 4.0;
    final bottom = size.height - (decorated ? 6 : 2);
    final plotW = right - left;
    final useSplit = splitHdr && data.hasHdrBins && (view.id == 'rgb' || view.id == 'luma');
    final splitX = left + plotW * _sdrFraction;
    final hdrW = right - splitX;

    // Split SDR | HDR backdrop tint, 0 EV divider, 1-stop HDR columns, and Target Headroom rule.
    if (useSplit) {
      canvas.drawRect(
        Rect.fromLTRB(splitX, top, right, bottom),
        Paint()..color = palette.text.withValues(alpha: palette.dark ? .04 : .03),
      );
      // Dim region beyond current display EDR capability slightly inside the HDR area.
      final capX = splitX + hdrW * (displayHeadroomStops / 4.0).clamp(0.0, 1.0);
      if (capX < right - 1) {
        canvas.drawRect(
          Rect.fromLTRB(capX, top, right, bottom),
          Paint()..color = palette.text.withValues(alpha: palette.dark ? .035 : .025),
        );
      }
      // Subtle 1-stop vertical grid lines (+1, +2, +3 EV).
      final stopGrid = Paint()
        ..color = palette.border.withValues(alpha: .65)
        ..strokeWidth = 0.6;
      for (var s = 1; s <= 3; s++) {
        final sx = splitX + hdrW * (s / 4.0);
        canvas.drawLine(Offset(sx, top), Offset(sx, bottom), stopGrid);
      }
      // Crisp vertical 0 EV divider line between SDR and HDR zones.
      canvas.drawLine(
        Offset(splitX, top),
        Offset(splitX, bottom),
        Paint()
          ..color = palette.muted.withValues(alpha: .65)
          ..strokeWidth = 1.0,
      );
      // Dashed Target Headroom guide line.
      final targetX = splitX + hdrW * (targetHeadroomStops / 4.0).clamp(0.0, 1.0);
      final targetPaint = Paint()
        ..color = palette.accent.withValues(alpha: .55)
        ..strokeWidth = 1.0;
      for (var dy = top; dy < bottom; dy += 6) {
        canvas.drawLine(Offset(targetX, dy), Offset(targetX, math.min(bottom, dy + 3)), targetPaint);
      }
    }

    // Normalize HDR bin density to SDR bin-255 width at 0 EV and smooth continuously across the seam.
    final values = <int, List<double>>{};
    for (final c in view.channels) {
      final raw = data.channels[c];
      if (useSplit && raw.length >= 384) {
        final density = List<double>.generate(
          384,
          (i) => i < 256 ? raw[i].toDouble() : raw[i].toDouble() * _hdrBinDensityScale,
          growable: false,
        );
        values[c] = smoothHistogram(density);
      } else {
        values[c] = smoothHistogram(raw.length > 256 ? raw.sublist(0, 256) : raw);
      }
    }

    final peak = values.values.expand((v) => v).fold(1.0, math.max);
    final axis = histogramCountAxis(peak, log: log);

    double xAt(double index) {
      if (!useSplit) {
        return left + index / 255.0 * plotW;
      }
      if (index <= 255.0) {
        return left + (index / 255.5) * (splitX - left);
      }
      return splitX + ((index - 255.5) / 127.5) * hdrW;
    }

    double y(double v) => bottom - v * (bottom - top);
    double height(double count) => histogramCountHeight(count, axis.max, log: log);

    if (decorated) {
      final grid = Paint()
        ..color = palette.border
        ..strokeWidth = .6;
      var lastY = double.infinity;
      for (final count in axis.ticks) {
        final at = y(height(count));
        if (lastY - at < 15 && count != axis.max) continue;
        lastY = at;
        final label = TextPainter(
          text: TextSpan(text: histogramTickLabel(count), style: labelStyle),
          textDirection: TextDirection.ltr,
        )..layout();
        label.paint(canvas, Offset(left - 5 - label.width, at - label.height / 2));
        canvas.drawLine(Offset(left, at), Offset(right, at), grid);
      }
      if (view.centered) {
        final dash = Paint()
          ..color = palette.muted.withValues(alpha: .45)
          ..strokeWidth = 1;
        for (var d = top; d < bottom; d += 7) {
          canvas.drawLine(
              Offset(xAt(127.5), d), Offset(xAt(127.5), math.min(bottom, d + 3)), dash);
        }
      }
    }

    for (final c in view.channels) {
      final color = colors[histogramPalette[c]]!;
      final heights = [for (final v in values[c]!) height(v)];
      final curve = _trace(heights, xAt, y);
      final fill = Path.from(curve)
        ..lineTo(right, bottom)
        ..lineTo(left, bottom)
        ..close();
      canvas.drawPath(fill, Paint()..color = color.withValues(alpha: .13));
      canvas.drawPath(
          curve,
          Paint()
            ..color = color
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.35);
    }
  }

  /// Quadratic midpoints stay inside adjacent values, so smoothing cannot overshoot.
  static Path _trace(List<double> values, double Function(double) x, double Function(double) y) {
    final path = Path()..moveTo(x(0), y(values[0]));
    for (var i = 1; i < values.length; i++) {
      final p = i - 1;
      path.quadraticBezierTo(x(p.toDouble()), y(values[p]), (x(p.toDouble()) + x(i.toDouble())) / 2,
          (y(values[p]) + y(values[i])) / 2);
    }
    final last = values.length - 1;
    path.lineTo(x(last.toDouble()), y(values[last]));
    return path;
  }

  @override
  bool shouldRepaint(_HistogramPainter old) =>
      old.data != data ||
      old.view != view ||
      old.log != log ||
      old.palette != palette ||
      old.decorated != decorated ||
      old.splitHdr != splitHdr ||
      old.targetHeadroomStops != targetHeadroomStops ||
      old.displayHeadroomStops != displayHeadroomStops;
}

/// The corner's diagonal hatching.
class _ResizeGrip extends CustomPainter {
  _ResizeGrip(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1;
    for (var d = 4.0; d <= 12; d += 4) {
      canvas.drawLine(Offset(size.width - 4, size.height - 4 - d),
          Offset(size.width - 4 - d, size.height - 4), paint);
    }
  }

  @override
  bool shouldRepaint(_ResizeGrip old) => old.color != color;
}
