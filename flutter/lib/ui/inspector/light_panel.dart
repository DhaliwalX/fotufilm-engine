// The light's panel, the first stage. On a photograph it is Capture: light, white balance with the
// source illuminant, colour, the grade deck with the print's output levels, the filters and the
// lens, the film's long exposure, and an HDR photograph's highlights. On a scanned negative it is
// Adjust, the second stage, and keeps only what acts on its print. Light and White Balance start
// open; the rest are folded until wanted.
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../model/catalogue.dart';
import '../../model/film_lens.dart';
import '../../model/lens.dart';
import '../../model/negative_document.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';
import 'controls.dart';
import 'film_lens_section.dart';
import 'grade_deck.dart';
import 'lens_filters.dart';
import 'lens_section.dart';
import 'negative_panel.dart';

final _gradeKeys = [
  for (final band in GradeDeck.bands)
    for (final axis in GradeDeck.axes) 'grade$band$axis',
];

/// The output levels and where each rests: Reset Grade returns them there too.
const _levelsAtRest = {'blackPoint': 0.0, 'whitePoint': 1.0};

List<Widget> lightPanel(InspectorControls c) {
  // A scanned negative's light acts on its print: nothing reaches a scene it never had.
  final negative = printsNegative(c.edit);
  return [
    lightSection(c),
    whiteBalanceSection(c),
    colorSection(c),
    gradeSection(c),
    // Not offered on scanned negatives in the browser yet.
    if (!negative || !c.browser) lensAndFiltersSection(c),
    ?longExposureSection(c),
    ?hdrHighlightsSection(c),
  ];
}

Section lightSection(InspectorControls c) {
  final negative = printsNegative(c.edit);
  final regional = !negative && !c.browser;
  const groups = ['Light'];
  final values = {if (regional) 'localTone': true};
  return Section(
    title: 'Light',
    changed: c.changed(groups: groups, film: !negative, values: values),
    onReset: () => c.reset(groups: groups, film: !negative, values: values),
    children: [
      ...c.sliders('Light', film: !negative),
      if (regional)
        SwitchRow(
          label: 'Regional',
          detail: c.catalogue.detail('localTone'),
          value: c.edit['localTone'] == true,
          onChanged: (v) => c.editor.change({'localTone': v}),
        ),
    ],
  );
}

/// The light the scene was lit by, with its own temperature where it is set by hand; a scanned
/// negative had no scene to light.
List<Widget> sourceIlluminantControls(InspectorControls c) {
  if (printsNegative(c.edit)) return const [];
  final sceneLight = c.catalogue.control('sceneLight');
  return [
    PickerField<String>(
      label: sceneLight['title'] as String,
      detail: sceneLight['detail'] as String?,
      value: c.edit['sceneLight'] as String,
      options: [
        for (final choice in (sceneLight['choices'] as List).cast<Json>())
          PickerOption(choice['id'] as String, choice['label'] as String),
      ],
      onChanged: (v) => c.editor.change({'sceneLight': v}),
    ),
    if (c.edit['sceneLight'] == 'custom') ...c.sliders('Source Illuminant'),
  ];
}

/// The light's white balance: what a scanned negative's frame is balanced on, or the light the
/// scene was lit by, then its warmth and tint.
Section whiteBalanceSection(InspectorControls c) {
  final scene = !printsNegative(c.edit);
  final groups = ['White Balance', if (scene) 'Source Illuminant'];
  final values = {if (scene) 'sceneLight': 'unspecified'};
  return Section(
    title: 'White Balance',
    changed: c.changed(groups: groups, values: values),
    onReset: () => c.reset(groups: groups, values: values),
    children: [
      ...negativeBalanceControls(c),
      ...sourceIlluminantControls(c),
      ...c.sliders('White Balance'),
    ],
  );
}

Section colorSection(InspectorControls c) => Section(
      title: 'Color',
      initiallyOpen: false,
      changed: c.changed(groups: const ['Color']),
      onReset: () => c.reset(groups: const ['Color']),
      children: c.sliders('Color'),
    );

/// The grade deck with the print's output levels, and Reset Grade.
Section gradeSection(InspectorControls c) {
  final editor = c.editor;
  final graded = _gradeKeys.any((k) => (c.params[k] as num? ?? 0) != 0) ||
      _levelsAtRest.entries.any((e) => (c.params[e.key] as num? ?? e.value) != e.value);
  void reset() => editor.change({
        'params': {...c.params, for (final k in _gradeKeys) k: 0.0, ..._levelsAtRest},
      });
  return Section(
    title: 'Grade',
    initiallyOpen: false,
    changed: graded,
    onReset: reset,
    children: [
      GradeDeck(editor: editor),
      ...c.sliders('Output Levels'),
      c.editSwitch('gradeSpace', 'Encoded Grade'),
      Align(
        alignment: Alignment.centerLeft,
        child: PillButton(
          'Reset Grade',
          variant: ButtonVariant.negative,
          onPressed: graded ? reset : null,
        ),
      ),
    ],
  );
}

/// What is in front of the film: the filters on the lens, where the film's settings can be
/// changed, then the lens and its correction. Each is a section of its own on a phone's pages.
/// A scanned negative has only the lens it was photographed through: its film was exposed long
/// before any filter here.
Section lensAndFiltersSection(InspectorControls c) {
  final negative = printsNegative(c.edit);
  final filters = negative ? const [] : (c.edit['filters'] as List?) ?? const [];
  final lens = {...defaultLens, ...((c.edit['lens'] as Map?) ?? const {})};
  final rawChanged = c.editor.active?.raw == true && c.edit['rawCorrections'] == false;
  final brightnessChanged = !negative &&
      c.editor.active?.descriptor['cameraBrightness'] != null &&
      c.edit['cameraBrightness'] == false;
  // The lens that exposed a negative is corrected too, after the one that scanned it.
  final filmLens = isNegative(c.edit) && !c.browser;
  return Section(
    title: negative ? 'Lens' : 'Lens & Filters',
    initiallyOpen: false,
    changed: filters.isNotEmpty ||
        lens['enabled'] == true ||
        hasLensAdjustments(lens) ||
        (filmLens && filmLensOf(c.editor.negatives.negative)['enabled'] == true) ||
        rawChanged ||
        brightnessChanged,
    onReset: () => c.editor.change({
      if (!negative) 'filters': [],
      'lens': defaultLens,
      'rawCorrections': true,
      if (!negative) 'cameraBrightness': true,
      if (filmLens) 'negative': {...c.editor.negatives.negative!}..remove('filmLens'),
    }),
    children: [
      FlatSections(
        gap: Metrics.controlGap,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (!negative && !c.fixedSettings) ...[
            lensFiltersSection(c),
            const SizedBox(height: Metrics.controlGap),
          ],
          LensSection(editor: c.editor),
          if (filmLens) ...[
            const SizedBox(height: Metrics.controlGap),
            FilmLensSection(editor: c.editor),
          ],
        ]),
      ),
    ],
  );
}

/// The film's long exposure, for a film that has one.
Section? longExposureSection(InspectorControls c) =>
    !printsNegative(c.edit) && c.available.contains('shutter')
        ? Section(
            title: 'Long Exposure',
            initiallyOpen: false,
            changed: c.changed(fields: const ['shutter']),
            onReset: () => c.reset(fields: const ['shutter']),
            children: c.profileControls(const ['shutter']),
          )
        : null;

const _hdrFields = ['hdrRange', 'hdrRollOff'];

/// Only a photograph that records light above white has any to keep.
Section? hdrHighlightsSection(InspectorControls c) {
  final headroom = c.editor.active?.headroom ?? 1;
  if (printsNegative(c.edit) || headroom <= 1) return null;
  return Section(
    title: 'HDR Highlights',
    initiallyOpen: false,
    changed: c.changed(fields: _hdrFields),
    onReset: () => c.reset(fields: _hdrFields),
    children: [
      ...c.profileControls(_hdrFields),
      Note('${_stops(math.log(headroom) / math.ln2)} stops above white recorded'),
    ],
  );
}

/// Stops to one decimal at most, as `Intl.NumberFormat` with `maximumFractionDigits: 1` writes.
String _stops(double value) {
  final text = value.toStringAsFixed(1);
  return text.endsWith('.0') ? text.substring(0, text.length - 2) : text;
}
