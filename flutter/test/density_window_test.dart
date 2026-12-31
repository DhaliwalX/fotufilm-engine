import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, Scaffold;
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/library_model.dart';
import 'package:fotufilm_flutter/model/negative_document.dart';
import 'package:fotufilm_flutter/ui/inspector/controls.dart';
import 'package:fotufilm_flutter/ui/inspector/negative_panel.dart';
import 'package:fotufilm_flutter/ui/inspector/negative_tone_curve.dart';
import 'package:fotufilm_flutter/ui/inspector/negative_visuals.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/library/negative_folders_panel.dart';

class _FakeDensityEngine implements EngineConnection {
  _FakeDensityEngine(this.densityByCall);
  final List<double> densityByCall;
  final List<String> methods = [];
  int _idx = 0;

  @override
  bool get opensPaths => false;
  @override
  bool get exportsInBackground => false;
  @override
  bool get picturesAreDisplayP3 => true;
  @override
  Map<String, dynamic> get capabilities => const {};
  @override
  int? get address => null;

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    methods.add(method);
    if (method == 'negativeSampleDensity') {
      final d = densityByCall[_idx < densityByCall.length ? _idx++ : densityByCall.length - 1];
      return EngineReply({'density': d, 'rgb': [0.2, 0.1, 0.05]}, null);
    }
    return EngineReply(const <String, dynamic>{}, null);
  }

  @override
  Future<EngineReply> callWithProgress(String method, Map<String, dynamic> params,
      void Function(Map<String, dynamic> progress) onProgress) => call(method, params);

  @override
  Future<EngineReply> callInBackground(String method, Map<String, dynamic> params,
      [void Function(Map<String, dynamic> progress)? onProgress]) => call(method, params);

  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) => call(method, params);

  @override
  void cancel() {}
  @override
  void cancelBackground() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
  });

  EditorModel makeEditor({EngineConnection? engine, Map<String, Object?>? diagnostics}) {
    final editor = EditorModel(catalogue);
    if (engine != null) editor.engine = engine;
    final negEdit = defaultEdit(catalogue, 'gold200')..['negative'] = newNegative('white', 2);
    final doc = PhotoDocument(
      path: 'frame009.nef',
      handle: 1,
      width: 600,
      height: 400,
      history: History(negEdit),
    );
    if (diagnostics != null) {
      doc.shownAnswer = {
        'negativeMeasure': {'diagnostics': diagnostics},
      };
    }
    editor.documents.add(doc);
    editor.activeIndex = 0;
    return editor;
  }

  test('setDMin, setDMax, min-span enforcement, and resetDensityWindow update negative edit', () {
    final editor = makeEditor(diagnostics: {
      'measuredDMin': 0.04,
      'measuredDMax': 1.24,
      'autoDMin': -0.22,
      'autoDMax': 0.96,
      'targetWhiteDensity': 1.25,
    });
    // Auto-range Dmin is strictly bounded below by 0 (max(autoDMin, 0)) while manual Dmin can go negative.
    expect(hasDensityWindow(editor.negatives.negative), isFalse);
    expect(editor.negatives.effectiveDMin, closeTo(0.0, 1e-6));
    expect(editor.negatives.effectiveDMax, closeTo(0.96, 1e-6));

    // Moving Dmin from Auto seeds Dmax from Auto so the image transitions smoothly with zero jump.
    editor.negatives.setDMin(0.12);
    expect(dMinOf(editor.negatives.negative), closeTo(0.12, 1e-6));
    expect(dMaxOf(editor.negatives.negative), closeTo(0.96, 1e-6));
    expect(hasDensityWindow(editor.negatives.negative), isTrue);

    editor.negatives.setDMax(1.45);
    expect(dMaxOf(editor.negatives.negative), closeTo(1.45, 1e-6));

    // Pushing Dmin past Dmax - 0.15 pushes Dmax forward to maintain minimum span.
    editor.negatives.setDMin(1.40);
    expect(dMinOf(editor.negatives.negative), closeTo(1.40, 1e-6));
    expect(dMaxOf(editor.negatives.negative), closeTo(1.55, 1e-6));

    // Pulling Dmax below Dmin + 0.15 pulls Dmin down to maintain minimum span.
    editor.negatives.setDMax(0.80);
    expect(dMaxOf(editor.negatives.negative), closeTo(0.80, 1e-6));
    expect(dMinOf(editor.negatives.negative), closeTo(0.65, 1e-6));

    // Negative Dmin (lifting shadows below clear film base) is supported inside slider range.
    editor.negatives.setDMin(-0.45);
    expect(dMinOf(editor.negatives.negative), closeTo(-0.45, 1e-6));

    // Resetting clears Dmin, Dmax, and Gamma back to Auto.
    editor.negatives.resetDensityWindow();
    expect(hasDensityWindow(editor.negatives.negative), isFalse);
    expect(dMinOf(editor.negatives.negative), isNull);
    expect(dMaxOf(editor.negatives.negative), isNull);
    expect(dGammaOf(editor.negatives.negative), closeTo(1.0, 1e-6));

    // Adjusting Gamma from Auto seeds Auto Dmin/Dmax seamlessly with zero jump.
    editor.negatives.setDGamma(1.45);
    expect(hasDensityWindow(editor.negatives.negative), isTrue);
    expect(dGammaOf(editor.negatives.negative), closeTo(1.45, 1e-6));
    expect(dMinOf(editor.negatives.negative), closeTo(0.0, 1e-6));
    expect(dMaxOf(editor.negatives.negative), closeTo(0.96, 1e-6));

    // Gamma clamps within [0.4, 2.5] and clears when returned to 1.0.
    editor.negatives.setDGamma(5.0);
    expect(dGammaOf(editor.negatives.negative), closeTo(2.5, 1e-6));
    editor.negatives.setDGamma(0.1);
    expect(dGammaOf(editor.negatives.negative), closeTo(0.4, 1e-6));
    editor.negatives.setDGamma(1.0);
    expect(editor.negatives.negative?['dGamma'], isNull);

    editor.negatives.resetDensityWindow();
    expect(hasDensityWindow(editor.negatives.negative), isFalse);

    // Setting a Tone Curve from Auto seeds Auto Dmin/Dmax seamlessly and persists dCurve/dRedCurve.
    final sCurve = [
      [0.0, 0.0],
      [0.25, 0.18],
      [0.75, 0.82],
      [1.0, 1.0],
    ];
    editor.negatives.setCurvePoints('rgb', sCurve, commit: true);
    expect(hasDensityWindow(editor.negatives.negative), isTrue);
    expect(editor.negatives.curveModified('rgb'), isTrue);
    expect(dMinOf(editor.negatives.negative), closeTo(0.0, 1e-6));
    expect(dMaxOf(editor.negatives.negative), closeTo(0.96, 1e-6));

    editor.negatives.setCurvePoints('r', [
      [0.0, 0.0],
      [0.5, 0.65],
      [1.0, 1.0],
    ], commit: true);
    expect(editor.negatives.curveModified('r'), isTrue);
    expect(editor.negatives.curveModified('g'), isFalse);

    // Resetting a single channel leaves other channels intact; resetting the window clears all.
    editor.negatives.resetCurve('r');
    expect(editor.negatives.curveModified('r'), isFalse);
    expect(editor.negatives.curveModified('rgb'), isTrue);
    editor.negatives.resetDensityWindow();
    expect(editor.negatives.anyCurveModified, isFalse);
    expect(hasDensityWindow(editor.negatives.negative), isFalse);
  });

  test('Fritsch–Carlson monotone cubic spline interpolates knots without overshoot', () {
    final pts = [
      [0.0, 0.0],
      [0.25, 0.16],
      [0.50, 0.50],
      [0.75, 0.84],
      [1.0, 1.0],
    ];
    final slopes = toneCurveSlopes(pts);
    for (final p in pts) {
      expect(evaluateToneCurve(pts, slopes, p[0]), closeTo(p[1], 1e-5));
    }
    var prev = 0.0;
    for (var i = 1; i <= 100; i++) {
      final y = evaluateToneCurve(pts, slopes, i / 100.0);
      expect(y, greaterThanOrEqualTo(prev - 1e-6));
      prev = y;
    }
    // Flat plateau must stay flat with zero overshoot.
    final flat = [
      [0.0, 0.0],
      [0.3, 0.5],
      [0.7, 0.5],
      [1.0, 1.0],
    ];
    final flatSlopes = toneCurveSlopes(flat);
    for (var u = 0.30; u <= 0.70; u += 0.05) {
      expect(evaluateToneCurve(flat, flatSlopes, u), closeTo(0.5, 1e-4));
    }
  });

  test('Pick Dmin and Pick Dmax sample via negativeSampleDensity RPC', () async {
    final fake = _FakeDensityEngine([0.08, 1.38]);
    final editor = makeEditor(engine: fake);

    editor.negatives.setPicking('dMin');
    await editor.negatives.sample(const Offset(0.25, 0.5));
    expect(fake.methods.last, 'negativeSampleDensity');
    expect(editor.negatives.picking, isNull);
    expect(dMinOf(editor.negatives.negative), closeTo(0.08, 1e-6));

    editor.negatives.setPicking('dMax');
    await editor.negatives.sample(const Offset(0.75, 0.5));
    expect(fake.methods.last, 'negativeSampleDensity');
    expect(dMaxOf(editor.negatives.negative), closeTo(1.38, 1e-6));
  });

  testWidgets('densityWindowSection and DensityWindowVisual render cleanly without overflow',
      (tester) async {
    final hist = List<double>.generate(48, (i) => (i < 24 ? i / 24.0 : (48 - i) / 24.0));
    final editor = makeEditor(diagnostics: {
      'measuredDMin': 0.05,
      'measuredDMax': 1.32,
      'targetWhiteDensity': 1.25,
      'densityHistogram': hist,
      'densityHistogramMaxD': 3.0,
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PaletteScope(
            palette: Palette.darkPalette,
            child: SizedBox(
              width: 268,
              height: 600,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [densityWindowSection(InspectorControls(editor))],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    expect(find.text('Density & Tone Curve'), findsOneWidget);
    expect(find.text('Density Window · Auto'), findsOneWidget);
    expect(find.text('Pick Dmin'), findsOneWidget);
    expect(find.text('Pick Dmax'), findsOneWidget);
    expect(find.text('Tone Curve'), findsOneWidget);
    expect(find.byType(NegativeToneCurveEditor), findsOneWidget);
    expect(find.byKey(const ValueKey('negative-tone-curve-canvas')), findsOneWidget);
    expect(find.byKey(const ValueKey('curve-channel-rgb')), findsOneWidget);
    expect(find.byKey(const ValueKey('curve-channel-r')), findsOneWidget);
    expect(find.text('Curve Preset'), findsNothing);
    expect(find.text('Auto Range'), findsOneWidget);
    expect(find.byType(DensityWindowVisual), findsOneWidget);

    // Tapping Pick Dmin toggles picking mode.
    await tester.tap(find.text('Pick Dmin'));
    await tester.pump();
    expect(editor.negatives.picking, 'dMin');

    // Tapping the Red channel dot switches active curve channel cleanly.
    await tester.tap(find.byKey(const ValueKey('curve-channel-r')));
    await tester.pump();
  });

  testWidgets('negativeFilmSection & filmBaseSection omit Est. Base and Base looks like',
      (tester) async {
    final editor = makeEditor(diagnostics: {
      'anchorRGB': [0.85, 0.42, 0.24],
      'effectiveBorder': [0.85, 0.42, 0.24],
      'baseDensities': [0.22, 0.54, 0.86],
    });
    editor.active!.negativeScan = {
      'suggestions': [
        {
          'films': [
            {'id': 'portra400', 'name': 'Portra 400'},
          ],
        },
      ],
    };

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PaletteScope(
            palette: Palette.darkPalette,
            child: SizedBox(
              width: 268,
              height: 600,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    negativeFilmSection(InspectorControls(editor)),
                    filmBaseSection(InspectorControls(editor)),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    expect(find.text('Film'), findsOneWidget);
    expect(find.text('Base looks like'), findsNothing);
    expect(find.text('Est. Base'), findsNothing);
    expect(find.text('Sampled Base'), findsNothing);
    expect(find.text('Pick Clear Film'), findsOneWidget);
  });

  testWidgets('a negative has the library\'s folders beside it, which open there or in the library',
      (tester) async {
    final editor = makeEditor();
    final folder = LibraryFolder(
      id: 'f1',
      path: '/scans/test-roll',
      name: 'test-roll',
      added: 1,
      negative: true,
    )
      ..status = 'ready'
      ..photos = [
        LibraryPhoto(
          folderId: 'f1',
          root: '/scans/test-roll',
          path: '001.dng',
          size: 100,
          modified: 1,
          negative: true,
        ),
      ];
    final trips = LibraryFolder(id: 'f2', path: '/trips', name: 'Trips', added: 2)
      ..status = 'ready';
    editor.library
      ..ensureLoaded()
      ..folders.addAll([folder, trips]);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PaletteScope(
            palette: Palette.darkPalette,
            child: SizedBox(
              width: 236,
              height: 600,
              child: NegativeFoldersPanel(editor: editor),
            ),
          ),
        ),
      ),
    );

    expect(find.text('Negatives'), findsOneWidget);
    expect(find.text('test-roll'), findsOneWidget);
    expect(find.text('Films'), findsNothing);
    expect(find.text('Presets'), findsNothing);

    // Photographs open in the library, at the place or the folder chosen.
    await tester.tap(find.text('Trips'));
    expect((editor.library.open, editor.library.scope), (true, (folderId: 'f2', path: '')));
    editor.library.setOpen(false);
    await tester.tap(find.text('Photos'));
    expect((editor.library.open, editor.library.scope), (true, allPhotos));
    editor.library.setOpen(false);
    await tester.pumpAndSettle();
  });
}
