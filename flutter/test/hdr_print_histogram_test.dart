import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/export.dart';
import 'package:fotufilm_flutter/model/histogram.dart';
import 'package:fotufilm_flutter/model/phone_decks.dart';
import 'package:fotufilm_flutter/model/saved_edits.dart';
import 'package:fotufilm_flutter/ui/inspector/controls.dart';
import 'package:fotufilm_flutter/ui/inspector/inspector.dart';
import 'package:fotufilm_flutter/ui/inspector/print_panel.dart';
import 'package:fotufilm_flutter/ui/inspector/tone_curve_chart.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/histogram_panel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Catalogue catalogue;

  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
  });

  group('Print HDR model & catalogue', () {
    test('printHdr controls are available on all positive media and No Film, hidden on negative/cineonLog', () {
      final hdrControl = catalogue.profileControls.firstWhere((c) => c['field'] == 'printHdrEnabled');
      final fakeStock = <String, dynamic>{
        'id': 'gold200',
        'defaultMedium': 'endura-premier',
        'available': <String>[],
      };

      expect(
          Catalogue.profileControlAvailable(
              hdrControl, {'stock': 'gold200', 'medium': 'endura-premier'}, fakeStock),
          isTrue);
      expect(
          Catalogue.profileControlAvailable(
              hdrControl, {'stock': 'gold200', 'medium': 'screen'}, fakeStock),
          isTrue);
      expect(
          Catalogue.profileControlAvailable(
              hdrControl, {'stock': null, 'medium': null}, null),
          isTrue);
      expect(
          Catalogue.profileControlAvailable(
              hdrControl, {'stock': 'gold200', 'medium': 'negative'}, fakeStock),
          isFalse);
      expect(
          Catalogue.profileControlAvailable(
              hdrControl, {'stock': 'gold200', 'medium': 'cineon-log'}, fakeStock),
          isFalse);
    });

    test('newPhotoEdit respects startingHDR setting', () {
      final stocks = [
        {'id': 'gold200', 'filmMedium': 'endura-premier', 'reversal': false},
        {'id': 'velvia50', 'filmMedium': 'screen', 'reversal': true},
      ];

      final off = AppSettings.memory()..set('startingHDR', 'off');
      expect((newPhotoEdit(catalogue, off, 'gold200', stocks, headroom: 4.0)['profile'] as Map)['printHdrEnabled'],
          isNull);

      final smart = AppSettings.memory()..set('startingHDR', 'hdrSourcesAndSlides');
      expect((newPhotoEdit(catalogue, smart, 'gold200', stocks, headroom: 1.0)['profile'] as Map)['printHdrEnabled'],
          isNull);
      expect((newPhotoEdit(catalogue, smart, 'gold200', stocks, headroom: 3.5)['profile'] as Map)['printHdrEnabled'],
          isTrue);
      expect((newPhotoEdit(catalogue, smart, 'velvia50', stocks, headroom: 1.0)['profile'] as Map)['printHdrEnabled'],
          isTrue);

      final always = AppSettings.memory()..set('startingHDR', 'always');
      expect((newPhotoEdit(catalogue, always, 'gold200', stocks, headroom: 1.0)['profile'] as Map)['printHdrEnabled'],
          isTrue);
    });

    test('export filenames and HDR format sets cover all HDR still deliverables', () {
      expect(stillFilename('sunset.dng', {'stock': 'velvia50', 'medium': 'screen'}, exrType),
          'sunset-velvia50-screen.exr');
      expect(stillFilename('sunset.dng', {'stock': 'velvia50', 'medium': 'screen'}, 'image/avif'),
          'sunset-velvia50-screen.avif');
      expect(stillFilename('sunset.dng', {'stock': 'velvia50', 'medium': 'screen'}, 'image/jxl'),
          'sunset-velvia50-screen.jxl');
      expect(hdrStillTypes, containsAll([
        'image/heic',
        'image/jpeg',
        'image/png',
        'image/avif',
        'image/jxl',
        'image/x-exr',
        'image/tiff',
      ]));
    });
  });

  group('Lightroom-style 384-bin HDR histogram', () {
    test('parses packed GPU histogram binary payload and clipping channel colors', () {
      const total = 4 * 384 + 5 * 256;
      final buf = ByteData(total * 4);
      // Put a count in SDR bin 128 and HDR bin 300 (+1.375 EV) for red & luma.
      buf.setUint32(128 * 4, 42, Endian.little);
      buf.setUint32(300 * 4, 17, Endian.little);
      buf.setUint32((3 * 384 + 128) * 4, 50, Endian.little);
      buf.setUint32((3 * 384 + 300) * 4, 25, Endian.little);

      final hist = HistogramData.fromHostHdrHistogram({
        'count': 1000,
        'sdrBins': 256,
        'hdrBins': 128,
        'hdrMaxStops': 4.0,
        'hdrActive': true,
        'peakLinear': 6.0,
        'peakStops': 2.585,
        'targetHeadroomStops': 3.0,
        'displayHeadroomStops': 2.0,
        'hdrPixelCount': 120,
        'shadowClip': [0, 0, 12],
        'sdrClip': [50, 50, 50],
        'hdrTargetClip': [10, 10, 0],
        'displayClip': [40, 20, 10],
      }, buf.buffer.asUint8List());

      expect(hist, isNotNull);
      expect(hist!.hasHdrBins, isTrue);
      expect(hist.red.length, 384);
      expect(hist.sdrLuma.length, 256);
      expect(hist.red[128], 42);
      expect(hist.red[300], 17);
      expect(hist.luma[300], 25);
      expect(hist.peakStops, closeTo(2.585, 1e-3));
      expect(clippingIndicatorColor(hist.shadowClip, hist.count), const Color(0xFF42A5F5)); // Blue
      expect(clippingIndicatorColor(hist.hdrTargetClip, hist.count), const Color(0xFFFFD54F)); // Yellow
      expect(clippingIndicatorColor(hist.sdrClip, hist.count), const Color(0xFFFFFFFF)); // White
    });

    testWidgets('DockedHistogramCard & Print HDR section render cleanly and toggle view-only overlays', (tester) async {
      final editor = EditorModel(catalogue, settings: AppSettings.memory());
      editor.hdrActive = true;
      editor.displayHeadroomStops = 2.4;
      editor.targetHeadroomStops = 3.0;
      final doc = PhotoDocument(
        path: 'test.dng',
        handle: 1,
        width: 100,
        height: 80,
        headroom: 4.0,
        history: History({
          ...editor.blankEdit(null),
          'profile': {'printHdrEnabled': true, 'printHdrHeadroom': 3.0},
        }),
      );
      editor.documents.add(doc);
      editor.activeIndex = 0;

      // View-only inspection toggles inject hdrInspect without dirtying edit history.
      expect(editor.canUndo, isFalse);
      editor.setPreviewSDR(true);
      editor.setHdrZoneOverlay(true);
      expect(editor.canUndo, isFalse);
      final opts = editor.renderOptions(doc);
      expect((opts['hdrInspect'] as Map)['previewSDR'], isTrue);
      expect((opts['hdrInspect'] as Map)['hdrZoneOverlay'], isTrue);

      final decks = PhoneDecks(editor);
      expect(decks.pages(PhoneDeck.print), contains(DeckPage.printHdr));

      await tester.pumpWidget(
        MaterialApp(
          home: PaletteScope(
            palette: Palette.light,
            child: ListenableBuilder(
              listenable: editor,
              builder: (context, _) => SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    DockedHistogramCard(editor: editor),
                    ...printPanel(InspectorControls(editor)),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Histogram'), findsOneWidget);
      // Print HDR starts folded, under Output & Timing: turned on, it says so with its dot and
      // offers to be put back.
      expect(find.text('Print HDR'), findsOneWidget);
      expect(find.text('Preview SDR'), findsNothing);
      expect(find.byKey(const ValueKey('sectionChanged')), findsOneWidget);
      expect(find.text('Reset'), findsWidgets);
      await tester.tap(find.text('Print HDR'));
      await tester.pumpAndSettle();
      expect(find.text('+3 EV'), findsWidgets);
      expect(find.text('Preview SDR'), findsOneWidget);
      expect(find.text('HDR Zone Overlay'), findsOneWidget);
      expect(find.text('Extended Display P3 · HDR (+3.0 EV)'), findsOneWidget);
    });

    testWidgets('Tone curve graph is hidden by default in favor of docked histogram', (tester) async {
      final editor = EditorModel(catalogue, settings: AppSettings.memory());
      expect(editor.toneCurveShown, isFalse);
      expect(editor.histogramDocked, isTrue);

      await tester.pumpWidget(
        MaterialApp(
          home: PaletteScope(
            palette: Palette.light,
            child: ListenableBuilder(
              listenable: editor,
              builder: (context, _) => SizedBox(
                width: 320,
                height: 700,
                child: EditorInspector(editor: editor),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(DockedHistogramCard), findsOneWidget);
      expect(find.byType(ToneCurveChart), findsNothing);

      editor.toggleToneCurve();
      await tester.pump();
      expect(find.byType(ToneCurveChart), findsOneWidget);
    });

    testWidgets('Clamp Outer Frame to SDR toggle appears for scanned negatives and defaults off', (tester) async {
      final editor = EditorModel(catalogue, settings: AppSettings.memory());
      final doc = PhotoDocument(
        path: 'neg_scan.dng',
        handle: 2,
        width: 120,
        height: 80,
        headroom: 1.0,
        history: History({
          ...editor.blankEdit(null),
          'stock': 'gold200',
          'negative': {'reading': 2, 'border': [0.7, 0.35, 0.14]},
          'profile': {'printHdrEnabled': true, 'printHdrHeadroom': 3.0},
        }),
      );
      editor.documents.add(doc);
      editor.activeIndex = 0;

      expect(editor.negatives.clampOuterFrameHDR, isFalse);

      await tester.pumpWidget(
        MaterialApp(
          home: PaletteScope(
            palette: Palette.light,
            child: ListenableBuilder(
              listenable: editor,
              builder: (context, _) => SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: printPanel(InspectorControls(editor)),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Print HDR'));
      await tester.pumpAndSettle();

      expect(find.text('Clamp Outer Frame to SDR'), findsOneWidget);
      expect(find.byKey(const ValueKey('clampOuterFrameHDR')), findsOneWidget);

      editor.negatives.setClampOuterFrameHDR(true);
      await tester.pump();
      expect(editor.negatives.clampOuterFrameHDR, isTrue);
      expect((editor.edit['negative'] as Map)['clampOuterFrameHDR'], isTrue);

      editor.negatives.setClampOuterFrameHDR(false);
      await tester.pump();
      expect(editor.negatives.clampOuterFrameHDR, isFalse);
      expect((editor.edit['negative'] as Map)['clampOuterFrameHDR'], isNull);
    });
  });
}
