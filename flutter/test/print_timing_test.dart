import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/phone_decks.dart'
    show
        legacyColourFields,
        legacyExposureFields,
        legacyViewingFields,
        printAdjustFields,
        printExposureFields;
import 'package:fotufilm_flutter/ui/inspector/controls.dart';
import 'package:fotufilm_flutter/ui/inspector/print_panel.dart';
import 'package:fotufilm_flutter/ui/inspector/scan_controls.dart';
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

  test('sampleBalance applies green-anchored Print Colour and exits picking mode', () async {
    final editor = await makeEditor(
      [colourStock],
      stockID: 'portra400',
      medium: 'screen',
      handler: (method, params) {
        expect(method, 'balancePrintNeutral');
        expect(params['point'], [0.4, 0.6]);
        return EngineReply(
          const <String, dynamic>{
            'profile': <String, dynamic>{'printCyan': -7.0, 'printMagenta': 0.0, 'printYellow': 11.0},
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
    expect(profile['printCyan'], -7.0);
    expect(profile['printMagenta'], 0.0);
    expect(profile['printYellow'], 11.0);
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
            'profile': <String, dynamic>{'printCyan': -30.0, 'printMagenta': 0.0, 'printYellow': 30.0},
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

  test('print tools read as a photographer\'s: Metering, Auto on Print Exposure, Balance on Grey',
      () async {
    final editor = await makeEditor(
      [colourStock],
      stockID: 'portra400',
      medium: 'screen',
      handler: (method, params) => switch (method) {
        'setRenderEngine' => EngineReply({'renderEngine': params['engine']}, null),
        'autoPrintExposure' => EngineReply(
            const <String, dynamic>{'profile': <String, dynamic>{'printExposure': 0.5}}, null),
        _ => EngineReply(const <String, dynamic>{}, null),
      },
    );
    await editor.setRenderEngine('vogel');

    // Every widget a panel's rows are built from, the rows' own children included.
    Iterable<Widget> flat(Iterable<Widget> widgets) sync* {
      for (final w in widgets) {
        yield w;
        yield* flat(switch (w) {
          Flex(:final children) => children,
          Padding(:final child?) || Align(:final child?) || Expanded(:final child) => [child],
          _ => const <Widget>[],
        });
      }
    }

    List<Widget> controls() => flat(printAdjustControls(InspectorControls(editor))).toList();

    // No pill buttons: the actions sit with what they act on.
    expect(controls().whereType<PillButton>(), isEmpty);

    // Auto is on Print Exposure's own line, and sets it.
    final exposure = controls()
        .whereType<AdjustmentRow>()
        .singleWhere((w) => w.key == const ValueKey('printExposure'));
    final auto = exposure.accessory! as InlineButton;
    expect(auto.label, 'Auto');
    auto.onPressed!();
    await pumpEventQueue();
    expect((editor.edit['profile'] as Map)['printExposure'], 0.5);

    // Metering reads like a camera's: Whole Frame, or a Subject Area drawn on the photo.
    SegmentedControl<bool> metering() => controls().whereType<SegmentedControl<bool>>().single;
    expect(metering().selected, isFalse);
    metering().onChanged(true);
    expect(editor.printTiming.selectingMeterRegion, isTrue);
    expect(metering().selected, isTrue);
    expect(controls().whereType<ScanButton>().map((b) => b.label), contains('Done'));
    editor.printTiming.setMeterRegion(const Rect.fromLTWH(0.2, 0.2, 0.5, 0.4));
    editor.printTiming.finishMeterRegion();
    expect(controls().whereType<ScanButton>().map((b) => b.label), contains('Adjust'));
    expect(editor.printTiming.meterRegionSummary, 'Metering 20% of the frame');
    metering().onChanged(false);
    expect(editor.edit['meterRegion'], isNull);
    expect(metering().selected, isFalse);

    // The eyedropper is a toggle: on while picking a grey on the photo.
    ScanButton balance() =>
        controls().whereType<ScanButton>().singleWhere((b) => b.label == 'Balance on Grey');
    expect(balance().icon, 'eyedropper');
    expect(balance().selected, isFalse);
    balance().onPressed!();
    expect(editor.printTiming.pickingBalance, isTrue);
    expect(balance().selected, isTrue);
    expect(editor.printTiming.status, 'Click something that should print grey or white');
  });

  test('every print medium shows the same exposure and colour controls, in the same order',
      () async {
    final stock = <String, Object?>{
      'id': 'portra400',
      'name': 'Portra 400',
      'monochrome': false,
      'defaultMedium': 'screen',
      'available': [
        'printExposure', 'printCyan', 'printMagenta', 'printYellow', 'screenExposure',
        'screenCyan', 'screenMagenta', 'screenYellow', 'printerRed', 'printerGreen',
        'printerBlue', 'screenGrade', 'labScanLook', 'printCorrection', 'highlightDetail',
        'shadowDetail', 'printLight', 'printSurface', 'enlarger', 'printerEnabled',
        'printerMagenta', 'printerYellow',
      ],
      'profile': {
        'media': {
          'screen': {
            'screenConversion': true, 'screenCMY': true, 'screenGrade': true,
            'printColour': true, 'printDetail': true,
          },
          'lab-scan': {
            'screenConversion': true, 'screenCMY': true, 'labScan': true, 'printColour': true,
            'printDetail': true,
          },
          'ektacolor-edge': {
            'enlarger': true, 'surface': true, 'correction': true, 'printColour': true,
            'printDetail': true,
            'viewingLights': [
              {'id': 'd50', 'name': 'D50'},
              {'id': 'd65', 'name': 'D65'},
            ],
          },
          'vision-2383': {'printerLights': true, 'printColour': true, 'printDetail': true},
        },
      },
    };
    // Every control row the panel lays out, sliders and pickers alike, by its field.
    List<String> rowsOf(EditorModel editor) => [
          for (final w in printAdjustControls(InspectorControls(editor)))
            if (w.key case ValueKey<String>(:final value)) value,
        ];
    for (final medium in ['screen', 'lab-scan', 'ektacolor-edge', 'vision-2383']) {
      final editor = await makeEditor([stock], stockID: 'portra400', medium: medium);
      final rows = rowsOf(editor);
      expect(rows.take(4), ['printExposure', 'printCyan', 'printMagenta', 'printYellow'],
          reason: medium);
      for (final legacy in [...legacyExposureFields, ...legacyColourFields, ...legacyViewingFields]) {
        expect(rows, isNot(contains(legacy)), reason: '$medium: $legacy is shown only when set');
      }
      // Contrast, then tone at the ends, then viewing, wherever the medium has them.
      final order = [
        'screenGrade', 'labScanLook', 'printCorrection', 'highlightDetail', 'shadowDetail',
        'printSurface',
      ].where(rows.contains).toList();
      expect(rows.skip(4).toList(), order, reason: medium);
      if (medium == 'ektacolor-edge') expect(order.last, 'printSurface');
    }

    // An older edit's release printer lights stay in view below Print Colour until they rest.
    final release = await makeEditor([stock], stockID: 'portra400', medium: 'vision-2383');
    release.setProfile('printerRed', 28);
    release.endEdit();
    final rows = rowsOf(release);
    expect(rows.indexOf('printerRed'), rows.indexOf('printYellow') + 1);

    // An older edit's viewing lamp stays in view at the end until it is back at the reference.
    final paper = await makeEditor([stock], stockID: 'portra400', medium: 'ektacolor-edge');
    paper.setProfile('printLight', 'd65');
    paper.endEdit();
    expect(rowsOf(paper).last, 'printLight');
  });

  test('Print Exposure is the one top-level exposure; Paper Exposure lives with the lamp', () async {
    expect(printExposureFields, ['printExposure']);
    expect(legacyExposureFields, ['screenExposure']);
    expect(printAdjustFields.take(2).toList(), ['printExposure', 'screenExposure']);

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
        'printExposure',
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

    // Digital Reference: Print Exposure is the only exposure row; Scan Exposure appears only on
    // an edit that sets it, and goes again once it is back at nothing.
    final screenEditor = await makeEditor([richStock], stockID: 'portra400', medium: 'screen');
    List<Key?> screenRows() => printAdjustControls(InspectorControls(screenEditor))
        .whereType<AdjustmentRow>()
        .map((w) => w.key)
        .toList();
    expect(screenRows().first, const ValueKey('printExposure'));
    expect(screenRows(), isNot(contains(const ValueKey('screenExposure'))));
    screenEditor.setProfile('screenExposure', 0.5);
    screenEditor.endEdit();
    expect(screenRows().take(2), [const ValueKey('printExposure'), const ValueKey('screenExposure')]);
    // Dragged back to nothing, it stays under the finger, and is gone once let go.
    screenEditor.setProfile('screenExposure', 0);
    expect(screenRows(), contains(const ValueKey('screenExposure')));
    screenEditor.endEdit();
    expect(screenRows(), isNot(contains(const ValueKey('screenExposure'))));

    // Optical paper: Print Exposure is the first adjustment row; Paper Exposure, the lamp's light,
    // is in the Lamp section and enabled even with the printer off.
    final paperEditor =
        await makeEditor([richStock], stockID: 'portra400', medium: 'ektacolor-edge');
    final paperControls = InspectorControls(paperEditor);
    final paperRows = printAdjustControls(paperControls).whereType<AdjustmentRow>();
    expect(paperRows.first.key, const ValueKey('printExposure'));
    expect(paperRows.any((w) => w.key == const ValueKey('printerExposure')), isFalse);

    final lamp = lampSection(paperControls)!;
    final paperExposure = lamp.children
        .whereType<AdjustmentRow>()
        .singleWhere((w) => w.key == const ValueKey('printerExposure'));
    expect(paperExposure.enabled, isTrue);

    // Moving Paper Exposure enables Simulated Printer automatically.
    paperEditor.setProfile('printerExposure', -0.5);
    final profile = paperEditor.edit['profile'] as Map;
    expect(profile['printerExposure'], -0.5);
    expect(profile['printerEnabled'], isTrue);
  });

  test('Screen Conversion shows every choice at once, each as its curve', () async {
    final stock = {
      ...colourStock,
      'media': [
        {'id': 'screen', 'name': 'Digital Reference', 'screenConversions': true},
      ],
    };
    final editor = await makeEditor([stock], stockID: 'portra400', medium: 'screen');
    final tiles = printOutputControls(InspectorControls(editor))
        .whereType<Column>()
        .expand((column) => column.children)
        .whereType<TileSelector<String>>()
        .single;
    final choices = (catalogue.screenConversion['choices'] as List).cast<Json>();
    expect(tiles.items.map((t) => t.$1), [for (final c in choices) c['id']]);
    expect(tiles.items.map((t) => t.$3), [for (final c in choices) 'fotu.conversion.${c['id']}']);
    expect(tiles.selected, 'auto-levels');
    for (final c in choices) {
      expect(File('assets/generated/glyphs/fotu.conversion.${c['id']}.svg').existsSync(), isTrue,
          reason: 'no glyph drawn for ${c['id']}');
    }
  });
}
