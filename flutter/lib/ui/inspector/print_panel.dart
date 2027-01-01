// The Print panel, the last stage: the output medium with its receiver bands and the print's timing
// (the screen conversion or the print's own controls), which start open, then Print HDR, the
// enlarger's lamp and the print's frame, folded until wanted. Export stays under them all, at the
// foot of the inspector (inspector.dart).
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../model/catalogue.dart';
import '../../model/editor.dart';
import '../../model/phone_decks.dart'
    show
        legacyColourFields,
        legacyExposureFields,
        legacyViewingFields,
        printColourFields,
        printContrastFields,
        printExposureFields,
        printToneFields,
        printViewingFields;
import '../kit/kit.dart';
import '../theme/theme.dart';
import '../workspace/export_dialog.dart';
import '../workspace/histogram_panel.dart' show hdrZoneColors;
import 'controls.dart';
import 'print_frame_section.dart';
import 'receiver_bands.dart';

const _matchFilm = 'match-film';

/// Color Space: the one a photograph's file is written in, chosen here or in the export dialog. A
/// readout where there is nothing to choose: a movie, Print HDR, a Cineon Log scan, a browser.
Widget printColorSpace(InspectorControls c) {
  final editor = c.editor, exporter = editor.exporter;
  if (editor.printHdrEnabled && editor.supportsPrintHdr) {
    final stops = ((c.profile['printHdrHeadroom'] as num?)?.toDouble() ?? 3.0).clamp(0.5, 4.0);
    return InfoRow('Color space',
        'Extended Display P3 · HDR (+${stops.toStringAsFixed(1)} EV)');
  }
  final spaces = exporter.colorSpaces;
  if (c.fixedSettings ||
      spaces.isEmpty ||
      editor.active?.isMovie == true ||
      c.edit['medium'] == 'cineon-log') {
    return const InfoRow('Color space', 'Display P3');
  }
  return PickerField<String>(
    key: const ValueKey('colorSpace'),
    label: 'Color Space',
    detail: _colorSpaceDetail,
    value: exporter.colorSpace,
    options: [for (final s in spaces) PickerOption(s.id, s.label)],
    onChanged: (v) => exporter.colorSpace = v,
  );
}

List<Widget> printPanel(InspectorControls c) {
  final editor = c.editor;
  return [
    Section(title: 'Output & Timing', children: [
      ...printOutputControls(c),
      ...printAdjustControls(c),
      printColorSpace(c),
    ]),
    ?hdrSection(c),
    ?lampSection(c),
    if (!c.fixedSettings && editor.active != null && editor.printFrame.offered)
      PrintFrameSection(editor: editor),
  ];
}

/// Export, the last thing done to a print: under the Print panel's sections, where it stays in
/// reach however far they scroll.
class PrintExportBar extends StatelessWidget {
  const PrintExportBar({super.key, required this.editor});
  final EditorModel editor;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: palette.panel,
        border: Border(top: BorderSide(color: palette.border, width: .5)),
      ),
      child: PillButton(
        editor.active?.isMovie == true ? 'Export Video…' : 'Export Photo…',
        expand: true,
        variant: ButtonVariant.accent,
        onPressed: editor.active == null || editor.exporting
            ? null
            : () => showExportDialog(context, editor),
      ),
    );
  }
}

/// One choice of output medium: its value, its name, and the medium it prints on.
typedef MediumChoice = ({String value, String name, String medium});

/// The film's output media: the film's own first (Match Film), then each by name, with the one
/// chosen and how to choose another.
({List<MediumChoice> choices, String selected, ValueChanged<String> choose}) outputMedia(
    InspectorControls c) {
  final stock = c.stock;
  final canMatchFilm = stock?['filmMedium'] != null && stock?['reflectionPrint'] != true;
  final media = ((stock?['media'] as List?) ??
          const [
            {'id': 'screen', 'name': 'Digital Reference'},
          ])
      .cast<Map>();
  return (
    choices: [
      if (canMatchFilm)
        (value: _matchFilm, name: 'Match Film', medium: stock!['filmMedium'] as String),
      for (final m in media)
        (value: m['id'] as String, name: m['name'] as String, medium: m['id'] as String),
    ],
    selected: c.edit['mediumFollowsFilm'] == true && canMatchFilm
        ? _matchFilm
        : (c.edit['medium'] ?? stock?['defaultMedium'] ?? 'screen') as String,
    choose: (choice) => c.editor.change(choice == _matchFilm
        ? {'medium': stock!['filmMedium'], 'mediumFollowsFilm': true}
        : {'medium': choice, 'mediumFollowsFilm': false}),
  );
}

/// The output medium with its receiver bands, and the screen conversion. `strip` shows the media
/// in the picker's place, as pictures (the phone's PhoneMedia).
List<Widget> printOutputControls(InspectorControls c, {Widget? strip}) {
  final editor = c.editor;
  final stock = c.stock;
  final output = outputMedia(c);
  final medium = (c.edit['medium'] ?? stock?['defaultMedium'] ?? 'screen') as String;
  final screen =
      (stock?['media'] as List?)?.cast<Map>().where((m) => m['id'] == 'screen').firstOrNull;
  final conversion = c.catalogue.screenConversion;
  final offersBands = !c.fixedSettings &&
      Catalogue.profileMedium(c.edit, stock)?['receiverBands'] == true;
  return [
    if (strip != null) ...[
      strip,
      if (offersBands)
        MediumRow(editor: editor, offersBands: true, picker: const FieldLabel('Receiver Bands')),
    ] else
      MediumRow(
        editor: editor,
        offersBands: offersBands,
        picker: PickerField<String>(
          label: 'Output medium',
          enabled: c.hasFilm,
          value: output.selected,
          options: [for (final m in output.choices) PickerOption(m.value, m.name)],
          onChanged: output.choose,
        ),
      ),
    // All three at once, each as its curve: they are told apart by what they do to the tone.
    if (medium == 'screen' && screen?['screenConversions'] != null)
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        FieldLabel(conversion['title'] as String, detail: c.catalogue.detail('digitalReference')),
        const SizedBox(height: 3),
        TileSelector<String>(
          key: const ValueKey('digitalReference'),
          selected: c.edit['digitalReference'] as String? ?? conversion['default'] as String,
          items: [
            for (final choice in (conversion['choices'] as List).cast<Json>())
              (choice['id'] as String, choice['name'] as String,
                  'fotu.conversion.${choice['id']}'),
          ],
          onChanged: (v) => editor.change({'digitalReference': v}),
        ),
      ]),
  ];
}

/// The print's or the screen conversion's own controls, in the order a printer works and the
/// same on every medium: where to meter, the print's exposure with Auto beside it, its colour with
/// a grey to balance on, then its contrast, its tone at the ends and how it is viewed.
List<Widget> printAdjustControls(InspectorControls c) {
  final timing = c.editor.printTiming;
  final tools = !c.fixedSettings;
  final subjectArea = timing.meterRegion != null || timing.selectingMeterRegion;
  final auto = InlineButton(
    'Auto',
    tooltip: subjectArea
        ? 'Set Print Exposure from the subject area, as a meter would. Camera exposure stays.'
        : 'Set Print Exposure for this photograph, as a meter would. Camera exposure stays.',
    onPressed: timing.busy ? null : timing.autoExpose,
  );
  final printExposureShown =
      c.catalogue.profileFields(printExposureFields, c.edit, c.stock).isNotEmpty;
  final printColourShown = c.catalogue.profileFields(printColourFields, c.edit, c.stock).isNotEmpty;
  // An older edit's controls that the print's own took over stay in view until they are back at
  // rest, and while they are being dragged there.
  bool atRest(String field) {
    final value = c.profile[field];
    return value == null || value == Catalogue.profileDefault(c.catalogue.control(field));
  }

  List<String> setOnly(List<String> fields) => [
        for (final f in fields)
          if (!atRest(f) || c.editor.active?.history.group == 'profile-$f') f,
      ];
  final colourFields = [...printColourFields, ...legacyColourFields];
  final colourChanged = colourFields.any((f) => !atRest(f));
  return [
    if (tools && timing.canSelectMeterRegion)
      _labelled(
        'Metering',
        _meteringDetail,
        Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          SegmentedControl<bool>(
            items: const [(false, 'Whole Frame'), (true, 'Subject Area')],
            selected: subjectArea,
            onChanged: (area) {
              if (timing.busy || area == subjectArea) return;
              area ? timing.toggleMeterRegion() : timing.clearMeterRegion();
            },
          ),
          if (subjectArea)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(children: [
                Expanded(child: Note(timing.meterRegionSummary)),
                PillButton(
                  timing.selectingMeterRegion ? 'Done' : 'Adjust',
                  variant: timing.selectingMeterRegion
                      ? ButtonVariant.secondary
                      : ButtonVariant.quiet,
                  onPressed: timing.busy ? null : timing.toggleMeterRegion,
                ),
              ]),
            ),
        ]),
      ),
    // Exposure.
    ...c.profileControls(printExposureFields,
        accessories: {if (tools && timing.canAutoExpose) 'printExposure': auto}),
    // A film without Print Exposure still times its print: Auto on its own line.
    if (tools && timing.canAutoExpose && !printExposureShown)
      Align(alignment: Alignment.centerLeft, child: auto),
    ...c.profileControls(setOnly(legacyExposureFields)),
    // Colour: a grey to balance on, then the print's own colour in CC on every medium.
    if (tools && (timing.canPickBalance || printColourShown))
      _labelled(
        'Print Colour',
        _colourDetail,
        PillButton(
          'Balance on Grey',
          expand: true,
          icon: 'eyedropper',
          selected: timing.pickingBalance,
          onPressed: timing.busy || !timing.canPickBalance ? null : timing.togglePicking,
        ),
        accessory: InlineButton(
          'Reset',
          tooltip: 'Print the colour as the medium times it, with no correction.',
          onPressed: colourChanged
              ? () => c.editor.change({
                    'profile': Map.of(c.profile)..removeWhere((k, _) => colourFields.contains(k)),
                  })
              : null,
        ),
      ),
    ...c.profileControls(printColourFields),
    ...c.profileControls(setOnly(legacyColourFields)),
    // Contrast, tone at the ends, and how the print is viewed, each in turn (a group's own
    // controls come in the catalogue's order).
    ...c.profileControls(printContrastFields),
    ...c.profileControls(printToneFields),
    ...c.profileControls(printViewingFields),
    ...c.profileControls(setOnly(legacyViewingFields)),
  ];
}

const _meteringDetail = 'What Auto reads, and what the Vogel engine times the print on: the whole '
    'frame, or an area you drag over the subject, as a spot or area meter would.';
const _colorSpaceDetail = 'The color space the finished file is written in. sRGB is the safe one '
    'for websites, Adobe RGB for a print lab that asks for it. ProPhoto RGB is for further '
    'editing and takes a TIFF or PNG; other files are written in Display P3 instead.';
const _colourDetail = 'The print\'s colour in CC filter units, the same on every medium: ten is '
    'what a CC10 filter does to the printing light. Balance on Grey sets it: click something that '
    'should print neutral, a grey card, a white wall, concrete.';

/// A control under its name and help, as a slider's row has them, with an action at the end of
/// the name's line.
Widget _labelled(String label, String detail, Widget control, {Widget? accessory}) =>
    Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (accessory == null)
        FieldLabel(label, detail: detail)
      else
        Row(children: [Expanded(child: FieldLabel(label, detail: detail)), accessory]),
      const SizedBox(height: Metrics.labelGap),
      control,
    ]);

const _printHdrFields = [
  'printHdrEnabled',
  'printHdrHeadroom',
  'printHdrShoulder',
  'printHdrSpecularExpansion',
  'printHdrHighlightChroma',
  'printHdrSdrRollOff',
  'printHdrSdrTrim',
];

/// Dedicated Print HDR section directly below Output & Timing:
/// extends any positive output medium into
/// true high dynamic range with Target Headroom, HDR Shoulder, Specular Expansion, Highlight
/// Chroma, matched SDR Rendition soft-proof & trim, and HDR Zone Overlay inspection.
Section? hdrSection(InspectorControls c) {
  final editor = c.editor;
  if (c.fixedSettings || !editor.supportsPrintHdr) return null;
  final enabled = editor.printHdrEnabled;
  final targetStops = ((c.profile['printHdrHeadroom'] as num?)?.toDouble() ?? 3.0).clamp(0.5, 4.0);
  final targetNits = (203.0 * math.pow(2.0, targetStops)).round();
  final displayStops = editor.displayHeadroomStops;
  final displayNits = (203.0 * math.pow(2.0, displayStops)).round();
  final hasEdrDisplay = displayStops > 0.05;

  return Section(
    title: 'Print HDR',
    detail: 'Extends highlights above SDR diffuse white (203 nits) on any positive print medium, '
        'unifying live HDR preview and HDR export with a matched SDR companion rendition.',
    initiallyOpen: false,
    changed: c.changed(fields: _printHdrFields),
    onReset: () => c.reset(fields: _printHdrFields),
    children: [
      ...c.profileControls(const ['printHdrEnabled']),
      if (enabled) ...[
        _HdrHeadroomStatusRow(
          targetStops: targetStops,
          targetNits: targetNits,
          displayStops: displayStops,
          displayNits: displayNits,
          hasEdrDisplay: hasEdrDisplay,
          exactDisplayHeadroom: editor.displayHeadroomExact,
        ),
        ...c.profileControls(const ['printHdrHeadroom']),
        Row(children: [
          for (var stops = 1; stops <= 4; stops++) ...[
            if (stops > 1) const SizedBox(width: 6),
            Expanded(
              child: PillButton(
                '+$stops EV',
                expand: true,
                selected: (targetStops - stops).abs() < 0.06,
                onPressed: () =>
                    editor.setProfile('printHdrHeadroom', stops.toDouble(), grouped: false),
              ),
            ),
          ],
        ]),
        ...c.profileControls(const [
          'printHdrShoulder',
          'printHdrSpecularExpansion',
          'printHdrHighlightChroma',
        ]),
        if (editor.negatives.negative != null)
          SwitchRow(
            key: const ValueKey('clampOuterFrameHDR'),
            label: 'Clamp Outer Frame to SDR',
            detail: 'Projects the exposed picture gate (Picture Area or detected frame boundary) '
                'into output coordinates and anchors the surrounding holder, chamfer bevel, '
                'rebate, and edge lettering at or below SDR white (≤ 1.0) in preview, histogram, '
                'and HDR exports while leaving interior scene highlights untouched.',
            value: editor.negatives.clampOuterFrameHDR,
            onChanged: editor.negatives.setClampOuterFrameHDR,
          ),
        const _HdrSubheading('SDR Rendition'),
        SwitchRow(
          key: const ValueKey('previewSDR'),
          label: 'Preview SDR',
          detail: 'View-only soft-proof of the matched SDR rendition and ISO 21496-1 gain-map base. '
              'Does not alter the HDR edit or undo history.',
          value: editor.previewSDR,
          onChanged: editor.setPreviewSDR,
        ),
        ...c.profileControls(const [
          'printHdrSdrRollOff',
          'printHdrSdrTrim',
        ]),
        const _HdrSubheading('HDR Inspection'),
        SwitchRow(
          key: const ValueKey('hdrZoneOverlay'),
          label: 'HDR Zone Overlay',
          detail: 'View-only false-color map of highlights above diffuse white: cyan +0..+1 EV, '
              'green +1..+2 EV, yellow +2..+3 EV, orange +3..+4 EV, red >+4 EV (hatched above live '
              'display EDR headroom).',
          value: editor.hdrZoneOverlay,
          onChanged: editor.setHdrZoneOverlay,
        ),
        if (editor.hdrZoneOverlay) const _HdrZoneLegend(),
      ],
    ],
  );
}

class _HdrSubheading extends StatelessWidget {
  const _HdrSubheading(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Text(
          text,
          style: editorText(context,
              size: TextSizes.label, weight: FontWeight.w700, color: Palette.of(context).muted),
        ),
      );
}

class _HdrHeadroomStatusRow extends StatelessWidget {
  const _HdrHeadroomStatusRow({
    required this.targetStops,
    required this.targetNits,
    required this.displayStops,
    required this.displayNits,
    required this.hasEdrDisplay,
    this.exactDisplayHeadroom = true,
  });

  final double targetStops;
  final int targetNits;
  final double displayStops;
  final int displayNits;
  final bool hasEdrDisplay;
  final bool exactDisplayHeadroom;

  static String _fmtNits(int nits) {
    final s = '$nits';
    if (s.length <= 3) return '$s nits';
    return '${s.substring(0, s.length - 3)},${s.substring(s.length - 3)} nits';
  }

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final caption = editorText(context, size: TextSizes.caption, color: palette.muted);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: palette.text.withValues(alpha: .04),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: palette.border, width: 0.7),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(
            child: Text('Target Peak', style: caption),
          ),
          Text(
            '+${targetStops.toStringAsFixed(1)} EV · ${_fmtNits(targetNits)}',
            style: caption.copyWith(color: palette.text, fontWeight: FontWeight.w600),
          ),
        ]),
        const SizedBox(height: 3),
        Row(children: [
          Expanded(child: Text('Display EDR', style: caption)),
          Text(
            hasEdrDisplay
                ? (exactDisplayHeadroom
                    ? '+${displayStops.toStringAsFixed(1)} EV · ${_fmtNits(displayNits)}'
                    : 'HDR Display · Extended')
                : 'SDR Display · Adaptive',
            style: caption.copyWith(
                color: hasEdrDisplay ? palette.accent : palette.muted,
                fontWeight: hasEdrDisplay ? FontWeight.w600 : FontWeight.w400),
          ),
        ]),
      ]),
    );
  }
}

class _HdrZoneLegend extends StatelessWidget {
  const _HdrZoneLegend();

  static const _labels = ['+1', '+2', '+3', '+4', '>4'];

  @override
  Widget build(BuildContext context) {
    final style = editorText(context, size: 9.5, color: Palette.of(context).muted);
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        for (var i = 0; i < _labels.length; i++)
          Row(mainAxisSize: MainAxisSize.min, children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: hdrZoneColors[i],
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 3),
            Text(_labels[i], style: style),
          ]),
      ],
    );
  }
}

const _lampFields = [
  'enlarger',
  'printerEnabled',
  'printerLamp',
  'printerExposure',
  'printerMagenta',
  'printerYellow',
  'printerPreflash',
];

/// The enlarger's lamp, for a medium printed under one.
Section? lampSection(InspectorControls c) =>
    Catalogue.profileMedium(c.edit, c.stock)?['enlarger'] == true
        ? Section(
            title: 'Enlarger Lamp',
            // The enlarger's lamp is set once in a while; it starts folded away below the output.
            initiallyOpen: false,
            changed: c.changed(fields: _lampFields),
            onReset: () => c.reset(fields: _lampFields),
            children: c.profileControls(_lampFields),
          )
        : null;
