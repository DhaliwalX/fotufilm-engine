import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fotufilm_flutter/app/commands.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/panel_controls.dart';
import 'package:fotufilm_flutter/model/phone_decks.dart';
import 'package:fotufilm_flutter/model/renderer.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/settings_dialog.dart';
import 'package:fotufilm_flutter/ui/workspace/toolbar.dart';

class _VogelOnlyEngine implements EngineConnection {
  final calls = <String>[];

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    calls.add(method);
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

/// Android: Vogel alone, behind the native host.
class _VogelOnlyNativeEngine extends _VogelOnlyEngine {
  _VogelOnlyNativeEngine({this.starts = true});
  final bool starts;

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    if (method == 'setRenderEngine' && !starts) throw StateError('no driver');
    final reply = await super.call(method, params, payload);
    return method == 'setRenderEngine'
        ? EngineReply(<String, dynamic>{'renderEngine': 'vogel', 'backendName': 'Vogel/Vulkan'}, null)
        : reply;
  }

  @override
  Map<String, dynamic> get capabilities => const {
        'renderEngines': [
          {'id': 'vogel', 'label': 'Vogel (Vulkan)'},
        ],
        'pipelineStages': false,
        'hdrExport': true,
        'imageExportTypes': ['image/png', 'image/jpeg'],
      };
  @override
  bool get opensPaths => true;
}

/// A Mac's engine: Halide and Vogel both there, `active` rendering.
class _BothEngines extends _VogelOnlyEngine {
  _BothEngines(this.active);
  final String active;

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    final reply = await super.call(method, params, payload);
    return method == 'prepare'
        ? EngineReply({...reply.json, 'renderEngine': active}, null)
        : reply;
  }

  @override
  Map<String, dynamic> get capabilities => {
        ...super.capabilities,
        'renderEngines': [
          {'id': 'halide', 'label': 'Halide'},
          {'id': 'vogel', 'label': 'Vogel'},
        ],
      };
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
  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
  });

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

    // The phone's Film deck hides the Halide Grain Model page and exposes the grain's layers.
    final decks = PhoneDecks(editor);
    final grainPages = decks.pages(PhoneDeck.film);
    expect(grainPages, isNot(contains(DeckPage.grainModel)));
    expect(grainPages, contains(DeckPage.grainAdjust));
  });

  test('a native host with Vogel alone starts it and keeps the tools the browser leaves out',
      () async {
    final editor = EditorModel(catalogue);
    final engine = _VogelOnlyNativeEngine();
    // An earlier version's choice of an engine this build no longer has.
    editor.settings.set('renderEngine', 'halide');
    await editor.adoptRenderEngine(engine);
    editor.engine = engine;
    await editor.loadStocks();

    expect(engine.calls.first, 'setRenderEngine');
    expect(editor.isVogelEngine, isTrue);
    expect(editor.error, isNull);
    expect(editor.isVogelOnly, isTrue);
    expect(editor.isBrowser, isFalse);
    expect(editor.supportsPipelineStages, isFalse);
    expect(editor.supportsPhotoQuality, isFalse);
    expect(editor.supportsPhotoHDR, isTrue);

    final stock = editor.stocks.first;
    final edit = {'stock': 'gold200', 'medium': 'screen', 'profile': <String, dynamic>{}};
    bool offers(String field) => editor.catalogue
        .profileFields([field], edit, stock, vogelOnly: true, halide: false)
        .isNotEmpty;
    expect(offers('grainModel'), isFalse);
    expect(offers('estimatedHalation'), isFalse);
    expect(offers('filmGrainSize'), isTrue);
  });

  test('a native host whose only engine cannot start says what the device lacks', () async {
    final editor = EditorModel(catalogue);
    await expectLater(
        editor.adoptRenderEngine(_VogelOnlyNativeEngine(starts: false)),
        throwsA(predicate((e) => '$e'.contains('Vulkan 1.1') && '$e'.contains('no driver'))));
  });

  Future<EditorModel> mac(String active) async {
    final editor = EditorModel(catalogue);
    editor.engine = _BothEngines(active);
    await editor.loadStocks();
    editor.documents.add(PhotoDocument(
      path: 'photo.jpg',
      handle: 1,
      width: 1200,
      height: 800,
      history: History(defaultEdit(catalogue, 'gold200')),
    ));
    editor.activeIndex = 0;
    expect(editor.isVogelEngine, active == 'vogel');
    expect(editor.isVogelOnly, isFalse);
    return editor;
  }

  EditorCommands commandsOf(EditorModel editor) => EditorCommands(
        editor,
        CommandActions(
          open: () {},
          export: () {},
          copySettings: () {},
          savePreset: () {},
          managePresets: () {},
          importLooks: () {},
        ),
      );

  for (final engine in ['vogel', 'halide']) {
    final halide = engine == 'halide';
    testWidgets('a Mac on $engine ${halide ? 'offers' : 'never mentions'} the grain model',
        (tester) async {
      final editor = await mac(engine);
      bool available(String id) => PanelControls(editor)
          .describe()
          .firstWhere((c) => c['id'] == id)['available'] as bool;
      expect(available('profile:grainModel'), halide);
      // Vogel's grain is the crystals, so their controls need no model chosen first.
      expect(available('profile:filmGrainSize'), !halide);

      final commands = commandsOf(editor);
      expect(commandNodes(commands.menus).any((n) => n.id.startsWith('grainModel:')), halide);
      expect(commands.state().isEnabled('grainModel:film'), halide);

      tester.view.physicalSize = const Size(1200, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      SettingsDialog.pane = SettingsPane.filmModel;
      addTearDown(() => SettingsDialog.pane = SettingsPane.general);
      await tester.pumpWidget(MaterialApp(
        home: PaletteScope(
          palette: Palette.light,
          child: Material(child: SettingsDialog(editor: editor, onClose: () {})),
        ),
      ));
      expect(find.text('Color Separation'), findsWidgets);
      expect(find.text('Grain Model'), halide ? findsOneWidget : findsNothing);
      expect(find.text('Grain'), halide ? findsOneWidget : findsNothing);
    });
  }

  test('the crystal grain controls reach the engine without a grain model chosen', () {
    final edit = defaultEdit(catalogue, 'gold200');
    (edit['profile'] as Map)['filmGrainSize'] = 2.0;
    expect(catalogue.profileRequestControls(edit, _stock())['filmGrainSize'], 2.0);
  });

  testWidgets('toolbar shows small engine activity loader on right side while working',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final editor = EditorModel(catalogue);
    final engine = _VogelOnlyEngine();
    editor.engine = engine;
    editor.renderer = Renderer(engine: engine, catalogue: catalogue, host: editor);
    await editor.loadStocks();
    final commands = EditorCommands(
      editor,
      CommandActions(
        open: () {},
        export: () {},
        copySettings: () {},
        savePreset: () {},
        managePresets: () {},
        importLooks: () {},
      ),
    );
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: PaletteScope(
          palette: Palette.light,
          child: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(width: 1200, child: EditorToolbar(commands: commands)),
          ),
        ),
      ),
    );

    // Idle: loader is unmounted so zero tickers run.
    expect(find.byKey(const ValueKey('engine-activity-loader')), findsNothing);

    // Working: loader appears on the right side of the top bar.
    editor.renderer!.working.value = true;
    await tester.pump();
    expect(find.byKey(const ValueKey('engine-activity-loader')), findsOneWidget);
    final pos = tester.getCenter(find.byKey(const ValueKey('engine-activity-loader')));
    expect(pos.dx, greaterThan(700));

    // Done: loader disappears immediately.
    editor.renderer!.working.value = false;
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.byKey(const ValueKey('engine-activity-loader')), findsNothing);
  });
}
