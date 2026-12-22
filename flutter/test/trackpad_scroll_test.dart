// A two-finger scroll over a control scrolls the panel and leaves the control be.
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/ui/inspector/grade_deck.dart';
import 'package:fotufilm_flutter/ui/kit/kit.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:material_ui/material_ui.dart' show DefaultMaterialLocalizations;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
  });

  Future<ScrollController> pump(WidgetTester tester, Widget child) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(Localizations(
      locale: const Locale('en'),
      delegates: const [
        DefaultWidgetsLocalizations.delegate,
        DefaultMaterialLocalizations.delegate,
      ],
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: PaletteScope(
          palette: Palette.light,
          child: Overlay(initialEntries: [
            OverlayEntry(
              builder: (_) => ListView(
                  controller: scroll,
                  children: [const SizedBox(height: 250), child, const SizedBox(height: 2000)]),
            ),
          ]),
        ),
      ),
    ));
    return scroll;
  }

  /// Two fingers on the trackpad at `at`, moving by `step` ten times.
  Future<void> swipe(WidgetTester tester, Offset at, Offset step) async {
    final fingers = await tester.createGesture(kind: PointerDeviceKind.trackpad);
    await fingers.panZoomStart(at);
    var pan = Offset.zero;
    for (var i = 0; i < 10; i++) {
      pan += step;
      await fingers.panZoomUpdate(at, pan: pan);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await fingers.panZoomEnd();
    await tester.pumpAndSettle();
  }

  testWidgets('a slider keeps its value under a two-finger scroll', (tester) async {
    final values = <double>[];
    final scroll = await pump(
        tester,
        AdjustmentRow(
          label: 'Exposure',
          value: 0,
          range: const SliderRange(min: -3, max: 3, step: .1, def: 0),
          onChanged: values.add,
          onEnd: () {},
        ));
    final at = tester.getCenter(find.byType(TrackSlider)) + const Offset(60, 0);
    // Straight, slanted, and across.
    await swipe(tester, at, const Offset(0, -8));
    expect(scroll.offset, greaterThan(20));
    await swipe(tester, tester.getCenter(find.byType(TrackSlider)), const Offset(9, -5));
    await swipe(tester, tester.getCenter(find.byType(TrackSlider)), const Offset(9, 0));
    expect(values, isEmpty);

    // A mouse still drags it.
    await tester.dragFrom(tester.getCenter(find.byType(TrackSlider)), const Offset(60, 0),
        kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(values, isNotEmpty);
  });

  testWidgets('the grade pad and its level keep theirs', (tester) async {
    final editor = EditorModel(catalogue);
    editor.documents.add(PhotoDocument(
        path: '/a.png',
        handle: 1,
        width: 600,
        height: 400,
        headroom: 1,
        history: History(copyEdit(defaultEdit(catalogue)))));
    editor.activeIndex = 0;
    final before = '${editor.edit['params']}';
    final scroll = await pump(tester, GradeDeck(editor: editor));
    final deck = tester.getRect(find.byType(GradeDeck));
    await swipe(tester, deck.center + const Offset(80, 0), const Offset(0, -6));
    expect(scroll.offset, greaterThan(20));
    await swipe(tester, tester.getRect(find.byType(GradeDeck)).center + const Offset(80, 0),
        const Offset(8, 0));
    await swipe(tester, tester.getRect(find.byType(GradeDeck)).bottomCenter + const Offset(80, -10),
        const Offset(0, -6));
    expect('${editor.edit['params']}', before);
  });
}
