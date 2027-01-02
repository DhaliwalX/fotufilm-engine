// Border Width: the slider under Print Frame, for the frames whose margin it widens.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/edit_history.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/ui/inspector/print_frame_section.dart';
import 'package:fotufilm_flutter/ui/kit/kit.dart';
import 'package:material_ui/material_ui.dart';

/// Plans frames as the engine does: a mount has a margin, a film border none, and a margin over
/// `widest` is too large to draw.
class _Engine implements EngineConnection {
  double widest = 3;
  final margins = <num>[];

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    if (method != 'printFrame') return EngineReply(const <String, dynamic>{}, null);
    final margin = params['margin'] as num, frame = params['frame'];
    margins.add(margin);
    if (margin > widest) throw StateError('The framed image is too large.');
    return EngineReply({
      'available': ['none', 'film', 'mount'],
      'configuration': {'frame': frame, if (frame == 'mount') 'margin': margin},
      'placement': {
        'size': {'width': 600 + 64 * margin, 'height': 400 + 64 * margin},
        'image': {'x': 32 * margin, 'y': 32 * margin, 'width': 600, 'height': 400},
      },
    }, null);
  }

  @override
  Map<String, dynamic> get capabilities => const {'printFrames': true};
  @override
  bool get opensPaths => true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => IconLibrary.load());
  const slider = ValueKey('printFrameMargin');

  Future<(EditorModel, PhotoDocument, _Engine)> open(WidgetTester tester, String frame) async {
    final catalogue = (await tester.runAsync(Catalogue.load))!;
    final engine = _Engine();
    final editor = EditorModel(catalogue)
      ..stocks = [<String, dynamic>{'id': 'gold200'}]
      ..engine = engine;
    final doc = PhotoDocument(
        path: '/a.jpg', handle: 1, width: 600, height: 400, identity: 'id:/a.jpg',
        history: History(defaultEdit(catalogue)
          ..['stock'] = 'gold200'
          ..['printFrame'] = frame));
    editor.documents.add(doc);
    editor.activeIndex = 0;
    await tester.pumpWidget(MaterialApp(
      home: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 320,
          child: ListenableBuilder(
              listenable: editor, builder: (_, _) => PrintFrameSection(editor: editor)),
        ),
      ),
    ));
    await tester.tap(find.text('Print Frame'));
    await tester.pumpAndSettle();
    return (editor, doc, engine);
  }

  testWidgets('a mount is widened in one step, its slider staying under the pointer', (tester) async {
    final (editor, doc, engine) = await open(tester, 'mount');
    expect(find.byKey(slider), findsOneWidget);
    final drag = await tester.startGesture(
        tester.getCenter(find.descendant(of: find.byKey(slider), matching: find.byType(TrackSlider))));
    for (var i = 0; i < 4; i++) {
      await drag.moveBy(const Offset(12, 0));
      // Drawn before the engine has planned the new width.
      await tester.pump(Duration.zero);
      expect(find.byKey(slider), findsOneWidget);
      expect(find.text('Loading frame options…'), findsNothing);
    }
    await drag.up();
    await tester.pumpAndSettle();
    final margin = doc.edit['printFrameMargin'] as num;
    expect(margin, inExclusiveRange(1, 3));
    expect(engine.margins.last, margin);
    expect(editor.printFrame.plan?['configuration']['margin'], margin);
    expect(doc.history.past, hasLength(1));
    expect(historyTitle(doc.history.past.single, doc.edit), 'Border Width');
  });

  testWidgets('a film border keeps its physical width', (tester) async {
    await open(tester, 'film');
    expect(find.byKey(slider), findsNothing);
  });

  testWidgets('a width too large to draw can be drawn back in', (tester) async {
    final (editor, _, engine) = await open(tester, 'mount');
    engine.widest = 1.5;
    editor.change({'printFrameMargin': 2});
    await tester.pumpAndSettle();
    expect(editor.printFrame.error, isNotNull);
    expect(find.byKey(slider), findsOneWidget);
    editor.change({'printFrameMargin': 1.2});
    await tester.pumpAndSettle();
    expect(editor.printFrame.error, isNull);
    expect(find.byKey(slider), findsOneWidget);
  });
}
