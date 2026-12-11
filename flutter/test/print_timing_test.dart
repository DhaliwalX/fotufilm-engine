import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/phone_decks.dart' show printAdjustFields, printExposureFields;
import 'package:fotufilm_flutter/ui/inspector/controls.dart';
import 'package:fotufilm_flutter/ui/inspector/print_panel.dart';
import 'package:fotufilm_flutter/ui/kit/kit.dart';

class _FakeEngine implements EngineConnection {
  _FakeEngine(this.handler);
  final EngineReply Function(String method, Map<String, dynamic> params) handler;
  final calls = <(String, Map<String, dynamic>)>[];

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    calls.add((method, params));
    return handler(method, params);
  }

  @override
  Future<EngineReply> callWithProgress(String method, Map<String, dynamic> params,
          void Function(Map<String, dynamic> progress) onProgress) =>
      call(method, params);

  @override
  Future<EngineReply> callInBackground(String method, Map<String, dynamic> params,
          [void Function(Map<String, dynamic> progress)? onProgress]) =>
      call(method, params);

  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) => call(method, params);

  @override
  void cancel() {}
  @override
  void cancelBackground() {}
  @override
  bool get exportsInBackground => false;
  @override
  Map<String, dynamic> get capabilities => const {};
  @override
  int? get address => null;
  @override
  bool get picturesAreDisplayP3 => true;
  @override
  bool get opensPaths => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async => catalogue = await Catalogue.load());

  Future<EditorModel> makeEditor(
    List<Json> stocks, {
    required String stockID,
    String? medium,
    EngineReply Function(String, Map<String, dynamic>)? handler,
  }) async {
    final editor = EditorModel(catalogue);
    editor.engine = _FakeEngine((method, params) {
      if (method == 'prepare') {
        return EngineReply({
          'stocks': [for (final s in stocks) s['id']],
          'catalogue': stocks,
        }, null);
      }
      return (handler ?? (_, _) => EngineReply(const <String, dynamic>{}, null))(method, params);
    });
    await editor.loadStocks();
    final edit = defaultEdit(catalogue, stockID);
    if (medium != null) edit['medium'] = medium;
    editor.documents.add(PhotoDocument(
      path: 'test.png',
      handle: 7,
      width: 100,
      height: 100,
      history: History(edit),
    ));
    editor.activeIndex = 0;
    return editor;
  }

  final colourStock = <String, Object?>{
    'id': 'portra400',
    'name': 'Portra 400',
    'monochrome': false,
    'defaultMedium': 'screen',
    'available': ['printExposure', 'screenExposure', 'screenCyan', 'screenMagenta', 'screenYellow'],
    'profile': {
      'media': {
        'screen': {'screenConversion': true, 'screenCMY': true},
        'ektacolor-edge': {'enlarger': true},
        'vision-2383': {'printerLights': true},
        'negative': {'negative': true},
      },
    },
  };

  final monoStock = <String, Object?>{
    'id': 'trix400',
    'name': 'Tri-X 400',
    'monochrome': true,
    'defaultMedium': 'screen',
    'available': ['screenExposure'],
    'profile': {
      'media': {
        'screen': {'screenConversion': true, 'screenCMY': false},
        'ektacolor-edge': {'enlarger': true},
      },
    },
  };

  test('availability follows film and medium capabilities across all print media', () async {
    final screen = await makeEditor([colourStock], stockID: 'portra400', medium: 'screen');
    expect(screen.printTiming.canAutoExpose, isTrue);
    expect(screen.printTiming.canPickBalance, isTrue);

    final paper = await makeEditor([colourStock], stockID: 'portra400', medium: 'ektacolor-edge');
    expect(paper.printTiming.canAutoExpose, isTrue);
    expect(paper.printTiming.canPickBalance, isTrue);

    final cinema = await makeEditor([colourStock], stockID: 'portra400', medium: 'vision-2383');
    expect(cinema.printTiming.canAutoExpose, isTrue);
    expect(cinema.printTiming.canPickBalance, isTrue);

    final neg = await makeEditor([colourStock], stockID: 'portra400', medium: 'negative');
    expect(neg.printTiming.canAutoExpose, isFalse);
    expect(neg.printTiming.canPickBalance, isFalse);

    final mono = await makeEditor([monoStock], stockID: 'trix400', medium: 'screen');
    expect(mono.printTiming.canAutoExpose, isTrue);
    expect(mono.printTiming.canPickBalance, isFalse);

    final monoPaper = await makeEditor([monoStock], stockID: 'trix400', medium: 'ektacolor-edge');
    expect(monoPaper.printTiming.canAutoExpose, isTrue);
    expect(monoPaper.printTiming.canPickBalance, isFalse);
  });

  test('autoExpose patches print profile without touching film exposure EV', () async {
    final editor = await makeEditor(
      [colourStock],
      stockID: 'portra400',
      medium: 'screen',
      handler: (method, _) {
        expect(method, 'autoPrintExposure');
        return EngineReply(
            const <String, dynamic>{'profile': <String, dynamic>{'printExposure': 1.75}, 'limited': false},
            null);
      },
    );
    editor.setParam('ev', -2.0);
    await editor.printTiming.autoExpose();
    expect((editor.edit['params'] as Map)['ev'], -2.0);
    expect((editor.edit['profile'] as Map)['printExposure'], 1.75);
    expect((editor.edit['profile'] as Map).containsKey('screenExposure'), isFalse);
  });

  test('Print Exposure is offered wherever a print is timed', () {
    const control = <String, Object?>{'field': 'printExposure', 'section': 'printPaper'};
    bool offered(String medium) => Catalogue.profileControlAvailable(
        control, <String, Object?>{'stock': 'portra400', 'medium': medium}, colourStock);
    expect(offered('screen'), isTrue);
    expect(offered('ektacolor-edge'), isTrue);
    expect(offered('vision-2383'), isTrue);
    expect(offered('negative'), isFalse);
    // A film that does not carry the control does not offer it.
    expect(
        Catalogue.profileControlAvailable(
            control, <String, Object?>{'stock': 'trix400', 'medium': 'screen'}, monoStock),
        isFalse);
  });

  test('sampleBalance applies green-anchored CMY and exits picking mode', () async {
    final editor = await makeEditor(
      [colourStock],
      stockID: 'portra400',
      medium: 'screen',
      handler: (method, params) {
        expect(method, 'balancePrintNeutral');
        expect(params['point'], [0.4, 0.6]);
        return EngineReply(
          const <String, dynamic>{
            'profile': <String, dynamic>{'screenCyan': -0.22, 'screenMagenta': 0.0, 'screenYellow': 0.35},
            'limited': false,
          },
          null,
        );
      },
    );
    editor.printTiming.togglePicking();
    expect(editor.printTiming.pickingBalance, isTrue);
    await editor.printTiming.sampleBalance(const Offset(0.4, 0.6));
    expect(editor.printTiming.pickingBalance, isFalse);
    final profile = editor.edit['profile'] as Map;
    expect(profile['screenCyan'], -0.22);
    expect(profile['screenMagenta'], 0.0);
    expect(profile['screenYellow'], 0.35);
  });

  test('sampleBalance keeps picking armed on error and reports limited status', () async {
    var shouldFail = true;
    final editor = await makeEditor(
      [colourStock],
      stockID: 'portra400',
      medium: 'screen',
      handler: (method, _) {
        if (shouldFail) throw Exception('Pick a neutral grey that is not clipped.');
        return EngineReply(
          const <String, dynamic>{
            'profile': <String, dynamic>{'screenCyan': -1.0, 'screenMagenta': 0.0, 'screenYellow': 1.0},
            'limited': true,
          },
          null,
        );
      },
    );
    editor.printTiming.togglePicking();
    await editor.printTiming.sampleBalance(const Offset(0.5, 0.5));
    expect(editor.printTiming.pickingBalance, isTrue,
        reason: 'Eyedropper stays armed after a clipped-sample error');
    expect(editor.error, contains('clipped'));

    shouldFail = false;
    await editor.printTiming.sampleBalance(const Offset(0.4, 0.4));
    expect(editor.printTiming.pickingBalance, isFalse);
    expect(editor.printTiming.status, contains('range limit'));
  });

  test('meter region selection is gated on Vogel engine, updates edit, clamps bounds, and clears',
      () async {
    final editor = await makeEditor(
      [colourStock],
      stockID: 'portra400',
      medium: 'screen',
      handler: (method, params) {
        if (method == 'setRenderEngine') {
          return EngineReply({'renderEngine': params['engine']}, null);
        }
        return EngineReply(const <String, dynamic>{}, null);
      },
    );

    // Strictly hidden/disabled when active engine is Halide.
    expect(editor.isVogelEngine, isFalse);
    expect(editor.printTiming.canSelectMeterRegion, isFalse);
    editor.printTiming.toggleMeterRegion();
    expect(editor.printTiming.selectingMeterRegion, isFalse);

    // Switching to Vogel unlocks Meter Region selection.
    await editor.setRenderEngine('vogel');
    expect(editor.isVogelEngine, isTrue);
    expect(editor.printTiming.canSelectMeterRegion, isTrue);
    expect(editor.printTiming.meterRegion, isNull);

    editor.printTiming.toggleMeterRegion();
    expect(editor.printTiming.selectingMeterRegion, isTrue);

    editor.printTiming.setMeterRegion(const Rect.fromLTWH(0.25, 0.30, 0.40, 0.35), grouped: true);
    editor.printTiming.endMeterRegionEdit();
    expect(editor.edit['meterRegion'], [0.25, 0.3, 0.4, 0.35]);
    expect(editor.printTiming.meterRegionSummary, contains('14%'));

    // Switching back to Halide immediately closes the active overlay and hides the control.
    await editor.setRenderEngine('halide');
    expect(editor.isVogelEngine, isFalse);
    expect(editor.printTiming.selectingMeterRegion, isFalse);
    expect(editor.printTiming.canSelectMeterRegion, isFalse);

    await editor.setRenderEngine('vogel');
    editor.printTiming.clearMeterRegion();
    expect(editor.edit['meterRegion'], isNull);
    expect(editor.printTiming.meterRegion, isNull);
  });

  test('print, scan and paper exposure lead top-level print controls and paper exposure auto-enables printer',
      () async {
    expect(printExposureFields, ['printExposure', 'screenExposure', 'printerExposure']);
    expect(printAdjustFields.take(3).toList(), ['printExposure', 'screenExposure', 'printerExposure']);

    final richStock = <String, Object?>{
      'id': 'portra400',
      'name': 'Portra 400',
      'monochrome': false,
      'defaultMedium': 'screen',
      'available': [
        'printLight',
        'printSurface',
        'printCorrection',
        'screenGrade',
        'screenExposure',
        'screenCyan',
        'screenMagenta',
        'screenYellow',
        'enlarger',
        'printerEnabled',
        'printerLamp',
        'printerExposure',
        'printerMagenta',
        'printerYellow',
        'printerPreflash',
      ],
      'profile': {
        'media': {
          'screen': {'screenConversion': true, 'screenCMY': true, 'screenGrade': true},
          'ektacolor-edge': {
            'enlarger': true,
            'surface': true,
            'correction': true,
            'viewingLights': [
              {'id': 'd50', 'name': 'D50'},
              {'id': 'd65', 'name': 'D65'},
            ],
          },
        },
      },
    };

    // Digital Reference: Scan Exposure is the first adjustment row above Grade & CMY.
    final screenEditor = await makeEditor([richStock], stockID: 'portra400', medium: 'screen');
    final screenWidgets = printAdjustControls(InspectorControls(screenEditor));
    final firstScreenRow = screenWidgets.whereType<AdjustmentRow>().first;
    expect(firstScreenRow.key, const ValueKey('screenExposure'));

    // Optical paper: Paper Exposure is the first adjustment row, enabled even with printer off,
    // and omitted from the folded Lamp section.
    final paperEditor =
        await makeEditor([richStock], stockID: 'portra400', medium: 'ektacolor-edge');
    final paperControls = InspectorControls(paperEditor);
    final paperWidgets = printAdjustControls(paperControls);
    final firstPaperRow = paperWidgets.whereType<AdjustmentRow>().first;
    expect(firstPaperRow.key, const ValueKey('printerExposure'));
    expect(firstPaperRow.enabled, isTrue);

    final lamp = lampSection(paperControls)!;
    expect(lamp.children.any((w) => w.key == const ValueKey('printerExposure')), isFalse);

    // Moving Paper Exposure enables Simulated Printer automatically.
    paperEditor.setProfile('printerExposure', -0.5);
    final profile = paperEditor.edit['profile'] as Map;
    expect(profile['printerExposure'], -0.5);
    expect(profile['printerEnabled'], isTrue);
  });
}
