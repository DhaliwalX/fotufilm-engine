import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/edit_history.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/portrait.dart';
import 'package:fotufilm_flutter/model/saved_edits.dart';
import 'package:fotufilm_flutter/model/selective.dart' show frameSamplePoint;
import 'package:fotufilm_flutter/ui/workspace/portrait_focus.dart';

class _Engine implements EngineConnection {
  final calls = <(String, Map<String, dynamic>)>[];
  final states = <String, Map<String, dynamic>>{
    'fotudepth': {'state': 'ready', 'efforts': ['fine', 'fast']},
    'da3': {'state': 'absent', 'size': 600000000},
  };

  @override
  Map<String, dynamic> get capabilities => const {
        'portrait': {
          'lenses': [
            {'id': 'helios', 'name': 'Helios', 'focalLength': 58.6, 'maxAperture': 2.0},
            {'id': 'planar', 'name': 'Planar', 'focalLength': 50.0, 'maxAperture': 1.4},
          ],
          'assumedFocalLength': 26,
        },
      };

  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) async {
    calls.add((method, params));
    if (method == 'portraitPoint') return EngineReply({'point': [0.25, 0.75]}, null);
    if (method == 'installDepthModel') states['da3'] = {'state': 'downloading', 'bytes': 1, 'size': 600000000};
    if (method == 'cancelDepthModel') states['da3'] = {'state': 'absent'};
    return EngineReply({
      'models': [for (final MapEntry(:key, :value) in states.entries) {'id': key, 'name': key, ...value}],
    }, null);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async => catalogue = await Catalogue.load());

  (EditorModel, _Engine) open() {
    final editor = EditorModel(catalogue), engine = _Engine();
    editor.engine = engine;
    editor.documents.add(PhotoDocument(
        path: 'a.png', handle: 1, width: 100, height: 100, history: History(defaultEdit(catalogue, 'gold200'))));
    editor.activeIndex = 0;
    return (editor, engine);
  }

  test('turning it on takes the first lens wide open, and off keeps what was chosen', () {
    final (editor, _) = open();
    final tool = editor.portrait;
    expect(editor.edit['portrait'], isNull);
    expect(tool.canUse, isTrue);
    tool.setEnabled(true);
    expect(editor.edit['portrait'], {'enabled': true, 'lens': 'helios'});
    expect(tool.aperture, 2);
    tool.change({'lens': 'planar', 'aperture': 2.8});
    expect(fNumber(tool.apertureAt(tool.apertureStep)), 'f/2.8');
    tool.setEnabled(false);
    expect((editor.edit['portrait'] as Map)['lens'], 'planar');
    expect(historyTitle(defaultEdit(catalogue, 'gold200'), editor.edit), 'Portrait');
  });

  test('apertures are marked as on a lens and stop at the smallest', () {
    final (editor, _) = open();
    final tool = editor.portrait..setEnabled(true);
    expect([for (final s in [0, 6, 12, 18]) fNumber(tool.apertureAt(s))], ['f/2', 'f/4', 'f/8', 'f/16']);
    expect(tool.apertureSteps, 18);
    // A lens that opens less never claims the last one's f-number.
    tool.change({'lens': 'planar', 'aperture': 1.4});
    tool.change({'lens': 'helios'});
    expect(tool.aperture, 2);
  });

  test('the depth view goes with the develop only while the tool is open and on', () {
    final (editor, _) = open();
    final tool = editor.portrait, doc = editor.active!;
    editor.setPanel(Panel.portrait);
    tool.setShowDepth(true);
    expect(editor.renderOptions(doc), isEmpty);
    tool.setEnabled(true);
    expect(editor.renderOptions(doc), {'portraitDepth': true, 'portraitDepthColors': 'gray'});
    editor.setPanel(Panel.film);
    expect(editor.renderOptions(doc), isEmpty);
    expect(tool.showDepth, isFalse);
  });

  test('a click focuses on the photograph’s own point', () async {
    final (editor, engine) = open();
    final tool = editor.portrait..setEnabled(true);
    editor.active!.shownRequest = {'handle': 1};
    await tool.focusAt([0.5, 0.5]);
    expect((editor.edit['portrait'] as Map)['focus'], isNull, reason: 'the tool is closed');
    editor.setPanel(Panel.portrait);
    await tool.focusAt([0.5, 0.5]);
    expect((editor.edit['portrait'] as Map)['focus'], [0.25, 0.75]);
    expect(engine.calls.last.$1, 'portraitPoint');
    expect(engine.calls.last.$2, {'render': {'handle': 1}, 'point': [0.5, 0.5]});
  });

  test('a picked model is used once it has been downloaded', () async {
    final (editor, engine) = open();
    final tool = editor.portrait..setEnabled(true);
    await tool.refreshModels();
    expect(tool.model, 'fotudepth');
    expect(engine.calls.any((c) => c.$1 == 'installDepthModel'), isFalse);
    await tool.chooseModel('da3');
    expect(tool.pending?['state'], 'downloading');
    expect(tool.model, 'fotudepth');
    await tool.cancelDownload();
    expect(tool.pending, isNull);
    await tool.chooseModel('da3');
    engine.states['da3'] = {'state': 'ready'};
    await tool.refreshModels();
    expect(tool.model, 'da3');
    await tool.chooseModel('fotudepth');
    expect(tool.model, 'fotudepth');
    tool.dispose();
  });

  test('a model that is only listed gives way to the one that can be downloaded', () async {
    final (editor, engine) = open();
    engine.states['fotudepth'] = {'state': 'unavailable'};
    final tool = editor.portrait..setEnabled(true);
    tool.change({'model': 'fotudepth'});
    await tool.refreshModels();
    expect(tool.model, 'da3');
    expect(tool.missing?['size'], 600000000);
    expect(editor.renderOptions(editor.active!)['portraitWaits'], isTrue);
    await tool.chooseModel('da3');
    expect(tool.pending?['state'], 'downloading');
    engine.states['da3'] = {'state': 'ready'};
    final edit = editor.edit;
    await tool.refreshModels();
    expect(tool.missing, isNull);
    expect(editor.renderOptions(editor.active!), isNot(contains('portraitWaits')));
    expect(editor.edit, edit, reason: 'it was the model in use already');
    tool.dispose();
  });

  test('the effort is the model’s own until one is picked', () async {
    final (editor, _) = open();
    final tool = editor.portrait..setEnabled(true);
    await tool.refreshModels();
    expect(tool.effort, 'fine');
    tool.change({'effort': 'fast'});
    expect(tool.effort, 'fast');
    tool.change({'model': 'da3'});
    expect(tool.efforts, isEmpty);
    expect(tool.effort, isNull);
  });

  test('edges go with the edit as a part, and the usual says nothing', () {
    final (editor, _) = open();
    final tool = editor.portrait..setEnabled(true);
    expect(tool.edges, 50);
    tool.setEdges(80);
    expect((editor.edit['portrait'] as Map)['edges'], .8);
    expect(tool.edges, 80);
    tool.setEdges(50);
    expect((editor.edit['portrait'] as Map)['edges'], isNull);
  });

  test('the depth view keeps its colours', () {
    final (editor, _) = open();
    final tool = editor.portrait;
    expect(tool.depthColors, 'gray');
    tool.setDepthColors('ocean');
    expect(tool.depthColors, 'ocean');
    editor.settings.set('portraitDepthColors', 'gone');
    expect(tool.depthColors, 'gray');
  });

  testWidgets('says so while a model is made ready the first time', (tester) async {
    final (editor, engine) = open();
    final tool = editor.portrait;
    engine.states['fotudepth']!['preparing'] = true;
    await tool.refreshModels();
    expect(tool.preparing, isNull, reason: 'nothing waits for it while portrait is off');
    tool.setEnabled(true);
    await tester.pump();
    expect(tool.preparing, 'fotudepth');
    await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr, child: PortraitPreparingCard(editor: editor, model: tool.preparing!)));
    expect(find.text('Getting fotudepth ready'), findsOneWidget);
    engine.states['fotudepth']!.remove('preparing');
    await tester.pump(const Duration(milliseconds: 600));
    expect(tool.preparing, isNull);
    tool.dispose();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('follows the model for a photo that opens with its portrait on', (tester) async {
    final (editor, engine) = open();
    final tool = editor.portrait;
    engine.states['fotudepth']!['preparing'] = true;
    editor.documents.add(PhotoDocument(
        path: 'b.png', handle: 2, width: 100, height: 200,
        history: History({...defaultEdit(catalogue, 'gold200'), 'portrait': {'enabled': true, 'lens': 'helios'}})));
    editor.activeIndex = 1;
    editor.notify();
    await tester.pump();
    expect(engine.calls.last.$2, {'tall': true});
    expect(tool.preparing, 'fotudepth');
    tool.dispose();
  });

  test('the mark finds its way back through a print frame', () {
    final plan = {
      'placement': {
        'size': {'width': 1000, 'height': 800},
        'image': {'x': 100, 'y': 150, 'width': 800, 'height': 600},
      },
      'cropFraction': {'x': 0, 'y': 0.5, 'width': 1, 'height': 0.5},
    };
    final shown = frameShownPoint([0.3, 0.8], plan)!, back = frameSamplePoint(shown, plan)!;
    expect(back[0], closeTo(0.3, 1e-9));
    expect(back[1], closeTo(0.8, 1e-9));
    expect(frameShownPoint([0.3, 0.2], plan), isNull);
    expect(frameShownPoint([0.3, 0.2], null), [0.3, 0.2]);
  });

  test('distances read as a photographer says them, and a kept edit keeps its portrait', () {
    expect([for (final m in [0.45, 1.24, 12.4, 400.0]) focusDistance(m)], ['45 cm', '1.2 m', '12 m', '∞']);
    final edit = defaultEdit(catalogue)..['portrait'] = {'enabled': true, 'lens': 'helios', 'focus': [0.1, 0.2]};
    expect(parseEdit(jsonEncode({'version': 1, 'edit': edit}), catalogue, const [])['portrait'], edit['portrait']);
  });

  testWidgets('a click sets the focus; a drag or a hold is the viewer’s', (tester) async {
    final (editor, engine) = open();
    editor.portrait.setEnabled(true);
    editor.setPanel(Panel.portrait);
    editor.active!.shownRequest = {'handle': 1};
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: PortraitFocusOverlay(editor: editor, photo: const Rect.fromLTWH(100, 100, 400, 200)),
    ));
    int asked() => engine.calls.where((c) => c.$1 == 'portraitPoint').length;
    Future<void> press(Offset at, {Offset by = Offset.zero, Duration held = Duration.zero}) async {
      final gesture = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
      await gesture.moveBy(by, timeStamp: held);
      await gesture.up(timeStamp: held);
      await tester.pump();
    }

    await press(const Offset(300, 200));
    expect(asked(), 1);
    expect(engine.calls.last.$2['point'], [0.5, 0.5]);
    await press(const Offset(300, 200), by: const Offset(40, 0));
    await press(const Offset(300, 200), held: const Duration(milliseconds: 600));
    await press(const Offset(20, 20));
    expect(asked(), 1);
    editor.portrait.dispose();
  });
}
