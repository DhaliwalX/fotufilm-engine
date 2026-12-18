// The inspector, compact: the edit's tone curve, "Darkroom" and its help, the four panels as a
// segmented control, and the chosen panel's sections; in the phone's dock, the sections alone.
// Collapsed, it is a rail of the panels' buttons.
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../../model/panel_layout.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';
import '../workspace/histogram_panel.dart' show DockedHistogramCard;
import '../workspace/panel_layout.dart';
import 'controls.dart';
import 'panels.dart';
import 'tone_curve_chart.dart';

class EditorInspector extends StatefulWidget {
  const EditorInspector({super.key, required this.editor});
  final EditorModel editor;

  @override
  State<EditorInspector> createState() => _EditorInspectorState();
}

class _EditorInspectorState extends State<EditorInspector> {
  // Each panel keeps its own place.
  final _scrolls = {for (final p in Panel.values) p: ScrollController()};

  static const _help = {
    Panel.film: 'Load a stock and choose its format and character.',
    Panel.light: 'Adjust the light and filters, then refine the colour grade.',
    Panel.develop: 'Develop the film, then shape its grain and colour separation.',
    Panel.print: 'Choose a print or scan, set its viewing light, and export.',
    Panel.roll: 'Balance every frame of a roll of negatives on the roll’s colour.',
    Panel.selective: 'Adjust a selected colour, area, or subject.',
    Panel.crop: 'Frame and straighten the finished photograph.',
    Panel.pipeline: 'Inspect each stage of the film development pipeline.',
    Panel.frameDebug: 'Debug-only: inspect detected negative frame boundaries and film base.',
  };

  @override
  void dispose() {
    for (final s in _scrolls.values) {
      s.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final editor = widget.editor;
    final scroll = _scrolls[editor.panel]!;
    // In the compact dock the rail below names the panel and switches it; a canvas tool, which
    // has no button there, keeps its heading and close button.
    final compact = editor.layout.compact;
    final heading = !compact || editor.panel.isTool;
    return ColoredBox(
      color: Palette.of(context).panel,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        // Lightroom-style docked HDR histogram at the top of the right inspector (collapsible + pop-out).
        if (!compact && editor.histogramDocked && !editor.histogramOpen)
          DockedHistogramCard(editor: editor),
        // Optional output tone curve graph (hidden by default in favor of the docked histogram).
        if (!compact && editor.toneCurveShown)
          ToneCurveChart(editor: editor, padding: const EdgeInsets.fromLTRB(12, 10, 12, 0)),
        if (heading)
          Padding(
            padding: Metrics.headingPadding,
            child: Row(children: [
              Text(
                  switch (editor.panel) {
                    Panel.crop => 'Crop',
                    Panel.selective => 'Selective',
                    Panel.frameDebug => 'Frame Debug',
                    _ => 'Darkroom',
                  },
                  style: editorText(context, size: TextSizes.heading, weight: FontWeight.w700)),
              const SizedBox(width: 2),
              HelpButton(detail: _help[editor.panel], size: 16),
              if (editor.panel == Panel.crop ||
                  editor.panel == Panel.selective ||
                  editor.panel == Panel.frameDebug) ...[
                const SizedBox(width: 6),
                Text(editor.panel == Panel.frameDebug ? 'Debug only' : 'Canvas tool',
                    style: editorText(context,
                        size: TextSizes.label, color: Palette.of(context).muted)),
              ],
              const Spacer(),
              PanelDismissButton(editor: editor, side: PanelSide.inspector),
            ]),
          ),
        if (!compact)
          Padding(
            padding: Metrics.tabsPadding,
            child: SegmentedControl<Panel>(
              items: [for (final p in editor.inspectorTabs) (p, p.title)],
              // A canvas tool takes the inspector over; no tab is chosen while it does.
              selected: editor.inspectorTabs.contains(editor.panel) ? editor.panel : null,
              onChanged: editor.setPanel,
            ),
          ),
        Expanded(
          child: ThinScroll(
            controller: scroll,
            child: SingleChildScrollView(
              controller: scroll,
              padding: Metrics.inspectorPadding,
              // The controls wait for a photograph; the panel still scrolls.
              child: AbsorbPointer(
                absorbing: editor.active == null || editor.exporting,
                child: Column(
                  // A new panel or film is a new set of controls, not the old ones updated.
                  key: ValueKey('${editor.panel}:${editor.edit['stock']}'),
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: panelSections(editor.panel, InspectorControls(editor)),
                ),
              ),
            ),
          ),
        ),
      ]),
    );
  }
}

/// The collapsed inspector's rail of panel buttons.
class InspectorRail extends StatelessWidget {
  const InspectorRail({super.key, required this.editor});
  final EditorModel editor;

  @override
  Widget build(BuildContext context) => Container(
        color: Palette.of(context).panel,
        padding: const EdgeInsets.only(top: 6),
        child: Column(children: [
          for (final p in editor.inspectorTabs)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: QuietButton(
                icon: p.icon,
                tooltip: p.title,
                selected: editor.panel == p,
                onPressed: () => editor.setPanel(p),
              ),
            ),
        ]),
      );
}
