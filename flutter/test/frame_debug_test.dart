import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/frame_boundary_debug.dart';
import 'package:fotufilm_flutter/model/negative_document.dart';
import 'package:fotufilm_flutter/ui/inspector/controls.dart';
import 'package:fotufilm_flutter/ui/inspector/frame_debug_panel.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/frame_boundary_overlay.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
  });

  final sampleJson = <String, dynamic>{
    'width': 400,
    'height': 267,
    'angleDegrees': 0.95,
    'hasDarkHolder': true,
    'hasBrightSurround': false,
    'isOrangeFilm': true,
    'coreRBMedian': 1.15,
    'alreadyCropped': false,
    'windowQuad': [
      [0.10, 0.13],
      [0.88, 0.14],
      [0.87, 0.88],
      [0.09, 0.87],
    ],
    'filmQuad': [
      [0.12, 0.13],
      [0.88, 0.14],
      [0.87, 0.88],
      [0.11, 0.87],
    ],
    'pictureQuad': [
      [0.14, 0.14],
      [0.87, 0.15],
      [0.86, 0.87],
      [0.13, 0.86],
    ],
    'pictureBounds': [0.14, 0.15, 0.86, 0.86],
    'rebateQuads': [
      [
        [0.12, 0.14],
        [0.14, 0.14],
        [0.13, 0.86],
        [0.11, 0.86],
      ],
    ],
    'legacyBounds': null,
    'lampTrim': {'left': 8, 'right': 0, 'top': 0, 'bottom': 0},
    'rebateTrim': {'left': 7, 'right': 0, 'top': 0, 'bottom': 0},
    'grooveTrim': {'left': 1, 'right': 3, 'top': 3, 'bottom': 2},
    'baseSource': 'rebateStrip',
    'estimatedBase': [0.341, 0.162, 0.086],
    'rebateBase': [0.341, 0.162, 0.086],
    'cleanFilmBase': [0.339, 0.160, 0.085],
    'legacyBase': [0.167, 0.048, 0.012],
  };

  test('frameDebug panel is offered for scanned negatives in debug builds only', () {
    final negEdit = defaultEdit(catalogue, 'gold200')..['negative'] = newNegative('white', 2);
    final posEdit = defaultEdit(catalogue, 'gold200');
    expect(offersPanel(negEdit, 'frameDebug'), isTrue);
    expect(offersPanel(posEdit, 'frameDebug'), isFalse);
  });

  test('FrameBoundaryReport parses RPC JSON and FrameBoundaryDebugTool supplies uncropped render options', () {
    final editor = EditorModel(catalogue);
    final negEdit = defaultEdit(catalogue, 'gold200')..['negative'] = newNegative('white', 2);
    final doc = PhotoDocument(
      path: 'scan011.nef',
      handle: 1,
      width: 800,
      height: 534,
      history: History(negEdit),
    );
    editor.documents.add(doc);
    editor.activeIndex = 0;

    final report = FrameBoundaryReport.fromJson(sampleJson)!;
    expect(report.angleDegrees, closeTo(0.95, 1e-4));
    expect(report.rebateQuads.length, 1);
    expect(report.baseSource, 'rebateStrip');
    expect(report.legacyBounds, isNull);

    editor.frameDebug.report = report;
    editor.setPanel(Panel.frameDebug);
    expect(editor.frameDebug.showing, isTrue);

    final rawOpts = editor.renderOptions(doc);
    expect(rawOpts['cropMode'], isTrue);
    expect(rawOpts['original'], isTrue);

    editor.frameDebug.setShowRawScan(false);
    final invOpts = editor.renderOptions(doc);
    expect(invOpts['cropMode'], isTrue);
    expect(invOpts.containsKey('original'), isFalse);

    // Apply legacy base vs restore auto base
    editor.frameDebug.applyLegacyBase();
    expect((editor.edit['negative'] as Map)['border'], [0.167, 0.048, 0.012]);
    editor.frameDebug.restoreAutoBase();
    expect((editor.edit['negative'] as Map)['border'], isNull);

    // Apply picture quad as Picture Area and Crop
    editor.frameDebug.applyAsPictureArea();
    expect(((editor.edit['negative'] as Map)['area'] as List).length, 4);
    editor.frameDebug.applyAsCrop();
    expect(editor.edit['cropShape'], 'corners');
  });

  testWidgets('FrameBoundaryOverlay and frameDebugPanel render telemetry and controls', (tester) async {
    final editor = EditorModel(catalogue);
    final negEdit = defaultEdit(catalogue, 'gold200')..['negative'] = newNegative('white', 2);
    final doc = PhotoDocument(
      path: 'scan011.nef',
      handle: 1,
      width: 800,
      height: 534,
      history: History(negEdit),
    );
    editor.documents.add(doc);
    editor.activeIndex = 0;
    editor.frameDebug.report = FrameBoundaryReport.fromJson(sampleJson);
    editor.setPanel(Panel.frameDebug);

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: PaletteScope(
          palette: Palette.darkPalette,
          child: Row(children: [
            SizedBox(width: 400, height: 267, child: FrameBoundaryOverlay(editor: editor)),
            SizedBox(
              width: 300,
              height: 600,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: frameDebugPanel(InspectorControls(editor)),
                ),
              ),
            ),
          ]),
        ),
      ),
    );

    expect(find.text('Picture gate'), findsOneWidget);
    expect(find.text('rebateStrip'), findsOneWidget);
    expect(find.text('Dark holder'), findsOneWidget);
    expect(find.text('Test Legacy Base'), findsOneWidget);
    expect(find.text('Set Crop Quad'), findsOneWidget);
  });
}
