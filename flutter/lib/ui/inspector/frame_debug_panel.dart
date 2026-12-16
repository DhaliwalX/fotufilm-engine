// Debug-build-only inspector panel for negative frame boundary detection and film base A/B checks.
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/widgets.dart';

import '../kit/kit.dart';
import '../theme/theme.dart';
import 'controls.dart';

List<Widget> frameDebugPanel(InspectorControls c) {
  if (!kDebugMode) return const [];
  final tool = c.editor.frameDebug;
  final report = tool.report;
  final neg = c.editor.negatives.negative;
  final hasManualBorder = neg?['border'] is List;

  return [
    Section(
      title: 'Canvas & Overlays',
      children: [
        const Note('Debug-build only panel for inspecting border-independent negative frame '
            'detection and boundary-aware film base estimation.'),
        const SizedBox(height: 8),
        SegmentedControl<bool>(
          items: const [(true, 'Uncropped Raw'), (false, 'Film Print')],
          selected: tool.showRawScan,
          onChanged: tool.setShowRawScan,
        ),
        const SizedBox(height: 8),
        _LegendSwitch(
          color: const Color(0xFF3CFF5A),
          label: 'Picture gate',
          value: tool.showPicture,
          onChanged: (v) => tool.setLayer(picture: v),
        ),
        _LegendSwitch(
          color: const Color(0xFFFFDC28),
          label: 'Clean film box',
          value: tool.showFilm,
          onChanged: (v) => tool.setLayer(film: v),
        ),
        _LegendSwitch(
          color: const Color(0xFFFF3CDC),
          label: 'Clear rebate',
          value: tool.showRebate,
          onChanged: (v) => tool.setLayer(rebate: v),
        ),
        _LegendSwitch(
          color: const Color(0xFF38D9F5),
          label: 'Holder aperture',
          value: tool.showWindow,
          onChanged: (v) => tool.setLayer(window: v),
        ),
        _LegendSwitch(
          color: const Color(0xFFFF9F2E),
          label: 'Legacy bounds',
          value: tool.showLegacy,
          onChanged: (v) => tool.setLayer(legacy: v),
        ),
      ],
    ),
    if (tool.loading)
      const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Note('Running frame boundary detection…'),
      )
    else if (tool.error != null)
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Note('Detection error: ${tool.error}'),
      )
    else if (report != null) ...[
      Section(
        title: 'Detected Geometry',
        children: [
          _MetricRow('Working grid', '${report.width} × ${report.height} px'),
          _MetricRow(
            'Surround',
            report.hasDarkHolder
                ? 'Dark holder'
                : report.hasBrightSurround
                    ? 'Bright light-pad'
                    : 'None',
          ),
          _MetricRow(
            'Skew angle',
            '${report.angleDegrees >= 0 ? '+' : ''}${report.angleDegrees.toStringAsFixed(2)}°',
          ),
          _MetricRow(
            'Orange mask',
            '${report.isOrangeFilm ? 'Yes' : 'No'} (R−B ${report.coreRBMedian.toStringAsFixed(2)} D)',
          ),
          _MetricRow('Holder groove', _formatSides(report.grooveTrim)),
          _MetricRow('Bare-lamp trim', _formatSides(report.lampTrim)),
          _MetricRow('Rebate trim', _formatSides(report.rebateTrim)),
          _MetricRow('Rebate strips', '${report.rebateQuads.length} found'),
          _MetricRow(
            'Picture bounds',
            '(${report.pictureBounds.left.toStringAsFixed(2)}, '
                '${report.pictureBounds.top.toStringAsFixed(2)})–'
                '(${report.pictureBounds.right.toStringAsFixed(2)}, '
                '${report.pictureBounds.bottom.toStringAsFixed(2)})',
          ),
          _MetricRow(
            'Legacy bounds',
            report.legacyBounds == null
                ? 'nil (failed)'
                : '(${report.legacyBounds!.left.toStringAsFixed(2)}, '
                    '${report.legacyBounds!.top.toStringAsFixed(2)})–'
                    '(${report.legacyBounds!.right.toStringAsFixed(2)}, '
                    '${report.legacyBounds!.bottom.toStringAsFixed(2)})',
          ),
        ],
      ),
      Section(
        title: 'Film Base Comparison',
        children: [
          _MetricRow('Selected source', report.baseSource),
          _BaseSwatchRow('Boundary-aware', report.estimatedBase),
          if (report.rebateBase != null) _BaseSwatchRow('Rebate strip', report.rebateBase),
          if (report.cleanFilmBase != null) _BaseSwatchRow('Clean film', report.cleanFilmBase),
          _BaseSwatchRow('Legacy base', report.legacyBase),
          if (report.estimatedBase != null && report.legacyBase != null)
            _MetricRow('ΔD (new − legacy)', _formatDeltaD(report.estimatedBase!, report.legacyBase!)),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(
              child: PillButton(
                'Use Auto Base',
                variant: !hasManualBorder ? ButtonVariant.accent : ButtonVariant.secondary,
                onPressed: hasManualBorder ? tool.restoreAutoBase : null,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: PillButton(
                'Test Legacy Base',
                variant: hasManualBorder ? ButtonVariant.accent : ButtonVariant.secondary,
                onPressed: report.legacyBase != null ? tool.applyLegacyBase : null,
              ),
            ),
          ]),
        ],
      ),
      Section(
        title: 'Dev Actions',
        children: [
          Row(children: [
            Expanded(
              child: PillButton(
                'Set Picture Area',
                variant: ButtonVariant.secondary,
                onPressed: report.alreadyCropped ? null : tool.applyAsPictureArea,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: PillButton(
                'Set Crop Quad',
                variant: ButtonVariant.secondary,
                onPressed: report.alreadyCropped ? null : tool.applyAsCrop,
              ),
            ),
          ]),
          const SizedBox(height: 6),
          PillButton(
            'Re-detect Boundaries',
            variant: ButtonVariant.secondary,
            onPressed: tool.refresh,
          ),
        ],
      ),
    ],
  ];
}

String _formatSides(Map<String, int> s) {
  final parts = [
    if ((s['left'] ?? 0) > 0) 'L:${s['left']}',
    if ((s['right'] ?? 0) > 0) 'R:${s['right']}',
    if ((s['top'] ?? 0) > 0) 'T:${s['top']}',
    if ((s['bottom'] ?? 0) > 0) 'B:${s['bottom']}',
  ];
  return parts.isEmpty ? 'none' : parts.join(' ');
}

String _formatDeltaD(List<double> a, List<double> b) {
  double d(double v) => -math.log(math.max(v, 1e-6)) / math.ln10;
  final dr = d(a[0]) - d(b[0]);
  final dg = d(a[1]) - d(b[1]);
  final db = d(a[2]) - d(b[2]);
  String f(double x) => '${x >= 0 ? '+' : ''}${x.toStringAsFixed(2)}';
  return 'R ${f(dr)}  G ${f(dg)}  B ${f(db)}';
}

Color _swatchColor(List<double> rgb) {
  final peak = math.max(rgb[0], math.max(rgb[1], rgb[2]));
  final scale = peak > 1e-4 ? 0.9 / peak : 1.0;
  int ch(double v) {
    final lin = (v * scale).clamp(0.0, 1.0);
    final s = lin <= 0.0031308 ? 12.92 * lin : 1.055 * math.pow(lin, 1 / 2.4) - 0.055;
    return (s.clamp(0.0, 1.0) * 255).round();
  }

  return Color.fromARGB(255, ch(rgb[0]), ch(rgb[1]), ch(rgb[2]));
}

class _LegendSwitch extends StatelessWidget {
  const _LegendSwitch({
    required this.color,
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final Color color;
  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => Row(children: [
        Container(
          width: 10,
          height: 10,
          margin: const EdgeInsets.only(right: 6),
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        Expanded(
          child: SwitchRow(label: label, value: value, onChanged: onChanged),
        ),
      ]);
}

class _MetricRow extends StatelessWidget {
  const _MetricRow(this.label, this.value);
  final String label, value;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.5),
      child: Row(children: [
        Text(label, style: editorText(context, size: TextSizes.label, color: palette.muted)),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: editorText(context, size: TextSizes.label),
          ),
        ),
      ]),
    );
  }
}

class _BaseSwatchRow extends StatelessWidget {
  const _BaseSwatchRow(this.label, this.rgb);
  final String label;
  final List<double>? rgb;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final text = rgb == null
        ? '—'
        : '${rgb![0].toStringAsFixed(3)}, ${rgb![1].toStringAsFixed(3)}, ${rgb![2].toStringAsFixed(3)}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.5),
      child: Row(children: [
        Expanded(
          child: Text(
            label,
            overflow: TextOverflow.ellipsis,
            style: editorText(context, size: TextSizes.label, color: palette.muted),
          ),
        ),
        const SizedBox(width: 6),
        if (rgb != null)
          Container(
            width: 12,
            height: 12,
            margin: const EdgeInsets.only(right: 6),
            decoration: BoxDecoration(
              color: _swatchColor(rgb!),
              borderRadius: BorderRadius.circular(2),
              border: Border.all(color: palette.border),
            ),
          ),
        Text(text, style: editorText(context, size: TextSizes.caption)),
      ]),
    );
  }
}
