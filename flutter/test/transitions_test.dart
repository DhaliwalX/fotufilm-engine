// The panels beside the picture and the toolbar's controls come and go on springs, and at once where
// less motion is asked for.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/app/app.dart';
import 'package:fotufilm_flutter/app/host_window.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/startup.dart';
import 'package:fotufilm_flutter/ui/inspector/inspector.dart';
import 'package:fotufilm_flutter/ui/kit/buttons.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/library/library_folders.dart';
import 'package:fotufilm_flutter/ui/workspace/toolbar.dart';
import 'package:fotufilm_flutter/ui/workspace/viewer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
  });

  Future<EditorModel> window(WidgetTester tester, {bool negative = false}) async {
    tester.view
      ..physicalSize = const Size(1400, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final editor = EditorModel(catalogue, settings: AppSettings.memory());
    editor.documents.add(PhotoDocument(
        path: '/a.png', handle: 1, width: 600, height: 400,
        history: History(copyEdit(defaultEdit(catalogue))
          ..addAll({if (negative) 'negative': <String, dynamic>{'mode': 'negative'}}))));
    editor
      ..activeIndex = 0
      ..startup.value = StartupState.ready;
    await tester.pumpWidget(FotufilmApp(editor: editor));
    await tester.pumpAndSettle();
    return editor;
  }

  double picture(WidgetTester tester) => tester.getSize(find.byType(EditorViewer)).width;

  /// A few refreshes of the screen.
  Future<void> while_(WidgetTester tester, int refreshes) async {
    for (var i = 0; i < refreshes; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
  }

  /// Until the picture was asked for at the size it came to rest at.
  Future<void> rest(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
  }

  testWidgets('the inspector slides out over its rail and the picture gives way', (tester) async {
    final editor = await window(tester);
    expect(picture(tester), 1400 - Metrics.inspectorWidth);
    editor.layout.toggleInspector();
    final widths = <double>[];
    for (var i = 0; i < 12; i++) {
      await while_(tester, 1);
      widths.add(picture(tester));
    }
    expect(widths.toSet().length, greaterThan(8), reason: 'it moves at every refresh');
    expect(widths, orderedEquals([...widths]..sort()));
    // It is not laid out again for the room it has left.
    expect(tester.getSize(find.byType(EditorInspector)).width, Metrics.inspectorWidth);
    await rest(tester);
    expect(picture(tester), 1400 - Metrics.railWidth);
    expect(find.byType(EditorInspector), findsNothing);
    expect(find.byType(InspectorRail), findsOneWidget);

    // Turned back on the way, it goes on from where it is.
    editor.layout.toggleInspector();
    await while_(tester, 6);
    final there = picture(tester);
    editor.layout.toggleInspector();
    await while_(tester, 1);
    expect(picture(tester), closeTo(there, 40));
    await rest(tester);
    expect(picture(tester), 1400 - Metrics.railWidth);
  });

  testWidgets('a negative’s folders slide in from the left', (tester) async {
    final editor = await window(tester, negative: true);
    expect(tester.getTopLeft(find.byType(EditorViewer)).dx, Metrics.foldersWidth);
    editor.layout.toggleFilms();
    await rest(tester);
    expect(find.byType(LibraryFolders), findsNothing);
    editor.layout.toggleFilms();
    await while_(tester, 8);
    final left = tester.getTopLeft(find.byType(EditorViewer)).dx;
    expect(left, inExclusiveRange(1, Metrics.foldersWidth));
    expect(tester.getTopRight(find.byType(LibraryFolders)).dx, closeTo(left, .5));
    await rest(tester);
    expect(tester.getTopLeft(find.byType(EditorViewer)).dx, Metrics.foldersWidth);
  });

  testWidgets('with less motion asked for, they are there at once', (tester) async {
    HostWindow.reducesMotion.value = true;
    addTearDown(() => HostWindow.reducesMotion.value = false);
    final editor = await window(tester);
    editor.layout.toggleInspector();
    await tester.pump();
    await tester.pump();
    expect(picture(tester), 1400 - Metrics.railWidth);
    await rest(tester);
  });

  testWidgets('the photograph’s controls fade as the library opens, and cannot be pressed',
      (tester) async {
    final editor = await window(tester);
    final button = find.descendant(
        of: find.byType(EditorToolbar),
        matching: find.byWidgetPredicate((w) => w is QuietButton && w.icon == 'crop'));
    double opacity() => tester
        .widgetList<Opacity>(find.ancestor(of: button, matching: find.byType(Opacity)))
        .fold(1, (all, w) => all * w.opacity);
    expect(opacity(), 1);
    editor.library.setOpen(true);
    await while_(tester, 6);
    expect(opacity(), inExclusiveRange(.02, .98));
    expect(button.hitTestable(), findsNothing);
    await rest(tester);
    expect(opacity(), 0);
  });
}
