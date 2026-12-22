import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/ui/kit/buttons.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/kit/fields.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';

void main() {
  Future<void> pump(WidgetTester tester, Widget child) => tester.pumpWidget(
      Directionality(textDirection: TextDirection.ltr, child: Center(child: child)));

  testWidgets('a menu trigger acts as the press starts', (tester) async {
    var pressed = 0;
    await pump(
      tester,
      // A double-click around it, as the title bar has, adds no wait.
      GestureDetector(
        onDoubleTap: () {},
        child: QuietButton(label: 'More', opensMenu: true, onPressed: () => pressed++),
      ),
    );
    final gesture = await tester.startGesture(tester.getCenter(find.byType(QuietButton)),
        kind: PointerDeviceKind.mouse);
    expect(pressed, 1);
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(pressed, 1);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a finger scrolling over a dropdown leaves it shut, and a tap opens it',
      (tester) async {
    await IconLibrary.load();
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(Localizations(
      locale: const Locale('en'),
      delegates: const [DefaultWidgetsLocalizations.delegate],
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: PaletteScope(
          palette: phonePalette,
          child: Overlay(initialEntries: [
            OverlayEntry(
              builder: (_) => ListView(controller: scroll, children: [
                const SizedBox(height: 300),
                PickerField<int>(
                  value: 1,
                  options: const [PickerOption(1, 'One'), PickerOption(2, 'Two')],
                  onChanged: (_) {},
                ),
                const SizedBox(height: 1200),
              ]),
            ),
          ]),
        ),
      ),
    ));
    final finger = await tester.startGesture(tester.getCenter(find.text('One')));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Two'), findsNothing);
    for (var i = 0; i < 6; i++) {
      await finger.moveBy(const Offset(0, -20));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await finger.up();
    await tester.pumpAndSettle();
    expect(scroll.offset, greaterThan(50));
    expect(find.text('Two'), findsNothing);

    await tester.tap(find.text('One'));
    await tester.pumpAndSettle();
    expect(find.text('Two'), findsOneWidget);
  });

  testWidgets('a button over the title bar surface acts at once; one inside it waits',
      (tester) async {
    var pressed = 0;
    Widget button() => QuietButton(label: 'Undo', onPressed: () => pressed++);

    // The toolbar's arrangement: the drag and zoom surface behind the controls.
    await pump(
      tester,
      SizedBox(
        width: 200,
        height: 40,
        child: Stack(children: [
          Positioned.fill(child: GestureDetector(behavior: HitTestBehavior.opaque, onDoubleTap: () {})),
          Center(child: button()),
        ]),
      ),
    );
    await tester.tap(find.byType(QuietButton), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(pressed, 1);

    // Around them, a double-click holds the press until no second click can come.
    await pump(tester, GestureDetector(onDoubleTap: () {}, child: button()));
    await tester.tap(find.byType(QuietButton), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(pressed, 1);
    await tester.pump(kDoubleTapTimeout);
    expect(pressed, 2);
    await tester.pump(const Duration(seconds: 1));
  });
}
