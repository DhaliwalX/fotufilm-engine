// The inspector, compact: the edit's tone curve, "Darkroom" and its help, the three stages a
// photograph is edited in as a segmented control (Capture, Film & Lab, Print; a scanned negative's
// Negative, Adjust, Print and Roll), and the chosen stage's sections, the Print stage's with Export
// under them. Film & Lab lists the films and presets while one is chosen. A canvas tool takes the
// inspector over: the stages give way to a bar that names the tool, goes back to the stage it was
// opened from, and has its Done. In the phone's dock it is the sections alone. Collapsed, it is a
// rail of the stages' buttons.
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../../model/negative_document.dart' show isNegative;
import '../../model/panel_layout.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';
import '../workspace/film_library.dart' show FilmLibrary;
import '../workspace/histogram_panel.dart' show DockedHistogramCard;
import '../workspace/panel_layout.dart';
import 'controls.dart';
import 'panels.dart';
import 'print_panel.dart' show PrintExportBar;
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
    Panel.light:
        'Set the light, its white balance, colour and grade, then the lens and its filters.',
    Panel.film: 'Load a film, choose its format and development, then shape its grain and glow.',
    Panel.print: 'Choose a print or scan, time it, frame it, and export.',
    Panel.roll: 'Balance every frame of a roll of negatives on the roll’s colour.',
    Panel.selective: 'Adjust a selected colour, area, or subject.',
    Panel.crop: 'Frame and straighten the finished photograph.',
    Panel.pipeline: 'Inspect each stage of the film development pipeline.',
    Panel.frameDebug: 'Debug-only: inspect detected negative frame boundaries and film base.',
  };

  /// A scanned negative's first two stages, which are its own.
  static const _negativeHelp = {
    Panel.film: 'Read the scan: the film it is, its clear film, its density range and its setup.',
    Panel.light: 'Adjust the print’s light, what it is balanced on, its colour and grade.',
  };

  String? _helpFor(EditorModel editor) =>
      (isNegative(editor.edit) ? _negativeHelp[editor.panel] : null) ?? _help[editor.panel];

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
    final panel = editor.panel;
    final scroll = _scrolls[panel]!;
    // In the compact dock the rail below names the panel and switches it; a canvas tool, which
    // has no button there, keeps its heading and close button.
    final compact = editor.layout.compact;
    final heading = !compact || panel.isTool;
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
              Text(panel.isTool ? panel.title : 'Darkroom',
                  style: editorText(context, size: TextSizes.heading, weight: FontWeight.w700)),
              const SizedBox(width: 2),
              HelpButton(detail: _helpFor(editor), size: 16),
              if (panel.isTool) ...[
                const SizedBox(width: 6),
                Text(panel == Panel.frameDebug ? 'Debug only' : 'Canvas tool',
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
            // A canvas tool is apart from the stages: its bar stands in their place.
            child: panel.isTool
                ? _ToolBar(editor: editor)
                : SegmentedControl<Panel>(
                    items: [for (final p in editor.inspectorTabs) (p, editor.panelTitle(p))],
                    selected: editor.inspectorTabs.contains(panel) ? panel : null,
                    onChanged: editor.setPanel,
                  ),
          ),
        Expanded(
          // The films and presets take the film's settings' place while one is chosen. The compact
          // layout has a dock for them.
          child: !compact && editor.filmsShown
              ? FilmLibrary(editor: editor)
              : _sections(editor, panel, scroll),
        ),
        // The last thing done to a print stays in reach under its sections.
        if (panel == Panel.print) PrintExportBar(editor: editor),
      ]),
    );
  }

  /// The chosen stage's or tool's sections.
  Widget _sections(EditorModel editor, Panel panel, ScrollController scroll) => ThinScroll(
      controller: scroll,
      child: SingleChildScrollView(
        controller: scroll,
        padding: Metrics.inspectorPadding,
        // The controls wait for a photograph; the panel still scrolls.
        child: AbsorbPointer(
          absorbing: editor.active == null || editor.exporting,
          // Each stage's sections are open or folded as they were left (section_folds.dart).
          child: SectionFoldScope(
            scope: isNegative(editor.edit) ? 'negative.${panel.id}' : panel.id,
            isOpen: (id, initially) => editor.folds.isOpen(id, initially: initially),
            onFold: (id, open, initially) =>
                editor.folds.set(id, open, initially: initially),
            child: Column(
              // A new panel or film is a new set of controls, not the old ones updated.
              key: ValueKey('$panel:${editor.edit['stock']}'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: panelSections(panel, InspectorControls(editor)),
            ),
          ),
        ),
      ),
    );
}

/// A canvas tool's bar, where the stages' tabs are while no tool is open: back to the stage the
/// tool was opened from, by its name, and Done.
class _ToolBar extends StatelessWidget {
  const _ToolBar({required this.editor});
  final EditorModel editor;

  void _leave() {
    editor.endEdit();
    // Crop's Done keeps the crop as one step; the other tools have nothing to finish.
    editor.panel == Panel.crop ? editor.crop.done() : editor.leaveTool();
  }

  @override
  Widget build(BuildContext context) {
    final back = editor.panelTitle(editor.toolReturnsTo);
    return SizedBox(
      height: Metrics.segmentedHeight,
      child: Row(children: [
        QuietButton(
          icon: 'chevronLeft',
          tooltip: 'Back to $back',
          onPressed: _leave,
        ),
        Expanded(
          child: Text(back,
              overflow: TextOverflow.ellipsis,
              style: editorText(context, color: Palette.of(context).muted)),
        ),
        PillButton('Done', variant: ButtonVariant.accent, onPressed: _leave),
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
                tooltip: editor.panelTitle(p),
                selected: editor.panel == p,
                onPressed: () => editor.setPanel(p),
              ),
            ),
        ]),
      );
}
