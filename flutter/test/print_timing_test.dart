import 'dart:typed_data';
import 'dart:ui' show Offset;

import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';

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

  EditorModel makeEditor(
    List<Json> stocks, {
    required String stockID,
    String? medium,
    EngineReply Function(String, Map<String, dynamic>)? handler,
  }) {
    final editor = EditorModel(catalogue);
    editor.stocks = stocks;
    editor.engine = _FakeEngine(handler ?? (_, _) => EngineReply(const <String, dynamic>{}, null));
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
    'available': ['screenExposure', 'screenCyan', 'screenMagenta', 'screenYellow'],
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

  test('availability follows film and medium capabilities across all print media', () {
    final screen = makeEditor([colourStock], stockID: 'portra400', medium: 'screen');
    expect(screen.printTiming.canAutoExpose, isTrue);
    expect(screen.printTiming.canPickBalance, isTrue);

    final paper = makeEditor([colourStock], stockID: 'portra400', medium: 'ektacolor-edge');
    expect(paper.printTiming.canAutoExpose, isTrue);
    expect(paper.printTiming.canPickBalance, isTrue);

    final cinema = makeEditor([colourStock], stockID: 'portra400', medium: 'vision-2383');
    expect(cinema.printTiming.canAutoExpose, isTrue);
    expect(cinema.printTiming.canPickBalance, isTrue);

    final neg = makeEditor([colourStock], stockID: 'portra400', medium: 'negative');
    expect(neg.printTiming.canAutoExpose, isFalse);
    expect(neg.printTiming.canPickBalance, isFalse);

    final mono = makeEditor([monoStock], stockID: 'trix400', medium: 'screen');
    expect(mono.printTiming.canAutoExpose, isTrue);
    expect(mono.printTiming.canPickBalance, isFalse);

    final monoPaper = makeEditor([monoStock], stockID: 'trix400', medium: 'ektacolor-edge');
    expect(monoPaper.printTiming.canAutoExpose, isTrue);
    expect(monoPaper.printTiming.canPickBalance, isFalse);
  });

  test('autoExpose patches print profile without touching film exposure EV', () async {
    final editor = makeEditor(
      [colourStock],
      stockID: 'portra400',
      medium: 'screen',
      handler: (method, _) {
        expect(method, 'autoPrintExposure');
        return EngineReply(
            const <String, dynamic>{'profile': <String, dynamic>{'screenExposure': 1.75}, 'limited': false},
            null);
      },
    );
    editor.setParam('ev', -2.0);
    await editor.printTiming.autoExpose();
    expect((editor.edit['params'] as Map)['ev'], -2.0);
    expect((editor.edit['profile'] as Map)['screenExposure'], 1.75);
  });

  test('sampleBalance applies green-anchored CMY and exits picking mode', () async {
    final editor = makeEditor(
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
}
