import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/negative_document.dart';
import 'package:fotufilm_flutter/ui/inspector/controls.dart';
import 'package:fotufilm_flutter/ui/inspector/expose_panel.dart';
import 'package:fotufilm_flutter/ui/inspector/negative_visuals.dart';
import 'package:material_ui/material_ui.dart' show DefaultMaterialLocalizations;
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

  testWidgets('Expose tab omits Auto-Timing, timing meter, and white balance crossover graph',
      (tester) async {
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
        }),
    )..shownAnswer = {
        'negativeMeasure': {
          'diagnostics': {
            'crossoverLocked': true,
            'gains': [1.08, 1.0, 0.93],
            'midtoneStops': -1.2,
            'highlightStops': 1.8,
            'timedHighlightStops': 2.3219,
          },
        },
      };
    editor.documents.add(doc);
    editor.activeIndex = 0;
    final controls = InspectorControls(editor);

    await tester.pumpWidget(
      Localizations(
        locale: const Locale('en', 'US'),
        delegates: const [
          DefaultWidgetsLocalizations.delegate,
          DefaultMaterialLocalizations.delegate,
        ],
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: PaletteScope(
            palette: Palette.darkPalette,
            child: SingleChildScrollView(
              child: SizedBox(
                width: 280,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    lightSection(controls),
                    whiteBalanceSection(controls),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    expect(find.text('Auto-Timing'), findsNothing);
    expect(find.textContaining('Timing ·'), findsNothing);
    expect(find.text('0 = Neutral'), findsNothing);
    expect(find.text('2-pt Crossover'), findsNothing);
    expect(find.text('Balance'), findsOneWidget);
    expect(find.text('Pick Neutral'), findsOneWidget);
    expect(find.text('Shadow Neutral'), findsOneWidget);
    expect(find.text('Red Slope'), findsOneWidget);
    expect(find.text('Blue Slope'), findsOneWidget);
  });
}
