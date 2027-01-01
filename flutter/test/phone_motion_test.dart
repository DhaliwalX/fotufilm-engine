// The phone's motion: the sheet springs up from the bar under it with the canvas attached to it, a
// thing on its way follows where it is wanted, and nothing in the app moves on a clock.
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/app/commands.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/phone_decks.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/kit/progress_ring.dart';
import 'package:fotufilm_flutter/ui/kit/spring.dart';
import 'package:fotufilm_flutter/ui/phone/phone_editor.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/library/library_handoff.dart';
import 'package:fotufilm_flutter/ui/workspace/overlays.dart';

const _frame = Duration(milliseconds: 16);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
  });

  Future<EditorModel> show(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(390, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final editor = EditorModel(catalogue)..layout.layOut(390);
    editor.documents.add(PhotoDocument(
        path: '/a.png', handle: 1, width: 600, height: 400, history: History(defaultEdit(catalogue))));
    editor.activeIndex = 0;
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: PaletteScope(
        palette: phonePalette,
        child: Overlay(initialEntries: [
          OverlayEntry(
              builder: (_) =>
                  PhoneEditor(commands: EditorCommands(editor, _actions), dropping: false)),
        ]),
      ),
    ));
    return editor;
  }

  /// Long enough for every spring. (The viewer waits for a photo that never develops, turning.)
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 120; i++) {
      await tester.pump(_frame);
    }
  }

  Rect canvas(WidgetTester tester) => tester.getRect(find.byKey(libraryViewerKey));
  final grabber = find.byWidgetPredicate(
      (widget) => widget is Semantics && widget.properties.label == 'Close Capture');

  testWidgets('the sheet springs up, and the canvas gives way to it as it comes', (tester) async {
    final editor = await show(tester);
    final whole = canvas(tester);
    editor.layout.decks.show(PhoneDeck.capture);
    await tester.pump();
    var least = whole.height, last = whole.height;
    for (var i = 0; i < 60; i++) {
      await tester.pump(_frame);
      final now = canvas(tester);
      expect(now.bottom, closeTo(tester.getTopLeft(grabber).dy, .01), reason: 'attached');
      expect((now.height - last).abs(), lessThan(60), reason: 'no jump at frame $i');
      if (now.height < least) least = now.height;
      last = now.height;
    }
    expect(last, closeTo(whole.height - PhoneMetrics.sheet, .5));
    expect(least, lessThan(last - 1), reason: 'it passes its place a little, and comes back');

    editor.layout.decks.show(null);
    await tester.pump(_frame);
    await tester.pump(_frame);
    expect(grabber, findsOneWidget, reason: 'the sheet stays to go');
    expect(canvas(tester).height, inExclusiveRange(last, whole.height));
    await settle(tester);
    expect(canvas(tester), whole);
    expect(grabber, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the sheet is the finger\'s while it is held, and leaves at the speed it is flung',
      (tester) async {
    final editor = await show(tester);
    editor.layout.decks.show(PhoneDeck.capture);
    await settle(tester);
    final open = canvas(tester).height;
    final finger = await tester.startGesture(tester.getCenter(grabber));
    await finger.moveBy(const Offset(0, -30));
    await finger.moveBy(const Offset(0, -40));
    await tester.pump();
    expect(canvas(tester).height, lessThan(open - 30));
    final held = canvas(tester).height;
    await tester.pump(const Duration(milliseconds: 300));
    expect(canvas(tester).height, held, reason: 'no spring pulls at it');
    await finger.up();
    await settle(tester);
    expect(canvas(tester).height, closeTo(held, 1));

    await tester.fling(grabber, const Offset(0, 80), 1500);
    expect(editor.layout.decks.open, isNull);
    await settle(tester);
    editor.layout.decks.show(PhoneDeck.capture);
    await settle(tester);
    expect(canvas(tester).height, closeTo(held, 1), reason: 'it comes back at the height it had');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a rectangle keeps coming while where it is wanted moves', (tester) async {
    final rect = SpringRect(tester)..jumpTo(const Rect.fromLTWH(0, 0, 100, 100));
    addTearDown(rect.dispose);
    for (var i = 0; i < 20; i++) {
      rect.springTo(Rect.fromLTWH(200, 300 - i.toDouble(), 200, 100));
      await tester.pump(_frame);
    }
    expect(rect.value.left, greaterThan(150), reason: 'wanted elsewhere at every frame');
    await tester.pumpAndSettle();
    expect(rect.value, const Rect.fromLTWH(200, 281, 200, 100));
    expect(rect.isAnimating, isFalse);
  });

  testWidgets('a word about what is over in a moment keeps back, and takes no room', (tester) async {
    final stack = GlobalKey();
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: PaletteScope(
        palette: phonePalette,
        child: Center(
          child: Stack(key: stack, children: const [
            Positioned.fill(child: SizedBox()),
            StatusPill(text: 'Opening a.png…', part: .429, waits: true),
          ]),
        ),
      ),
    ));
    expect(find.text('Opening a.png…'), findsNothing);
    expect(tester.getSize(find.byKey(stack)), const Size(800, 600));
    await tester.pump(const Duration(milliseconds: 700));
    expect(find.text('Opening a.png…'), findsOneWidget);
    expect(find.byType(ProgressRing), findsOneWidget);
    expect(find.text('42%'), findsOneWidget);
  });

  test('everything that moves is on a spring', () {
    final clocked = RegExp(r'\bCurves\.|\bCubic\(|\bInterval\(|\bCurveTween\(|TweenAnimationBuilder|'
        r'Animated(Opacity|Container|Slide|Scale|Rotation|Padding|Align|Positioned|Size|CrossFade)\(|'
        r'AnimationController\((?!vsync: this, value: )');
    final found = <String>[];
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart') || file.path.startsWith('lib/debug/')) continue;
      final lines = file.readAsLinesSync();
      for (final (i, line) in lines.indexed) {
        if (line.trimLeft().startsWith('//')) continue;
        // The framework's own fades take the spring's path (spring.dart).
        final near = lines.skip(i).take(5).join('\n');
        if (clocked.hasMatch(line) && !near.contains(RegExp(r'Springs\.\w+\.curve'))) {
          found.add('${file.path}:${i + 1}: ${line.trim()}');
        }
      }
    }
    expect(found, isEmpty);
  });
}

void _none() {}

const _actions = CommandActions(
    open: _none,
    export: _none,
    copySettings: _none,
    savePreset: _none,
    managePresets: _none,
    importLooks: _none);
