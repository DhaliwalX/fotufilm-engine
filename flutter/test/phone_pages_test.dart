// A phone's own pages: Settings over the whole screen, and the output media as pictures.
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/renderer.dart';
import 'package:fotufilm_flutter/ui/inspector/controls.dart';
import 'package:fotufilm_flutter/ui/inspector/print_panel.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/phone/phone_films.dart';
import 'package:fotufilm_flutter/ui/phone/phone_media.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/settings_dialog.dart';

/// An engine that notes the medium of each small picture it is asked for.
class _Engine implements EngineConnection {
  final media = <Object?>[];

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    if (method == 'prepare') {
      return EngineReply(<String, dynamic>{
        'renderEngine': 'vogel',
        'stocks': ['gold200'],
        'catalogue': [_stock],
      }, null);
    }
    if (method == 'render' && params['original'] == false) {
      media.add((params['edit'] as Map)['medium']);
    }
    return EngineReply(<String, dynamic>{}, null);
  }

  @override
  Map<String, dynamic> get capabilities => const {
        'renderEngines': [
          {'id': 'vogel', 'label': 'Vogel (Vulkan)'},
        ],
        'hdrExport': true,
        'imageExportTypes': ['image/png'],
      };
  @override
  bool get opensPaths => true;
  @override
  int? get address => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const Json _stock = {
  'id': 'gold200',
  'name': 'Gold 200',
  'filmMedium': 'ektacolor',
  'defaultMedium': 'screen',
  'available': <String>[],
  'media': [
    {'id': 'screen', 'name': 'Digital Reference'},
    {'id': 'ektacolor', 'name': 'Ektacolor Edge'},
    {'id': 'lab-scan', 'name': 'Lab Scan'},
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
  });

  Future<(EditorModel, _Engine)> showing() async {
    final editor = EditorModel(catalogue)..layout.layOut(390);
    final engine = _Engine();
    editor.engine = engine;
    editor.renderer = Renderer(engine: engine, catalogue: catalogue, host: editor);
    await editor.loadStocks();
    editor.documents.add(PhotoDocument(
        path: '/a.png',
        handle: 1,
        width: 600,
        height: 400,
        headroom: 1,
        history: History(copyEdit(defaultEdit(catalogue))..['stock'] = 'gold200')));
    editor.activeIndex = 0;
    return (editor, engine);
  }

  Widget phone(Widget child) => MediaQuery(
        data: const MediaQueryData(size: Size(329, 738), padding: EdgeInsets.only(top: 30)),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: PaletteScope(
            palette: phonePalette,
            child: Overlay(initialEntries: [OverlayEntry(builder: (_) => child)]),
          ),
        ),
      );

  testWidgets('Settings fills a phone, its labels over their fields, not squeezed beside them',
      (tester) async {
    tester.view
      ..physicalSize = const Size(329, 738)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (editor, _) = await showing();
    var closed = false;
    SettingsDialog.pane = SettingsPane.general;
    await tester.pumpWidget(
        phone(SettingsDialog(editor: editor, page: true, onClose: () => closed = true)));
    await tester.pump();

    expect(tester.getSize(find.byType(SettingsDialog)), const Size(329, 738));
    for (final label in ['Starting Film', 'Film Format', 'Start New Photos in HDR']) {
      expect(tester.getSize(find.text(label)).height, lessThan(30), reason: label);
    }
    // One engine: none to choose.
    expect(find.text('RENDER ENGINE'), findsNothing);
    await tester.tap(find.text('Output'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.getSize(find.text('HDR Transfer (PNG / AVIF / JXL)')).height, lessThan(30));
    expect(find.text('Photo Quality'), findsNothing);
    await tester.tap(find.bySemanticsLabel('Close settings'));
    expect(closed, isTrue);
  });

  testWidgets('the output media are pictures of the photograph on each, and a tap chooses one',
      (tester) async {
    tester.view
      ..physicalSize = const Size(500, 738)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (editor, engine) = await showing();
    await tester.pumpWidget(phone(ListenableBuilder(
      listenable: editor,
      builder: (_, _) => PhoneStyle(
          child: Column(children: [PhoneMedia(controls: InspectorControls(editor))])),
    )));
    await tester.pump();

    expect(tester.widgetList<PictureTile>(find.byType(PictureTile)).map((t) => t.name),
        ['Match Film', 'Digital Reference', 'Ektacolor Edge', 'Lab Scan']);
    // Match Film is the film's own medium, so the two share a picture.
    expect(editor.shownMediumRows, {'ektacolor', 'screen', 'lab-scan'});

    await tester.tap(find.text('LAB SCAN'));
    await tester.pump();
    expect(editor.edit['medium'], 'lab-scan');
    expect(editor.edit['mediumFollowsFilm'], isFalse);
    expect(outputMedia(InspectorControls(editor)).selected, 'lab-scan');
    await tester.pump(const Duration(seconds: 2));
    expect(engine.media.toSet(), containsAll(<String>['ektacolor', 'screen', 'lab-scan']));

    await tester.pumpWidget(const SizedBox());
    expect(editor.shownMediumRows, isEmpty);
    await tester.pump(const Duration(seconds: 2));
  });
}
