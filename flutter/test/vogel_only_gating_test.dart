import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/panel_controls.dart';
import 'package:fotufilm_flutter/model/phone_decks.dart';

class _VogelOnlyEngine implements EngineConnection {
  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    if (method == 'prepare') {
      return EngineReply(<String, dynamic>{
        'renderEngine': 'vogel',
        'backendName': 'Vogel/WebGPU',
        'stocks': ['gold200'],
        'catalogue': [_stock()],
      }, null);
    }
    return EngineReply(<String, dynamic>{}, null);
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
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) =>
      call(method, params);

  @override
  void cancel() {}
  @override
  void cancelBackground() {}
  @override
  bool get exportsInBackground => false;
  @override
  Map<String, dynamic> get capabilities => const {
        'renderEngines': [
          {'id': 'vogel', 'label': 'Vogel (WebGPU)'},
        ],
        'pipelineStages': false,
        'imageExportTypes': ['image/png', 'image/tiff', 'image/jpeg', 'image/webp'],
      };
  @override
  int? get address => null;
  @override
  bool get picturesAreDisplayP3 => true;
  @override
  bool get opensPaths => false;
}

Json _stock() => {
      'id': 'gold200',
      'name': 'Gold 200',
      'filmMedium': 'paper',
      'defaultMedium': 'screen',
      'available': [
        'halation',
        'halationReturn',
        'estimatedHalation',
        'grainModel',
        'grainMottle',
        'filmGrainSize',
        'filmColourGrain',
        'filmRedLayer',
        'filmGreenLayer',
        'filmBlueLayer',
        'filmScanSoftness',
        'labScanDodging',
        'labScanLook',
        'push',
      ],
      'media': [
        {'id': 'screen', 'name': 'Digital Reference', 'screenConversions': true},
        {'id': 'lab-scan', 'name': 'Lab Scan', 'labScan': true},
      ],
      'profile': {
        'available': [
          'halation',
          'halationReturn',
          'estimatedHalation',
          'grainModel',
          'grainMottle',
          'filmGrainSize',
          'filmColourGrain',
          'filmRedLayer',
          'filmGreenLayer',
          'filmBlueLayer',
          'filmScanSoftness',
          'labScanDodging',
          'labScanLook',
          'push',
        ],
        'media': {
          'screen': {'screenConversion': true},
          'lab-scan': {'labScan': true},
        },
      },
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async => catalogue = await Catalogue.load());

  test('Vogel-only web host gates Halide-only controls and exposes physical crystal grain', () async {
    final editor = EditorModel(catalogue);
    editor.engine = _VogelOnlyEngine();
    await editor.loadStocks();
    final doc = PhotoDocument(
      path: 'photo.jpg',
      handle: 1,
      width: 1200,
      height: 800,
      history: History(defaultEdit(catalogue, 'gold200')..['medium'] = 'lab-scan'),
    );
    editor.documents.add(doc);
    editor.activeIndex = 0;

    expect(editor.isVogelEngine, isTrue);
    expect(editor.isVogelOnly, isTrue);
    expect(editor.canCompareEngines, isFalse);
    expect(editor.supportsPipelineStages, isFalse);
    expect(editor.supportsPhotoHDR, isFalse);
    expect(editor.supportsPhotoQuality, isFalse);

    // Pipeline stage inspector is blocked on Slang/Vogel-only hosts.
    editor.setPanel(Panel.pipeline);
    expect(editor.panel, isNot(Panel.pipeline));

    final controls = PanelControls(editor).describe();
    bool available(String id) =>
        controls.firstWhere((c) => c['id'] == id)['available'] as bool;

    // Halide-only controls are gated off.
    expect(available('halationModel'), isFalse);
    expect(available('localTone'), isFalse);
    expect(available('profile:estimatedHalation'), isFalse);
    expect(available('profile:grainModel'), isFalse);
    expect(available('profile:labScanDodging'), isFalse);

    // Slang/Vogel controls stay available — including crystal grain without a grainModel toggle.
    expect(available('profile:halation'), isTrue);
    expect(available('profile:filmGrainSize'), isTrue);
    expect(available('profile:filmColourGrain'), isTrue);
    expect(available('profile:filmScanSoftness'), isTrue);
    expect(available('profile:labScanLook'), isTrue);

    // Phone/compact grain deck hides the Halide Grain Model page and exposes Grain Adjust directly.
    final decks = PhoneDecks(editor);
    final grainPages = decks.pages(PhoneDeck.grain);
    expect(grainPages, isNot(contains(DeckPage.grainModel)));
    expect(grainPages, contains(DeckPage.grainAdjust));
  });
}
