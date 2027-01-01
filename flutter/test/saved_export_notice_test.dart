import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/export.dart' show SavedExport;
import 'package:fotufilm_flutter/ui/workspace/saved_export_notice.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a long filename is cut short, so Dismiss stays in reach on a phone', (tester) async {
    tester.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final editor = EditorModel(await tester.runAsync(Catalogue.load) as Catalogue);
    editor.exporter.saved = const SavedExport(
        filename: 'harbour-at-dusk-aerochrome1443-screen-acros100-ektacolor-edge.png',
        path: '/out/harbour.png');

    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: ListenableBuilder(
          listenable: editor,
          builder: (_, _) => Stack(children: [SavedExportNotice(editor: editor)])),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: 'the card fits the window');

    final dismiss = tester.getRect(find.text('Dismiss'));
    expect(dismiss.right, lessThanOrEqualTo(390));
    await tester.tap(find.text('Dismiss'));
    await tester.pumpAndSettle();
    expect(editor.exporter.saved, isNull);
    expect(find.text('Dismiss'), findsNothing);
  });

  const seconds = Duration(seconds: 1);

  Future<EditorModel> shown(WidgetTester tester, {bool assistive = false}) async {
    final editor = EditorModel(await tester.runAsync(Catalogue.load) as Catalogue);
    editor.exporter.saved = const SavedExport(filename: 'harbour.png', path: '/out/harbour.png');
    await tester.pumpWidget(MediaQuery(
      data: MediaQueryData(size: const Size(800, 600), accessibleNavigation: assistive),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: ListenableBuilder(
            listenable: editor,
            builder: (_, _) => Stack(children: [SavedExportNotice(editor: editor)])),
      ),
    ));
    await tester.pumpAndSettle();
    return editor;
  }

  testWidgets('the card goes by itself', (tester) async {
    final editor = await shown(tester);
    await tester.pump(seconds * 5);
    expect(find.text('Saved harbour.png'), findsOneWidget);
    await tester.pump(seconds * 4);
    await tester.pumpAndSettle();
    expect(editor.exporter.saved, isNull);
    expect(find.text('Saved harbour.png'), findsNothing);
  });

  testWidgets('a second export has the whole time to itself', (tester) async {
    final editor = await shown(tester);
    await tester.pump(seconds * 6);
    editor.exporter.saved = const SavedExport(filename: 'pier.png', path: '/out/pier.png');
    editor.notify();
    await tester.pump();
    await tester.pump(seconds * 6);
    expect(find.text('Saved pier.png'), findsOneWidget);
    await tester.pump(seconds * 3);
    expect(editor.exporter.saved, isNull);
  });

  testWidgets('the card stays under the pointer', (tester) async {
    final editor = await shown(tester);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(find.text('Saved harbour.png')));
    await tester.pump(seconds * 30);
    expect(editor.exporter.saved, isNotNull);
    await mouse.moveTo(Offset.zero);
    await tester.pump(seconds * 9);
    expect(editor.exporter.saved, isNull);
  });

  testWidgets('the card waits for the app to be in front again', (tester) async {
    final editor = await shown(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(seconds * 30);
    expect(editor.exporter.saved, isNotNull);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(seconds * 9);
    expect(editor.exporter.saved, isNull);
  });

  testWidgets('the card waits for assistive technology', (tester) async {
    final editor = await shown(tester, assistive: true);
    await tester.pump(seconds * 30);
    expect(editor.exporter.saved, isNotNull);
  });
}
