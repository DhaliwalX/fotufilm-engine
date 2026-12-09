import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/negative_document.dart';
import 'package:fotufilm_flutter/ui/inspector/negative_visuals.dart';
import 'package:fotufilm_flutter/ui/kit/adjustment.dart';
import 'package:fotufilm_flutter/ui/kit/help.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';

Widget _wrap(Widget child) => Directionality(
      textDirection: TextDirection.ltr,
      child: PaletteScope(
        palette: Palette.darkPalette,
        child: SizedBox(width: 280, child: child),
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async {
    await IconLibrary.load();
    catalogue = await Catalogue.load();
  });

  test('quick-win negative helpers return sane defaults and clamps', () {
    expect(borderAnchorOf(null), 'filmBase');
    expect(borderAnchorOf({'borderAnchor': 'backlight'}), 'backlight');
    expect(timingOf(null), 'standard');
    expect(timingOf({'timing': 'night'}), 'night');
    expect(balanceStrengthOf(null), 1.0);
    expect(balanceStrengthOf({'balanceStrength': 0.65}), 0.65);
    expect(balanceStrengthOf({'balanceStrength': 2.0}), 1.0);
    expect(redSlopeOf(null), 1.0);
    expect(redSlopeOf({'redSlope': 1.15}), 1.15);
    expect(redSlopeOf({'redSlope': 0.2}), 0.7);
    expect(blueSlopeOf({'blueSlope': 1.8}), 1.3);
    expect(chromaDenoiseOf(null), 0.0);
    expect(chromaDenoiseOf({'chromaDenoise': 0.65}), 0.65);
    expect(chromaDenoiseOf({'chromaDenoise': 2.0}), 1.0);
    expect(lumaDenoiseOf(null), 0.0);
    expect(lumaDenoiseOf({'lumaDenoise': 0.25}), 0.25);
    expect(lumaDenoiseOf({'lumaDenoise': -0.5}), 0.0);
    expect(denoiseDetailOf(null), 0.5);
    expect(denoiseDetailOf({'denoiseDetail': 0.8}), 0.8);
    expect(denoiseDetailOf({'denoiseDetail': 1.5}), 1.0);
    expect(denoiseSizeOf(null), 0.5);
    expect(denoiseSizeOf({'denoiseSize': 0.2}), 0.2);
    expect(denoiseSizeOf({'denoiseSize': -0.3}), 0.0);
    expect(isGenericNegativeId(genericColorNegativeId), isTrue);
    expect(isGenericNegativeId(genericBwNegativeId), isTrue);
    expect(isGenericNegativeId('gold200'), isFalse);
  });

  test('readout formats small percentage flare steps to 1 decimal and whole-percent sliders to 0 decimals', () {
    const flareRange = SliderRange(min: 0, max: .02, step: .0005, def: 0);
    expect(readout(0.008, flareRange, '%', scale: 100), '0.8%');
    expect(readout(0.0, flareRange, '%', scale: 100), '0.0%');

    const strengthRange = SliderRange(min: 0, max: 1, step: .01, def: 1);
    expect(readout(0.65, strengthRange, '%', scale: 100), '65%');
  });

  test('setBorderAnchor clears sampled border and setPerChannelFlare seeds from cached auto flare', () {
    final editor = EditorModel(catalogue);
    final doc = PhotoDocument(
      path: '/roll/frame.nef',
      handle: 1,
      width: 600,
      height: 400,
      history: History(defaultEdit(catalogue)
        ..['stock'] = 'portra400'
        ..['negative'] = {
          'reading': 2,
          'scanLight': 'white',
          'border': [0.82, 0.41, 0.22],
        }),
    )..shownAnswer = {
        'negativeMeasure': {
          'diagnostics': {
            'holderDetected': true,
            'flareSharesRGB': [0.0082, 0.0041, 0.0019],
          },
        },
      };
    editor.documents.add(doc);
    editor.activeIndex = 0;

    // Switching Clear Film -> Backlight clears any previously sampled rebate border.
    editor.negatives.setBorderAnchor('backlight');
    expect(editor.negatives.negative?['borderAnchor'], 'backlight');
    expect(editor.negatives.negative?['border'], isNull);

    // Switching Measure Flare off caches auto RGB shares, then enabling Per-Channel RGB Flare seeds them.
    editor.negatives.setMeasureFlare(false);
    expect(editor.negatives.negative?['flare'], isNotNull);
    editor.negatives.setPerChannelFlare(true);
    final seeded = editor.negatives.negative?['flareRGB'] as List?;
    expect(seeded, isNotNull);
    expect((seeded![0] as num).toDouble(), closeTo(0.0082, 1e-6));
    expect((seeded[1] as num).toDouble(), closeTo(0.0041, 1e-6));
    expect((seeded[2] as num).toDouble(), closeTo(0.0019, 1e-6));

    // Color Noise defaults to 50% on new negatives and stores explicit 0.0 when turned off.
    expect(newNegative('white', 2)['chromaDenoise'], 0.5);
    editor.negatives.setChromaDenoise(0.55);
    expect(editor.negatives.negative?['chromaDenoise'], closeTo(0.55, 1e-6));
    editor.negatives.setChromaDenoise(0.0);
    expect(editor.negatives.negative?['chromaDenoise'], 0.0);
    editor.negatives.setLumaDenoise(0.35);
    expect(editor.negatives.negative?['lumaDenoise'], closeTo(0.35, 1e-6));
    editor.negatives.setLumaDenoise(0.0);
    expect(editor.negatives.negative?['lumaDenoise'], isNull);
    editor.negatives.setDenoiseDetail(0.8);
    expect(editor.negatives.negative?['denoiseDetail'], closeTo(0.8, 1e-6));
    editor.negatives.setDenoiseDetail(0.5);
    expect(editor.negatives.negative?['denoiseDetail'], isNull);
    editor.negatives.setDenoiseSize(0.25);
    expect(editor.negatives.negative?['denoiseSize'], closeTo(0.25, 1e-6));
    editor.negatives.setDenoiseSize(0.5);
    expect(editor.negatives.negative?['denoiseSize'], isNull);
  });

  testWidgets('FilmBaseAnchorVisual renders empty state, Clear Film, Backlight, densities, and clipped warning',
      (tester) async {
    // Explicit empty state when diagnostics have not arrived yet (no fake orange swatch).
    await tester.pumpWidget(_wrap(const FilmBaseAnchorVisual(
      anchor: 'filmBase',
      sampled: false,
      diagnostics: null,
    )));
    expect(find.text('Waiting for scan reading…'), findsOneWidget);

    await tester.pumpWidget(_wrap(const FilmBaseAnchorVisual(
      anchor: 'filmBase',
      sampled: true,
      diagnostics: {
        'anchorRGB': [0.85, 0.42, 0.24],
        'effectiveBorder': [0.85, 0.42, 0.24],
        'baseDensities': [0.22, 0.54, 0.86],
      },
    )));
    expect(find.text('Sampled Base'), findsOneWidget);
    expect(find.text('0.22 D'), findsOneWidget);
    expect(find.text('0.54 D'), findsOneWidget);
    expect(find.text('0.86 D'), findsOneWidget);
    expect(find.byType(HelpButton), findsOneWidget);

    await tester.pumpWidget(_wrap(const FilmBaseAnchorVisual(
      anchor: 'backlight',
      sampled: true,
      diagnostics: {
        'anchorRGB': [0.998, 0.996, 0.94],
        'effectiveBorder': [0.62, 0.26, 0.14],
        'anchorClipped': true,
        'baseDensities': [0.21, 0.58, 0.83],
      },
    )));
    expect(find.text('Backlight'), findsOneWidget);
    expect(find.text('− mask'), findsOneWidget);
    expect(find.text('Base'), findsOneWidget);
    expect(find.text('Clipped'), findsOneWidget);

    // Backlight with unsampled (estimated) border must NOT claim − mask subtraction happened.
    await tester.pumpWidget(_wrap(const FilmBaseAnchorVisual(
      anchor: 'backlight',
      sampled: false,
      diagnostics: {
        'anchorRGB': [0.85, 0.42, 0.24],
        'effectiveBorder': [0.85, 0.42, 0.24],
      },
    )));
    expect(find.text('Est. Base'), findsOneWidget);
    expect(find.text('Pick lamp'), findsOneWidget);
    expect(find.text('− mask'), findsNothing);
  });

  testWidgets('FlareMaskVisual renders empty state, auto vs manual holder status, and 1-decimal %',
      (tester) async {
    await tester.pumpWidget(_wrap(const FlareMaskVisual(autoMeasured: true, diagnostics: null)));
    expect(find.text('Waiting for flare reading…'), findsOneWidget);

    await tester.pumpWidget(_wrap(const FlareMaskVisual(
      autoMeasured: true,
      diagnostics: {
        'holderDetected': true,
        'flareSharesRGB': [0.0082, 0.0041, 0.0019],
      },
    )));
    expect(find.text('Holder · Auto'), findsOneWidget);
    expect(find.text('0.8%'), findsOneWidget);
    expect(find.text('0.4%'), findsOneWidget);
    expect(find.text('0.2%'), findsOneWidget);
    expect(find.byType(HelpButton), findsOneWidget);

    await tester.pumpWidget(_wrap(const FlareMaskVisual(
      autoMeasured: false,
      diagnostics: {
        'holderDetected': true,
        'flareSharesRGB': [0.005, 0.005, 0.005],
      },
    )));
    expect(find.text('Holder Masked · Manual'), findsOneWidget);
  });

  testWidgets('CrossoverCurveVisual renders truthful locked, clamped, rejected, blended, and empty states',
      (tester) async {
    await tester.pumpWidget(_wrap(const CrossoverCurveVisual(
      redSlope: 1.0,
      blueSlope: 1.0,
      balanceStrength: 0.65,
      balanceMode: 'frame',
      hasNeutral: false,
      hasShadowNeutral: false,
      diagnostics: null,
    )));
    expect(find.text('Waiting for balance reading…'), findsOneWidget);

    await tester.pumpWidget(_wrap(const CrossoverCurveVisual(
      redSlope: 1.08,
      blueSlope: 0.93,
      balanceStrength: 1.0,
      balanceMode: 'frame',
      hasNeutral: true,
      hasShadowNeutral: true,
      diagnostics: {
        'crossoverLocked': true,
        'crossoverClamped': false,
        'gains': [1.08, 1.0, 0.93],
        'neutralDensity': [0.9, 0.9, 0.9],
        'shadowNeutralDensity': [0.3, 0.3, 0.3],
        'rawResiduals': [
          [0.05, 0.10, 0.14],
          [-0.08, -0.02, 0.04],
        ],
        'correctedResiduals': [
          [0.0, 0.0, 0.0],
          [0.0, 0.0, 0.0],
        ],
      },
    )));
    expect(find.text('2-pt Crossover'), findsOneWidget);
    expect(find.text('R +8% · B -7%'), findsOneWidget);
    expect(find.text('0 = Neutral'), findsOneWidget);
    expect(find.byType(HelpButton), findsOneWidget);

    // Truthful rejection: even with both neutrals picked, crossoverLocked == false must NOT show green lock!
    await tester.pumpWidget(_wrap(const CrossoverCurveVisual(
      redSlope: 1.0,
      blueSlope: 1.0,
      balanceStrength: 1.0,
      balanceMode: 'frame',
      hasNeutral: true,
      hasShadowNeutral: true,
      diagnostics: {
        'crossoverLocked': false,
        'crossoverRejected': 'tooClose',
        'gains': [1.0, 1.0, 1.0],
      },
    )));
    expect(find.text('Pick wider tones'), findsOneWidget);
    expect(find.text('Needs 2 tones'), findsOneWidget);
    expect(find.text('2-pt Crossover'), findsNothing);

    await tester.pumpWidget(_wrap(const CrossoverCurveVisual(
      redSlope: 1.0,
      blueSlope: 1.0,
      balanceStrength: 0.65,
      balanceMode: 'frame',
      hasNeutral: false,
      hasShadowNeutral: false,
      diagnostics: {
        'crossoverLocked': false,
        'gains': [1.0, 1.0, 1.0],
      },
    )));
    expect(find.text('65% Balanced'), findsOneWidget);
  });

  testWidgets('TimingMeterVisual shows empty state when unread, Fixed +0.0 EV, and live shift',
      (tester) async {
    await tester.pumpWidget(_wrap(const TimingMeterVisual(timing: 'standard', diagnostics: null)));
    expect(find.text('Waiting for tone reading…'), findsOneWidget);

    await tester.pumpWidget(_wrap(const TimingMeterVisual(timing: 'fixed', diagnostics: null)));
    expect(find.text('Timing · Fixed'), findsOneWidget);
    expect(find.text('+0.0 EV'), findsOneWidget);

    await tester.pumpWidget(_wrap(const TimingMeterVisual(
      timing: 'night',
      diagnostics: {
        'midtoneStops': -2.1,
        'highlightStops': 0.7,
        'timedHighlightStops': 2.3219,
      },
    )));
    expect(find.text('Timing · Night'), findsOneWidget);
    expect(find.text('+0.0 EV'), findsOneWidget);
    expect(find.byType(HelpButton), findsOneWidget);
  });
}
