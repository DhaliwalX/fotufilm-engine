// The Print panel: the output medium and its receiver bands, the screen conversion or the print's
// controls, the enlarger's lamp, the frame, and export.
import 'package:flutter/widgets.dart';

import '../../model/catalogue.dart';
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
import '../../model/video.dart' show MovieDocument;
import '../kit/kit.dart';
import '../theme/theme.dart';
import '../workspace/export_dialog.dart';
import 'controls.dart';
import 'print_frame_section.dart';
import 'scan_controls.dart' show ScanButton;
import 'receiver_bands.dart';

const _matchFilm = 'match-film';

List<Widget> printPanel(InspectorControls c) {
  final editor = c.editor;
  return [
    Section(title: 'Output', children: [
      ...printOutputControls(c),
      ...printAdjustControls(c),
      // The engine develops in Display P3, the space the web editor's canvas shows in the app.
      const InfoRow('Color space', 'Display P3'),
    ]),
    ?lampSection(c),
    if (!c.fixedSettings && editor.active != null) PrintFrameSection(editor: editor),
    Section(title: 'Export', children: [
      Builder(
        builder: (context) => Align(
          alignment: Alignment.centerLeft,
          child: PillButton(editor.active?.isMovie == true ? 'Export Video…' : 'Export Photo…',
              onPressed: () => showExportDialog(context, editor)),
        ),
      ),
    ]),
  ];
}

/// The output medium with its receiver bands, and the screen conversion.
List<Widget> printOutputControls(InspectorControls c) {
  final editor = c.editor;
  final stock = c.stock;
  final canMatchFilm = stock?['filmMedium'] != null && stock?['reflectionPrint'] != true;
  final media = ((stock?['media'] as List?) ??
          const [
            {'id': 'screen', 'name': 'Digital Reference'},
          ])
      .cast<Map>();
  final medium = (c.edit['medium'] ?? stock?['defaultMedium'] ?? 'screen') as String;
  final screen = media.where((m) => m['id'] == 'screen').firstOrNull;
  final conversion = c.catalogue.screenConversion;
  final printMedium = Catalogue.profileMedium(c.edit, stock);
  return [
    MediumRow(
      editor: editor,
      offersBands: !c.fixedSettings && printMedium?['receiverBands'] == true,
      picker: PickerField<String>(
        label: 'Output medium',
        enabled: c.hasFilm,
        value: c.edit['mediumFollowsFilm'] == true && canMatchFilm ? _matchFilm : medium,
        options: [
          if (canMatchFilm) const PickerOption(_matchFilm, 'Match Film'),
          for (final m in media) PickerOption(m['id'] as String, m['name'] as String),
        ],
        onChanged: (choice) => editor.change(choice == _matchFilm
            ? {'medium': stock!['filmMedium'], 'mediumFollowsFilm': true}
            : {'medium': choice, 'mediumFollowsFilm': false}),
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
                ScanButton(
                  timing.selectingMeterRegion ? 'Done' : 'Adjust',
                  quiet: !timing.selectingMeterRegion,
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
        ScanButton(
          'Balance on Grey',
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

/// The enlarger's lamp, for a medium printed under one.
Section? lampSection(InspectorControls c) =>
    Catalogue.profileMedium(c.edit, c.stock)?['enlarger'] == true
        ? Section(
            title: 'Lamp',
            // The enlarger's lamp is set once in a while; it starts folded away below the output.
            initiallyOpen: false,
            children: c.profileControls(const [
              'enlarger',
              'printerEnabled',
              'printerLamp',
              'printerExposure',
              'printerMagenta',
              'printerYellow',
              'printerPreflash',
            ]),
          )
        : null;
