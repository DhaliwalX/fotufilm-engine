// A scanned negative's first stage, Negative: what the scan is read as (Film Stock), the clear
// film it is measured against, and the linked luminance density range (Dmin, Dmax, and
// Lightroom-style Tone Curve), which start open; then, folded until wanted, the picture's area,
// what the scan was made with and under (Scan Setup), what the reading takes back out of it (Scan
// Correction: the dyes' crosstalk and the scan's stray light) and its noise. An edit saved with an
// earlier reading keeps that reading's controls until it is updated. The print is the Print
// panel's, and what the frame is balanced on is with the white balance, in Adjust.
import 'package:flutter/widgets.dart';

import '../../model/negatives.dart';
import '../kit/kit.dart';
import 'controls.dart';
import 'negative_tone_curve.dart';
import 'negative_visuals.dart';
import 'scan_controls.dart';

// The lights a scan can be made under (NegativeScanCrosstalk.Light), and the two an earlier
// reading told apart.
/// The lights a negative can be scanned under, as Scan Setup offers them.
const scanLightOptions = [
  PickerOption('white', 'White LED Panel'),
  PickerOption('screen', 'Phone or Tablet Screen'),
  PickerOption('halogen', 'Halogen Lamp'),
  PickerOption('rgb', 'Red, Green and Blue LEDs'),
];
const _firstScanLights = [
  PickerOption('white', 'White Light'),
  PickerOption('rgb', 'Red, Green and Blue LEDs'),
];

/// Scan Setup's help, which a scan session shows too.
const scannedWithDetail =
    'What took the scan. Auto reads a camera RAW through its own camera\'s measured colour '
    'channels where the camera is one of those measured, and any other file as a generic '
    'camera. Choose Film Scanner for a scan from a dedicated film scanner.';

const scannedUnderDetail =
    'The light behind the film. A phone or tablet screen and separate red, green and blue LEDs '
    'light the film in narrower bands than a white panel or a halogen lamp, which changes how '
    'much of each dye every channel sees.';

const _separationDetail =
    'A camera or scanner channel sees a little of every dye, not just its own, which mutes the '
    'colours of a scanned negative. The reading separates them from what the film\'s dyes, the '
    'light and the camera are known to be. Lower it to read each dye more from its own channel '
    'alone.';

const _flareDetail =
    'Stray light in the scan, from the lens and the room, as a share of the frame\'s average '
    'light. It lifts every sample alike, which reads the densest highlights thinner than they '
    'are. Left to measure, it is read from the holder where the scan shows one, and is none '
    'otherwise.';

const _densityDetail =
    'How strong the scan\'s densities read. Every density over the clear film is multiplied by '
    'it before the film is read, so the picture gains or loses contrast in every colour alike '
    'and its balance and exposure follow. Raise it where a scan prints flat, as a camera or a '
    'light the reading only guesses at can; lower it where it prints hard. 100% is the scan '
    'as it measures.';

const _chromaDenoiseDetail =
    'Removes dye-cloud colour speckle and blue-channel shadow blotches in negative density space '
    'before printing. Uses a luminance-guided bilateral filter with a 5-tap median chroma guard '
    'so isolated colour speckles clear without smearing luminance grain or sharp colour edges.';

const _lumaDenoiseDetail =
    'Gently smooths harsh luminance grain clumping in density space using an edge-preserving '
    'filter (strongest in thin shadows and dense highlights), capped at ~70% RMS reduction at '
    '100% so film stays organic. Keep at 0% for unaltered grain or try 15–35% on pushed scans.';

const _denoiseDetailDetail =
    'Controls how strictly the noise filter protects fine edges and micro-texture. Higher values '
    '(50–100%) tighten edge thresholds to keep intricate detail crisp; lower values (0–50%) allow '
    'stronger cleanup on heavy high-ISO noise.';

const _denoiseSizeDetail =
    'Tunes the physical spatial reach of noise cleanup from fine pixel-level grain speckle (0%) '
    'to coarse pushed-film blotches (100%). Automatically scaled to full-frame film dimensions so '
    'previews and full exports match.';

const _balanceDetail =
    'What the frame\'s colour is balanced on. Roll uses what the roll\'s frames come to taken '
    'together, measured in the Roll panel, so a frame filled by one colour keeps it and an '
    'evening stays warmer than a noon. Frame uses the frame\'s own tones, or a neutral picked '
    'on it. None leaves the film as it reads. A measured roll starts on Roll.';

// How far a negative's reading undoes the crosstalk between the scan's channels and the film's
// dyes (NegativeScanCrosstalk): 0 reads each dye from its own channel alone.
const _crosstalkDetail =
    'A camera or scanner channel sees a little of every dye, not just its own, which mutes the '
    'colours of a scanned negative. Raise it to separate them again. Greys stay grey: the '
    'frame\'s highlights read as before. Set the light the scan was made under first: separate '
    'red, green and blue LED exposures have little crosstalk to undo.';

List<Widget> negativePanel(InspectorControls c) {
  if (c.editor.negatives.negative == null) return const [];
  return [
    negativeFilmSection(c),
    filmBaseSection(c),
    if (c.editor.negatives.readsCurrent) densityWindowSection(c),
    pictureAreaSection(c),
    if (c.editor.negatives.readsCurrent) ...[
      scanSetupSection(c),
      scanCorrectionSection(c),
      noiseSection(c),
    ] else ...[
      scanColourSection(c),
      noiseSection(c),
      ?lightSourceSection(c),
      ?updateReadingSection(c),
    ],
  ];
}

const _genericFilmDetail =
    'General-purpose colour (C-41) or black-and-white silver reading for unknown, expired, or '
    'unlisted films. Works with Lab Scan, RA-4 optical papers, VC multigrade, Vision 2383, '
    'Telecine, and Cineon Log.';

const _filmBaseDetail =
    'Clear Film measures unexposed film base on a rebate or gap between frames (dragging an area '
    'takes the clearest film inside it; keep sprocket holes and bare light outside)—best for '
    'expired or heat-fogged rolls. Backlight samples bare unobstructed lamp light (empty carrier '
    'or sprocket hole) and subtracts the film\'s standard orange base mask automatically.';

const _densityWindowDetail =
    'Maps a linked luminance net-density window [Dmin, Dmax] above clear film base onto the '
    'stock\'s usable tone span (-3.35 EV black to +3.0 EV paper white) and shapes tones smoothly '
    'with a Lightroom-style monotone cubic Tone Curve (Master RGB luminance plus per-channel R, G, '
    'and B curves on colour stocks). Pick Dmin on a deep shadow and Dmax on a bright highlight, '
    'drag the histogram handles or sliders, and sculpt contrast on the Tone Curve. Auto Range '
    'resets the window and curves back to automatic timing.';

const _pictureAreaDetail =
    'Drag the four corners to the picture\'s own corners, inside the film\'s edge and the holder. '
    'The frame is measured on all of that area and nothing around it, whatever it is cropped to. '
    'Without a picked area, measurement uses the middle of the cropped frame (10% inset per edge). '
    'Re-measure the roll after changing it.';

const _balanceStrengthDetail =
    'Scales the automatic white-balance colour shift between 0% (unbalanced film reading) and '
    '100% (full neutral balance) while keeping crossover slopes intact. Lower it to preserve warm '
    'golden-hour or tungsten atmosphere without re-introducing colour crossover.';

const _slopeDetail =
    'Adjusts Red or Blue density contrast relative to Green to correct shadow/highlight colour '
    'crossover (e.g., green shadows with magenta highlights from expired film or dev drift).';

const _updateReadingDetail =
    'This negative was saved with an earlier reading of its scan and prints as it did. Update it '
    'to read the film through the scan\'s light and camera: its colours will change, and Undo '
    'brings them back.';

/// The film the scan is read as and generic film shortcuts.
Section negativeFilmSection(InspectorControls c, {bool picker = true}) {
  final editor = c.editor;
  final negativeStocks = [for (final s in editor.stocks) if (readsNegative(s)) s];
  final hasGenericColor = editor.stockById(genericColorNegativeId) != null;
  final hasGenericBw = editor.stockById(genericBwNegativeId) != null;
  final currentStock = c.edit['stock'] as String?;
  final selectedStock =
      negativeStocks.any((s) => s['id'] == currentStock) ? currentStock : null;
  return Section(title: 'Film Stock', children: [
    ?rollScope(editor.negatives, editor.negatives.filmOnWholeRoll,
        editor.negatives.setFilmOnWholeRoll),
    // A phone's page shows the films as a strip of pictures in the list's place.
    if (picker)
      PickerField<String?>(
        label: 'Film',
        value: selectedStock,
        options: [
          const PickerOption(null, 'Normal'),
          for (final s in negativeStocks)
            PickerOption(s['id'] as String, s['name'] as String),
        ],
        onChanged: editor.chooseStock,
      ),
    if (hasGenericColor || hasGenericBw) ...[
      const FieldLabel('Generic Film', detail: _genericFilmDetail),
      Row(children: [
        if (hasGenericColor)
          Expanded(
            child: PillButton(
              'Generic Color',
              expand: true,
              selected: currentStock == genericColorNegativeId,
              onPressed: currentStock == genericColorNegativeId
                  ? null
                  : () => editor.chooseStock(genericColorNegativeId),
            ),
          ),
        if (hasGenericColor && hasGenericBw) const SizedBox(width: 6),
        if (hasGenericBw)
          Expanded(
            child: PillButton(
              'Generic B&W',
              expand: true,
              selected: currentStock == genericBwNegativeId,
              onPressed: currentStock == genericBwNegativeId
                  ? null
                  : () => editor.chooseStock(genericBwNegativeId),
            ),
          ),
      ]),
    ],
  ]);
}

/// The clear film (or bare backlight) the scan is measured against.
Section filmBaseSection(InspectorControls c) {
  final scans = c.editor.negatives;
  final negative = scans.negative ?? const {};
  final anchor = borderAnchorOf(negative);
  final isBacklight = anchor == 'backlight';
  final sampled = negative['border'] != null;
  return Section(title: 'Film Base', detail: _filmBaseDetail, children: [
    if (scans.readsCurrent)
      Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: SegmentedControl<String>(
          items: const [('filmBase', 'Clear Film'), ('backlight', 'Backlight')],
          selected: anchor,
          onChanged: scans.setBorderAnchor,
        ),
      ),
    InfoRow(isBacklight ? 'Backlight' : 'Clear film', sampled ? 'Sampled' : 'Estimated'),
    PillButton(
      isBacklight ? 'Pick Backlight' : 'Pick Clear Film',
      expand: true,
      selected: scans.picking == 'border',
      onPressed: () => scans.setSampling(scans.picking != 'border'),
    ),
    if (!isBacklight)
      PillButton(
        'Pick Clear Film Area',
        expand: true,
        selected: scans.pickingArea,
        onPressed: () => scans.setPicking(scans.pickingArea ? null : 'borderArea'),
      ),
    PillButton(
      'Estimate',
      expand: true,
      onPressed: !sampled ? null : () => scans.read({'border': null}),
    ),
  ]);
}

/// User-selected linked luminance density window (`Dmin` / `Dmax`) and Lightroom-style monotone
/// cubic Tone Curve (`Master` + per-channel `R`/`G`/`B`) with live histogram handles, eyedropper
/// pickers on the scan, and precision sliders.
Section densityWindowSection(InspectorControls c) {
  final scans = c.editor.negatives;
  final negative = scans.negative ?? const {};
  final explicitMin = dMinOf(negative);
  final explicitMax = dMaxOf(negative);
  final manual = hasDensityWindow(negative);
  final effMin = scans.effectiveDMin;
  final effMax = scans.effectiveDMax;
  final effGamma = scans.effectiveDGamma;
  final isMono = c.stock?['monochrome'] == true;
  final rgbCurve = scans.curvePoints('rgb');
  return Section(title: 'Density & Tone Curve', detail: _densityWindowDetail, children: [
    DensityWindowVisual(
      dMin: effMin,
      dMax: effMax,
      gamma: effGamma,
      curvePoints: rgbCurve,
      manual: manual,
      diagnostics: scans.diagnostics,
      onChangedDMin: scans.setDMin,
      onChangedDMax: scans.setDMax,
      onEnd: c.editor.endEdit,
    ),
    Row(children: [
      Expanded(
        child: PillButton(
          explicitMin != null ? 'Dmin ✓' : 'Pick Dmin',
          expand: true,
          icon: 'eyedropper',
          selected: scans.picking == 'dMin',
          onPressed: () => scans.setPicking(scans.picking == 'dMin' ? null : 'dMin'),
        ),
      ),
      const SizedBox(width: 6),
      Expanded(
        child: PillButton(
          explicitMax != null ? 'Dmax ✓' : 'Pick Dmax',
          expand: true,
          icon: 'eyedropper',
          selected: scans.picking == 'dMax',
          onPressed: () => scans.setPicking(scans.picking == 'dMax' ? null : 'dMax'),
        ),
      ),
    ]),
    AdjustmentRow(
      key: const ValueKey('negative-dmin'),
      label: 'Dmin',
      detail: 'Net optical density above clear film base mapped to print black (-3.35 EV). '
          'Negative values lift clear film shadows above black.',
      value: effMin,
      range: SliderRange(
        min: dMinMin,
        max: dMinMax,
        step: .01,
        def: scans.autoDMin.clamp(dMinMin, dMinMax),
      ),
      unit: ' D',
      displayUnitOnDesktop: true,
      onChanged: scans.setDMin,
      onEnd: c.editor.endEdit,
    ),
    AdjustmentRow(
      key: const ValueKey('negative-dmax'),
      label: 'Dmax',
      detail: 'Maximum net optical density above clear film base mapped to print white (+3.0 EV).',
      value: effMax,
      range: SliderRange(
        min: dMaxMin,
        max: dMaxMax,
        step: .01,
        def: scans.autoDMax.clamp(dMaxMin, dMaxMax),
      ),
      unit: ' D',
      displayUnitOnDesktop: true,
      onChanged: scans.setDMax,
      onEnd: c.editor.endEdit,
    ),
    NegativeToneCurveEditor(
      isMonochrome: isMono,
      dMin: effMin,
      dMax: effMax,
      rgbPoints: rgbCurve,
      redPoints: scans.curvePoints('r'),
      greenPoints: scans.curvePoints('g'),
      bluePoints: scans.curvePoints('b'),
      diagnostics: scans.diagnostics,
      onChanged: scans.setCurvePoints,
      onResetChannel: scans.resetCurve,
      onEnd: c.editor.endEdit,
    ),
    PillButton(
      'Auto Range',
      expand: true,
      variant: ButtonVariant.quiet,
      onPressed: manual ? scans.resetDensityWindow : null,
    ),
  ]);
}

/// The part of the scan the frame's colour and exposure are measured on.
Section pictureAreaSection(InspectorControls c) {
  final scans = c.editor.negatives;
  final picked = scans.pickedArea != null;
  final selecting = scans.selectingArea;
  return Section(
    title: 'Picture Area',
    detail: _pictureAreaDetail,
    initiallyOpen: false,
    changed: picked,
    onReset: scans.clearArea,
    children: [
      InfoRow('Measured on', picked ? 'Picked area' : 'Middle of the frame'),
      PillButton(
        selecting ? 'Done' : (picked ? 'Adjust Picture Area' : 'Select Picture Area'),
        expand: true,
        selected: selecting,
        onPressed: scans.toggleArea,
      ),
      PillButton('Clear Picture Area', expand: true, onPressed: picked ? scans.clearArea : null),
      PillButton(
        'Use on Whole Roll',
        expand: true,
        onPressed: picked && !selecting && scans.rollFrameCount >= 2 ? scans.areaOnRoll : null,
      ),
    ],
  );
}

/// The phone's Picture Area page, laid out as its Crop page is: the viewer shows the whole
/// frame with the area's four corners over it while the page is open (model/phone_decks.dart),
/// and the page says what they do, shares them with the roll, and finishes.
List<Widget> pictureAreaPage(InspectorControls c) {
  final scans = c.editor.negatives;
  final picked = scans.pickedArea != null;
  return [
    Section(title: 'Picture Area', detail: _pictureAreaDetail, children: [
      InfoRow('Measured on', picked ? 'Picked area' : 'Middle of the frame'),
    ]),
    Section(title: 'Roll', children: [
      PillButton('Use on Whole Roll',
          expand: true,
          onPressed: picked && scans.rollFrameCount >= 2 ? scans.areaOnRoll : null),
    ]),
    Section(title: 'Finish', children: [
      PillButton('Clear Picture Area', expand: true, onPressed: picked ? scans.clearArea : null),
      PillButton('Done',
          expand: true, variant: ButtonVariant.accent, onPressed: scans.finishArea),
    ]),
  ];
}

/// What the scan was made with and under, and the light frame that evens its light out, which
/// a layout with a page of its own for the light source leaves there.
Section scanSetupSection(InspectorControls c, {bool lightFrames = true}) {
  final scans = c.editor.negatives;
  final negative = scans.negative ?? const {};
  final found = scans.scannedWithName;
  final detectedEnc = scans.detectedScanEncoding;
  final activeEnc = scanEncodingOf(negative);
  final showEncoding = scans.isUntaggedScan || activeEnc != null;
  final autoEncLabel = switch (detectedEnc) {
    'srgb' => 'Auto (sRGB γ2.2)',
    'linear' => 'Auto (Linear γ1.0)',
    _ => 'Auto',
  };
  // What a roll was scanned with is a fact about it, not a change to put back: no dot here.
  return Section(title: 'Scan Setup', initiallyOpen: false, children: [
    ?rollScope(scans, scans.setupOnWholeRoll, scans.setSetupOnWholeRoll),
    PickerField<String?>(
      label: 'Scanned With',
      detail: scannedWithDetail,
      value: negative['camera'] as String?,
      options: [
        PickerOption(null, found == null ? 'Auto' : 'Auto ($found)'),
        const PickerOption('generic', 'Generic Camera'),
        const PickerOption('scanner', 'Film Scanner'),
      ],
      onChanged: (v) => scans.readSetup({'camera': v}),
    ),
    PickerField<String>(
      label: 'Scanned Under',
      detail: scannedUnderDetail,
      value: negative['scanLight'] as String? ?? 'white',
      options: scanLightOptions,
      onChanged: (v) => scans.readSetup({'scanLight': v}),
    ),
    if (showEncoding)
      PickerField<String?>(
        label: 'Scan Encoding',
        detail: 'How untagged scans without an embedded colour profile encode light. '
            'Use Linear (γ1.0) for VueScan or SilverFast 48-bit linear raw TIFFs, and '
            'sRGB (γ2.2) for flatbed scanner software such as Epson Scan.',
        value: activeEnc,
        options: [
          PickerOption(null, autoEncLabel),
          const PickerOption('linear', 'Linear (γ1.0)'),
          const PickerOption('srgb', 'sRGB (γ2.2)'),
        ],
        onChanged: scans.setScanEncoding,
      ),
    if (lightFrames) ..._lightFrameControls(c),
  ]);
}

/// What the reading takes back out of the scan: the dyes' crosstalk and its stray light.
Section scanCorrectionSection(InspectorControls c) {
  final scans = c.editor.negatives;
  final negative = scans.negative ?? const {};
  final flare = negative['flare'] as num?;
  final flareRGB = negative['flareRGB'] as List?;
  final autoFlare = flare == null && flareRGB == null;
  final perChannelFlare = flareRGB != null && flareRGB.length == 3;
  final isMono = c.stock?['monochrome'] == true;
  final changed = (negative['crosstalk'] as num? ?? 1) != 0 ||
      (negative['density'] as num? ?? 1) != 1 ||
      !autoFlare;
  // Put back, the scan separates nothing, reads as it measures, and has its flare measured.
  void reset() =>
      scans.read(const {'crosstalk': 0, 'density': null, 'flare': null, 'flareRGB': null});
  return Section(
      title: 'Scan Correction', initiallyOpen: false, changed: changed, onReset: reset, children: [
    AdjustmentRow(
      label: 'Colour Separation',
      detail: _separationDetail,
      value: (negative['crosstalk'] as num? ?? 1).toDouble(),
      range: const SliderRange(min: 0, max: 1, step: .01, def: 0),
      onChanged: scans.setCrosstalk,
      onEnd: c.editor.endEdit,
    ),
    AdjustmentRow(
      label: 'Density Strength',
      detail: _densityDetail,
      value: (negative['density'] as num? ?? 1).toDouble(),
      range: const SliderRange(min: .5, max: 1.5, step: .01, def: 1),
      unit: '%',
      readoutScale: 100,
      displayUnitOnDesktop: true,
      onChanged: scans.setDensity,
      onEnd: c.editor.endEdit,
    ),
    FlareMaskVisual(diagnostics: scans.diagnostics, autoMeasured: autoFlare),
    SwitchRow(
      label: 'Measure Flare',
      detail: _flareDetail,
      value: autoFlare,
      onChanged: scans.setMeasureFlare,
    ),
    if (!autoFlare && !isMono)
      SwitchRow(
        label: 'Per-Channel RGB Flare',
        detail: 'Trim Red, Green and Blue stray light independently for orange-mask veiling glare.',
        value: perChannelFlare,
        onChanged: scans.setPerChannelFlare,
      ),
    if (!autoFlare && !perChannelFlare)
      AdjustmentRow(
        label: 'Flare',
        detail: _flareDetail,
        value: (flare ?? 0).toDouble(),
        range: const SliderRange(min: 0, max: .02, step: .0005, def: 0),
        unit: '%',
        readoutScale: 100,
        displayUnitOnDesktop: true,
        onChanged: scans.setFlare,
        onEnd: c.editor.endEdit,
      ),
    if (perChannelFlare) ...[
      for (final (ch, label) in const [(0, 'Red Flare'), (1, 'Green Flare'), (2, 'Blue Flare')])
        AdjustmentRow(
          label: label,
          detail: _flareDetail,
          value: ((flareRGB[ch] as num?)?.toDouble() ?? 0).clamp(0.0, 0.02),
          range: const SliderRange(min: 0, max: .02, step: .0005, def: 0),
          unit: '%',
          readoutScale: 100,
          displayUnitOnDesktop: true,
          onChanged: (v) => scans.setFlareChannel(ch, v),
          onEnd: c.editor.endEdit,
        ),
    ],
  ]);
}

/// Dedicated density-space grain and colour-noise cleanup controls.
Section noiseSection(InspectorControls c) {
  final scans = c.editor.negatives;
  final negative = scans.negative ?? const {};
  final isMono = c.stock?['monochrome'] == true;
  final chroma = isMono ? 0.0 : chromaDenoiseOf(negative);
  final luma = lumaDenoiseOf(negative);
  final active = chroma > 0.001 || luma > 0.001;
  final changed = (!isMono && chroma != defaultChromaDenoise) ||
      luma > 0.001 ||
      negative['denoiseDetail'] != null ||
      negative['denoiseSize'] != null;
  void reset() => scans.read(const {
        'chromaDenoise': defaultChromaDenoise,
        'lumaDenoise': null,
        'denoiseDetail': null,
        'denoiseSize': null,
      });
  return Section(title: 'Noise', initiallyOpen: false, changed: changed, onReset: reset, children: [
    if (!isMono)
      AdjustmentRow(
        label: 'Color Noise',
        detail: _chromaDenoiseDetail,
        value: chroma,
        range: const SliderRange(min: 0, max: 1, step: .01, def: defaultChromaDenoise),
        unit: '%',
        readoutScale: 100,
        displayUnitOnDesktop: true,
        onChanged: scans.setChromaDenoise,
        onEnd: c.editor.endEdit,
      ),
    AdjustmentRow(
      label: 'Grain Smoothing',
      detail: _lumaDenoiseDetail,
      value: luma,
      range: const SliderRange(min: 0, max: 1, step: .01, def: 0),
      unit: '%',
      readoutScale: 100,
      displayUnitOnDesktop: true,
      onChanged: scans.setLumaDenoise,
      onEnd: c.editor.endEdit,
    ),
    if (active) ...[
      AdjustmentRow(
        label: 'Detail Preservation',
        detail: _denoiseDetailDetail,
        value: denoiseDetailOf(negative),
        range: const SliderRange(min: 0, max: 1, step: .01, def: .5),
        unit: '%',
        readoutScale: 100,
        displayUnitOnDesktop: true,
        onChanged: scans.setDenoiseDetail,
        onEnd: c.editor.endEdit,
      ),
      AdjustmentRow(
        label: 'Noise Size',
        detail: _denoiseSizeDetail,
        value: denoiseSizeOf(negative),
        range: const SliderRange(min: 0, max: 1, step: .01, def: .5),
        unit: '%',
        readoutScale: 100,
        displayUnitOnDesktop: true,
        onChanged: scans.setDenoiseSize,
        onEnd: c.editor.endEdit,
      ),
    ],
  ]);
}

/// What the frame is balanced on, 2-point crossover neutral & slopes, and balance strength:
/// shown above white balance for the current reading.
List<Widget> negativeBalanceControls(InspectorControls c) {
  final scans = c.editor.negatives;
  final negative = scans.negative;
  if (negative == null || !scans.readsCurrent) return const [];
  final balance = balanceOf(negative);
  final strength = balanceStrengthOf(negative);
  final redSlope = redSlopeOf(negative);
  final blueSlope = blueSlopeOf(negative);
  final picked = negative['neutral'] != null;
  final pickedShadow = negative['shadowNeutral'] != null;
  final isMono = c.stock?['monochrome'] == true;
  final slopesMoved = (redSlope - 1.0).abs() > 0.001 || (blueSlope - 1.0).abs() > 0.001;
  return [
    PickerField<String>(
      label: 'Balance',
      detail: _balanceDetail,
      value: balance,
      options: const [
        PickerOption('frame', 'Frame'),
        PickerOption('roll', 'Roll'),
        PickerOption('none', 'None'),
      ],
      onChanged: (v) => scans.read({'balance': v}),
    ),
    if (balance == 'roll' && negative['roll'] == null)
      const ScanHint('This roll is not measured yet, so the frame is balanced on its own. '
          'Measure it in the Roll panel.'),
    if (balance != 'none' && !isMono) ...[
      AdjustmentRow(
        label: 'Balance Strength',
        detail: _balanceStrengthDetail,
        value: strength,
        range: const SliderRange(min: 0, max: 1, step: .01, def: 1),
        unit: '%',
        readoutScale: 100,
        displayUnitOnDesktop: true,
        onChanged: scans.setBalanceStrength,
        onEnd: c.editor.endEdit,
      ),
      Row(children: [
        Expanded(
          child: PillButton(
            picked ? 'Neutral ✓' : 'Pick Neutral',
            expand: true,
            selected: scans.picking == 'neutral',
            onPressed: () => scans.setPicking(scans.picking == 'neutral' ? null : 'neutral'),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: PillButton(
            pickedShadow ? 'Shadow ✓' : 'Shadow Neutral',
            expand: true,
            selected: scans.picking == 'shadowNeutral',
            onPressed: () =>
                scans.setPicking(scans.picking == 'shadowNeutral' ? null : 'shadowNeutral'),
          ),
        ),
      ]),
      if (picked || pickedShadow)
        PillButton(
          picked && pickedShadow ? 'Clear Neutrals' : 'Clear Neutral',
          expand: true,
          onPressed: scans.clearNeutral,
        ),
    ],
    if (!isMono) ...[
      AdjustmentRow(
        label: 'Red Slope',
        detail: _slopeDetail,
        value: redSlope,
        range: const SliderRange(min: 0.7, max: 1.3, step: .01, def: 1),
        unit: '%',
        readoutScale: 100,
        displayUnitOnDesktop: true,
        onChanged: scans.setRedSlope,
        onEnd: c.editor.endEdit,
      ),
      AdjustmentRow(
        label: 'Blue Slope',
        detail: _slopeDetail,
        value: blueSlope,
        range: const SliderRange(min: 0.7, max: 1.3, step: .01, def: 1),
        unit: '%',
        readoutScale: 100,
        displayUnitOnDesktop: true,
        onChanged: scans.setBlueSlope,
        onEnd: c.editor.endEdit,
      ),
      if (slopesMoved) PillButton('Reset Slopes', expand: true, variant: ButtonVariant.quiet, onPressed: scans.resetSlopes),
    ],
  ];
}

/// Update Reading, for an edit saved with an earlier reading than the engine's.
Section? updateReadingSection(InspectorControls c) {
  final scans = c.editor.negatives;
  if (!scans.canUpdateReading) return null;
  return Section(title: 'Reading', detail: _updateReadingDetail, children: [
    PillButton('Update Reading', expand: true, onPressed: scans.updateReading),
  ]);
}

/// An earlier reading's light and how far the dyes' crosstalk is undone.
Section scanColourSection(InspectorControls c) {
  final scans = c.editor.negatives;
  final negative = scans.negative ?? const {};
  return Section(title: 'Colour Separation', children: [
    PickerField<String>(
      label: 'Scanned Under',
      value: negative['scanLight'] as String? ?? 'white',
      options: _firstScanLights,
      onChanged: (v) => scans.read({'scanLight': v}),
    ),
    AdjustmentRow(
      label: 'Crosstalk Correction',
      detail: _crosstalkDetail,
      value: (negative['crosstalk'] as num? ?? 0).toDouble(),
      range: const SliderRange(min: 0, max: 1, step: .01, def: 0),
      onChanged: scans.setCrosstalk,
      onEnd: c.editor.endEdit,
    ),
  ]);
}

/// The light frame that evens out the scan's light. Light frames are kept by a host with a file
/// system, not by a browser.
Section? lightSourceSection(InspectorControls c) {
  final controls = _lightFrameControls(c);
  return controls.isEmpty ? null : Section(title: 'Light Source', children: controls);
}

List<Widget> _lightFrameControls(InspectorControls c) {
  final scans = c.editor.negatives;
  if (!scans.keepsLightFrames) return const [];
  final lightFrame = scans.negative?['lightFrame'] as String?;
  final frames = scans.lightFrames;
  return [
    PickerField<String?>(
      label: scans.readsCurrent ? 'Light Frame' : null,
      value: frames.any((f) => f['id'] == lightFrame) ? lightFrame : null,
      options: [
        const PickerOption(null, 'As Scanned'),
        for (final f in frames) PickerOption(f['id'] as String, f['name'] as String),
      ],
      onChanged: (id) => scans.readSetup({'lightFrame': id}),
    ),
    PillButton('Add Light Frame…', expand: true, onPressed: scans.chooseLightFrame),
    PillButton('Remove Light Frame', expand: true,
        onPressed: lightFrame == null ? null : scans.removeLightFrame),
  ];
}

/// Whether a section's changes are made on the shown frame alone or on every frame of its roll,
/// shown while the roll has more than one frame in the strip, open or waiting.
Widget? rollScope(NegativeScans scans, bool wholeRoll, ValueChanged<bool> onChanged) {
  if (scans.rollSize < 2) return null;
  return Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: SegmentedControl<bool>(
      items: const [(false, 'This Frame'), (true, 'Whole Roll')],
      selected: wholeRoll,
      onChanged: onChanged,
    ),
  );
}
