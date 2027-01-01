// Tab clears the panels from around the picture and brings them back; the photo strip has a switch
// of its own.
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/app/app.dart';
import 'package:fotufilm_flutter/app/commands.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/startup.dart';
import 'package:fotufilm_flutter/ui/inspector/inspector.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/film_library.dart';
import 'package:fotufilm_flutter/ui/workspace/library/library_folders.dart';
import 'package:fotufilm_flutter/ui/workspace/panel_layout.dart';
import 'package:fotufilm_flutter/ui/workspace/photo_strip.dart';
import 'package:fotufilm_flutter/ui/workspace/toolbar.dart';
import 'package:fotufilm_flutter/ui/workspace/viewer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
  });

  Future<EditorModel> window(WidgetTester tester,
      {bool negative = false, int photos = 3, Size size = const Size(1400, 900), AppSettings? settings}) async {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final editor = EditorModel(catalogue, settings: settings ?? AppSettings.memory());
    for (var i = 0; i < photos; i++) {
      editor.documents.add(PhotoDocument(
          path: '/roll/$i.png', handle: i + 1, width: 600, height: 400,
          history: History(copyEdit(defaultEdit(catalogue))
            ..addAll({if (negative) 'negative': <String, dynamic>{'mode': 'negative'}}))));
    }
    editor
      ..activeIndex = 0
      ..startup.value = StartupState.ready;
    await tester.pumpWidget(FotufilmApp(editor: editor));
    await tester.pumpAndSettle();
    return editor;
  }

  Future<void> rest(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
  }

  Future<void> tab(WidgetTester tester, {bool shift = false}) async {
    if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await rest(tester);
  }

  double picture(WidgetTester tester) => tester.getSize(find.byType(EditorViewer)).width;

  testWidgets('Tab leaves the picture alone in the window, and brings the panels back',
      (tester) async {
    final editor = await window(tester, negative: true);
    final beside = picture(tester);
    expect(find.byType(LibraryFolders), findsOneWidget);
    expect(find.byType(PhotoStrip), findsOneWidget);
    await tab(tester);
    expect(editor.panelsHidden, isTrue);
    expect(picture(tester), 1400);
    for (final panel in [LibraryFolders, EditorInspector, PhotoStrip]) {
      expect(find.byType(panel), findsNothing, reason: '$panel');
    }
    await tab(tester);
    expect(picture(tester), beside);
    expect(find.byType(LibraryFolders), findsOneWidget);
    expect(find.byType(EditorInspector), findsOneWidget);
    expect(find.byType(PhotoStrip), findsOneWidget);
  });

  testWidgets('a panel that was closed is still closed after', (tester) async {
    final editor = await window(tester);
    editor.layout.toggleInspector();
    editor.toggleStrip();
    await rest(tester);
    expect(picture(tester), 1400 - Metrics.railWidth);
    await tab(tester);
    expect(picture(tester), 1400, reason: 'the rail goes too');
    await tab(tester);
    expect(picture(tester), 1400 - Metrics.railWidth);
    expect(find.byType(PhotoStrip), findsNothing);
  });

  testWidgets('asking for one panel brings them back with it open', (tester) async {
    final editor = await window(tester);
    final commands = EditorCommands.shown!;
    for (final (id, open) in [
      ('inspector', () => editor.inspectorShown),
      ('photoStrip', () => editor.stripShown),
      ('filmList', () => editor.filmsShown),
      ('panel:crop', () => editor.crop.showing && editor.inspectorShown),
    ]) {
      editor.setPanelsHidden(true);
      await rest(tester);
      expect(commands.state().title('hidePanels', ''), 'Show Panels');
      expect(commands.state().isChecked(id), isFalse, reason: id);
      expect(commands.run(id), isTrue, reason: id);
      await rest(tester);
      expect(editor.panelsHidden, isFalse, reason: id);
      expect(open(), isTrue, reason: id);
      // The film list's dropdown takes the keys while it is open.
      if (id == 'filmList') editor.layout.toggleFilms();
      await rest(tester);
    }
  });

  testWidgets('the crop goes on with the panels away, and applying it leaves them away',
      (tester) async {
    final editor = await window(tester);
    editor.setPanel(Panel.crop);
    await rest(tester);
    await tab(tester);
    expect(editor.crop.showing, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await rest(tester);
    expect(editor.crop.showing, isFalse);
    expect(editor.panelsHidden, isTrue);
  });

  testWidgets('films kept in the sidebar go too', (tester) async {
    final editor = await window(tester);
    editor.setFilmsBeside(true);
    await rest(tester);
    expect(find.byType(FilmLibrary), findsOneWidget);
    await tab(tester);
    expect(find.byType(FilmLibrary), findsNothing);
    expect(picture(tester), 1400);
    await tab(tester);
    expect(find.byType(FilmLibrary), findsOneWidget);
  });

  testWidgets('among the controls Tab goes from one to the next', (tester) async {
    final editor = await window(tester);
    FocusNode at() => FocusManager.instance.primaryFocus!;
    final picture = at();
    final back = <FocusNode>[];
    for (var i = 0; i < 4; i++) {
      await tab(tester, shift: true);
      back.add(at());
    }
    expect(back, isNot(contains(picture)));
    for (final control in back.reversed.skip(1)) {
      await tab(tester);
      expect(at(), control);
    }
    expect(editor.panelsHidden, isFalse);
    // A click gives the keys back to the picture, and Tab with them.
    await tester.tapAt(tester.getCenter(find.byType(EditorViewer)));
    await rest(tester);
    await tab(tester);
    expect(editor.panelsHidden, isTrue);
  });

  testWidgets('the library and an empty window keep Tab', (tester) async {
    final editor = await window(tester);
    editor.library.setOpen(true);
    await rest(tester);
    await tab(tester);
    expect(editor.panelsHidden, isFalse);
    expect(EditorCommands.shown!.state().isEnabled('hidePanels'), isFalse);
    await window(tester, photos: 0);
    expect(EditorCommands.shown!.state().isEnabled('hidePanels'), isFalse);
  });

  testWidgets('the strip stays hidden at the next visit, and comes back at the shown photo',
      (tester) async {
    final settings = AppSettings.memory();
    var editor = await window(tester, photos: 60, settings: settings);
    editor.toggleStrip();
    await rest(tester);
    expect(find.byType(PhotoStrip), findsNothing);
    expect(find.byType(EditorInspector), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    editor = await window(tester, photos: 60, settings: settings);
    expect(find.byType(PhotoStrip), findsNothing);
    editor.selectDocument(50);
    await rest(tester);
    editor.toggleStrip();
    await rest(tester);
    final list = tester.state<ScrollableState>(
        find.descendant(of: find.byType(PhotoStrip), matching: find.byType(Scrollable)).first);
    expect(list.position.pixels, greaterThan(0));
  });

  testWidgets('More has both, for the desktops without a menu bar',
      variant: TargetPlatformVariant.only(TargetPlatform.linux), (tester) async {
    final editor = await window(tester);
    Future<void> choose(String item) async {
      showMoreOptions(moreOptionsKey.currentContext!, EditorCommands.shown!);
      await rest(tester);
      await tester.tap(find.text(item));
      await rest(tester);
    }

    await choose('Photo Strip');
    expect(editor.stripShown, isFalse);
    await choose('Hide Panels');
    expect(editor.panelsHidden, isTrue);
    await choose('Show Panels');
    expect(editor.panelsHidden, isFalse);
  });

  testWidgets('a narrow window’s dock and rail go too', (tester) async {
    final editor = await window(tester, size: const Size(700, 900));
    editor.layout.choosePanel(Panel.light);
    await rest(tester);
    expect(find.byType(EditorInspector), findsOneWidget);
    await tab(tester);
    expect(find.byType(EditorInspector), findsNothing);
    expect(find.byType(CompactRail), findsNothing);
    await tab(tester);
    expect(find.byType(EditorInspector), findsOneWidget);
    expect(find.byType(CompactRail), findsOneWidget);
  });
}
