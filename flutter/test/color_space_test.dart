import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/ui/inspector/controls.dart';
import 'package:fotufilm_flutter/ui/inspector/print_panel.dart';
import 'package:fotufilm_flutter/ui/kit/kit.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/export_dialog.dart';

const _spaces = [
  {'id': 'display-p3', 'label': 'Display P3', 'needs16Bits': false},
  {'id': 'srgb', 'label': 'sRGB', 'needs16Bits': false},
  {'id': 'adobe-rgb', 'label': 'Adobe RGB', 'needs16Bits': false},
  {'id': 'prophoto-rgb', 'label': 'ProPhoto RGB', 'needs16Bits': true},
];

class _Engine implements EngineConnection {
  _Engine(this.capabilities);

  @override
  final Map<String, dynamic> capabilities;
  final background = <(String, Map<String, dynamic>)>[];

  @override
  Future<EngineReply> call(String method,
          [Map<String, dynamic> params = const {}, Uint8List? payload]) async =>
      EngineReply(<String, dynamic>{}, null);
  @override
  Future<EngineReply> callWithProgress(String method, Map<String, dynamic> params,
          void Function(Map<String, dynamic> progress) onProgress) =>
      call(method, params);
  @override
  Future<EngineReply> callInBackground(String method, Map<String, dynamic> params,
      [void Function(Map<String, dynamic> progress)? onProgress]) async {
    background.add((method, params));
    return EngineReply(<String, dynamic>{'path': params['path']}, null);
  }

  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) => call(method, params);
  @override
  void cancel() {}
  @override
  void cancelBackground() {}
  @override
  bool get exportsInBackground => true;
  @override
  int? get address => null;
  @override
  bool get picturesAreDisplayP3 => true;
  @override
  bool get opensPaths => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late EditorModel editor;
  late _Engine engine;

  void connect(Map<String, dynamic> capabilities) {
    engine = _Engine(capabilities);
    editor.engine = engine;
  }

  setUp(() async {
    await IconLibrary.load();
    editor = EditorModel(await Catalogue.load());
    connect(const {'exportColorSpaces': _spaces, 'batchExport': true});
    editor.documents.add(PhotoDocument(
      path: '/roll/a.png',
      handle: 1,
      width: 600,
      height: 400,
      history: History(defaultEdit(editor.catalogue)),
    ));
    editor.activeIndex = 0;
  });

  Future<void> show(WidgetTester tester, Widget Function() child) async {
    await tester.binding.setSurfaceSize(const Size(900, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      key: UniqueKey(),
      home: PaletteScope(
        palette: Palette.light,
        child: ListenableBuilder(listenable: editor, builder: (_, _) => Center(child: child())),
      ),
    ));
    await tester.pump();
  }

  test('Display P3 is the first choice, and a file is offered what it can hold', () {
    final x = editor.exporter;
    expect(x.colorSpace, 'display-p3');
    expect(x.colorSpacesFor('image/jpeg').map((s) => s.id), ['display-p3', 'srgb', 'adobe-rgb']);
    expect(x.colorSpacesFor('image/tiff').length, 4);
    x.colorSpace = 'prophoto-rgb';
    expect(x.colorSpaceFor('image/tiff'), 'prophoto-rgb');
    expect(x.colorSpaceFor('image/png'), 'prophoto-rgb');
    expect(x.colorSpaceFor('image/jpeg'), 'display-p3');
    expect(x.colorSpaceLabel('image/jpeg'), 'Display P3');
  });

  test('the engine is asked for the chosen space', () async {
    final x = editor.exporter;
    x.colorSpace = 'prophoto-rgb';
    x.type = 'image/tiff';
    await x.exportPhoto(path: '/out/a.tiff');
    expect(engine.background.last.$2['colorSpace'], 'prophoto-rgb');
    x.type = 'image/jpeg';
    await x.exportPhoto(path: '/out/a.jpg');
    expect(engine.background.last.$2['colorSpace'], 'display-p3');
    x.colorSpace = 'srgb';
    await x.exportPhoto(path: '/out/b.jpg');
    expect(engine.background.last.$2['colorSpace'], 'srgb');
  });

  testWidgets('the Print panel and the export dialog share one choice', (tester) async {
    editor.exporter.type = 'image/jpeg';
    await show(tester, () => SizedBox(width: 320, child: printColorSpace(InspectorControls(editor))));
    final picker = tester.widget<PickerField<String>>(find.byKey(const ValueKey('colorSpace')));
    expect(picker.options.map((o) => o.label), ['Display P3', 'sRGB', 'Adobe RGB', 'ProPhoto RGB']);
    picker.onChanged('adobe-rgb');
    await tester.pump();
    expect(find.text('Adobe RGB'), findsOneWidget);

    await show(tester, () => ExportDialog(editor: editor, onClose: () {}));
    expect(tester.takeException(), isNull);
    expect(find.text('Color Space'), findsOneWidget);
    expect(find.textContaining('Adobe RGB · 8-bit'), findsOneWidget);
    editor.exporter.type = 'image/tiff';
    editor.notify();
    await tester.pump();
    expect(find.textContaining('Adobe RGB · 16-bit'), findsOneWidget);
  });

  testWidgets('an engine with one space says it and offers nothing', (tester) async {
    connect(const {});
    await show(tester, () => SizedBox(width: 320, child: printColorSpace(InspectorControls(editor))));
    expect(find.byKey(const ValueKey('colorSpace')), findsNothing);
    expect(find.text('Display P3'), findsOneWidget);
    await show(tester, () => ExportDialog(editor: editor, onClose: () {}));
    expect(find.text('Color Space'), findsNothing);
  });
}
