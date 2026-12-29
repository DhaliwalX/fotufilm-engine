import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/ui/kit/fields.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/kit/menu.dart';
import 'package:fotufilm_flutter/ui/kit/popover.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(IconLibrary.load);

  // An 800 × 600 window with the anchor at `top`.
  Future<BuildContext> window(WidgetTester tester, double top) async {
    late BuildContext anchor;
    await tester.binding.setSurfaceSize(const Size(800, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: Overlay(initialEntries: [
        OverlayEntry(
          builder: (_) => Stack(children: [
            Positioned(
              left: 600,
              top: top,
              width: 180,
              height: 24,
              child: Builder(builder: (context) {
                anchor = context;
                return const SizedBox.expand();
              }),
            ),
          ]),
        ),
      ]),
    ));
    return anchor;
  }

  AnchoredOverlay open(WidgetTester tester, BuildContext anchor, double height,
          {bool above = false}) =>
      showAnchored(anchor, (_, _) => SizedBox(key: const Key('popover'), height: height),
          matchWidth: true, above: above);

  Rect popover(WidgetTester tester) => tester.getRect(find.byKey(const Key('popover')));

  testWidgets('opens under its anchor where there is room', (tester) async {
    open(tester, await window(tester, 100), 200);
    await tester.pumpAndSettle();
    expect(popover(tester), const Rect.fromLTWH(600, 128, 180, 200));
  });

  testWidgets('a picker near the bottom of the window opens over it, inside the window',
      (tester) async {
    open(tester, await window(tester, 540), 200);
    await tester.pumpAndSettle();
    expect(popover(tester), const Rect.fromLTWH(600, 336, 180, 200));
  });

  testWidgets('a popover taller than either side is held to the larger, to scroll', (tester) async {
    open(tester, await window(tester, 400), 1000);
    await tester.pumpAndSettle();
    final rect = popover(tester);
    expect(rect.top, 8);
    expect(rect.bottom, 396);
  });

  testWidgets('one asked to open above opens under where there is no room above', (tester) async {
    open(tester, await window(tester, 40), 200, above: true);
    await tester.pumpAndSettle();
    expect(popover(tester).top, 68);
  });

  testWidgets('a popover fades in, and out before it leaves', (tester) async {
    final overlay = open(tester, await window(tester, 100), 200);
    await tester.pump();
    double opacity() => tester.widget<FadeTransition>(find.ancestor(
        of: find.byKey(const Key('popover')), matching: find.byType(FadeTransition))).opacity.value;
    expect(opacity(), lessThan(1));
    await tester.pumpAndSettle();
    expect(opacity(), 1);

    overlay.close();
    expect(overlay.isOpen, isFalse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byKey(const Key('popover')), findsOneWidget);
    expect(opacity(), lessThan(1));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('popover')), findsNothing);
  });

  group('a picker with a search', () {
    /// A picker of 600 lenses; answers what was chosen.
    Future<List<int>> picker(WidgetTester tester,
        {Widget Function(Widget child)? within}) async {
      final chosen = <int>[];
      await tester.pumpWidget(MaterialApp(
        home: PaletteScope(
          palette: Palette.darkPalette,
          child: (within ?? (child) => child)(Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 260,
              child: PickerField<int>(
                value: 0,
                search: 'Search lens profiles',
                options: [
                  const PickerOption(0, 'None'),
                  for (var i = 1; i < 600; i++)
                    PickerOption(i, '${i.isOdd ? 'Nikon' : 'Canon'} ${i}mm f/2.8'),
                ],
                onChanged: chosen.add,
              ),
            ),
          )),
        ),
      ));
      await tester.tap(find.text('None'));
      await tester.pumpAndSettle();
      return chosen;
    }

    testWidgets('finds an option by the words typed, in any order', (tester) async {
      final chosen = await picker(tester);
      // Only the rows in view are built.
      expect(find.text('Nikon 1mm f/2.8'), findsOneWidget);
      expect(find.text('Nikon 599mm f/2.8'), findsNothing);
      // The field has the keys as it opens, and stays where it is as the rows go.
      final field = tester.getRect(find.byType(SearchField));
      expect(tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus, isTrue);
      await tester.enterText(find.byType(EditableText), '2.8  599 nikon');
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byType(SearchField)), field);
      expect(find.textContaining('mm f/2.8'), findsOneWidget);
      await tester.tap(find.text('Nikon 599mm f/2.8'));
      await tester.pumpAndSettle();
      expect(chosen, [599]);
      expect(find.byType(SearchField), findsNothing);
    });

    testWidgets('on a phone waits to be tapped, and stays clear of the keyboard', (tester) async {
      await picker(tester, within: (child) => PhoneStyle(child: child));
      expect(tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus, isFalse);
      tester.view.viewInsets = FakeViewPadding(bottom: 300 * tester.view.devicePixelRatio);
      addTearDown(tester.view.reset);
      await tester.tap(find.byType(EditableText));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byType(SearchMenuList)).bottom, lessThanOrEqualTo(300));
      expect(find.text('Nikon 1mm f/2.8'), findsOneWidget);
    });

    testWidgets('is worked from the keyboard', (tester) async {
      final chosen = await picker(tester);
      await tester.enterText(find.byType(EditableText), 'pentax');
      await tester.pumpAndSettle();
      expect(find.text('No matches'), findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      expect(chosen, isEmpty);
      await tester.enterText(find.byType(EditableText), 'canon 59');
      await tester.pumpAndSettle();
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(chosen, [590]);

      // Down from the field into the rows, where Return chooses.
      await tester.tap(find.text('None'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'nikon 59');
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(chosen, [590, 591]);
    });
  });
}
