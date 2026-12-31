// The loaded film's card, a dropdown of the films and presets: the photograph shows the one
// pointed to, its own edit left as it is until one is chosen.
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/app/app.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/renderer.dart';
import 'package:fotufilm_flutter/model/startup.dart';
import 'package:fotufilm_flutter/ui/inspector/film_panel.dart';
import 'package:fotufilm_flutter/ui/inspector/inspector.dart';
import 'package:fotufilm_flutter/ui/kit/kit.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/film_library.dart';
import 'package:fotufilm_flutter/ui/workspace/viewer.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;

const _films = [('gold200', 'Kodak Gold 200'), ('hp5', 'HP5 Plus'), ('velvia50', 'Velvia 50')];

class _Engine implements EngineConnection {
  /// The films the shown picture was developed on, in turn, and those of the small ones.
  final shown = <String?>[], small = <String?>[];

  /// Holds a small picture until it is cancelled.
  Completer<void>? held;

  /// Holds the shown one until it is let go.
  Completer<void>? developing;

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    if (method == 'prepare') {
      return EngineReply({
        'stocks': [for (final (id, _) in _films) id],
        'catalogue': [
          for (final (id, name) in _films)
            {
              'id': id,
              'name': name,
              'nativeFormat': '35mm',
              'defaultMedium': 'screen',
              'available': const <String>[],
              'media': const [
                {'id': 'screen', 'name': 'Digital Reference'},
              ],
              'profile': const {'available': <String>[], 'media': {'screen': <String, dynamic>{}}},
            },
        ],
      }, null);
    }
    if (method != 'render') return EngineReply(<String, dynamic>{}, null);
    final film = (params['edit'] as Map)['stock'] as String?;
    if (params['maxEdge'] == 160) {
      if (held case final held?) {
        await held.future;
        throw const FotufilmCancelled();
      }
      small.add(film);
    } else {
      shown.add(film);
      await developing?.future;
    }
    return EngineReply(<String, dynamic>{'width': 600, 'height': 400}, null);
  }

  @override
  void cancel() {
    if (held case final held? when !held.isCompleted) held.complete();
    held = null;
  }

  @override
  Map<String, dynamic> get capabilities => const {};
  @override
  int? get address => null;
  @override
  bool get opensPaths => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
  });

  /// The Film & Lab stage over a photograph on `film`, beside 1000 points of it.
  Future<(EditorModel, _Engine)> show(WidgetTester tester, {String? film = 'gold200'}) async {
    tester.view
      ..physicalSize = const Size(1320, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final engine = _Engine();
    final editor = EditorModel(catalogue, settings: AppSettings.memory());
    await tester.runAsync(() => editor.loadStocks(engine));
    editor.renderer = Renderer(engine: engine, catalogue: catalogue, host: editor);
    editor.documents.add(PhotoDocument(
        path: '/a.png', handle: 1, width: 600, height: 400,
        history: History(copyEdit(defaultEdit(catalogue))..['stock'] = film)));
    editor
      ..activeIndex = 0
      ..layout.layOut(1320)
      ..setPanel(Panel.film);
    await tester.pumpWidget(MaterialApp(
      home: PaletteScope(
        palette: Palette.light,
        child: Align(
          alignment: Alignment.topRight,
          child: SizedBox(
            width: 320,
            child: ListenableBuilder(
              listenable: editor,
              builder: (context, _) => EditorInspector(editor: editor),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    return (editor, engine);
  }

  Finder row(String name) =>
      find.descendant(of: find.byType(StockRow), matching: find.text(name));

  Future<void> rest(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pumpAndSettle(const Duration(milliseconds: 120));
  }

  Future<TestGesture> pointer(WidgetTester tester) async {
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(10, 10));
    addTearDown(mouse.removePointer);
    return mouse;
  }

  testWidgets('the card opens the films under it, and a choice closes them', (tester) async {
    final (editor, _) = await show(tester);
    expect(find.byType(FilmLibrary), findsNothing);
    await tester.tap(find.byType(LoadedFilmCard));
    await rest(tester);
    expect(tester.getTopLeft(find.byType(FilmLibrary)).dy,
        greaterThanOrEqualTo(tester.getBottomLeft(find.byType(LoadedFilmCard)).dy - 20));
    // The film's settings stay where they are.
    expect(find.text('Film Format'), findsOneWidget);
    await tester.tap(row('Velvia 50'));
    await rest(tester);
    expect(editor.edit['stock'], 'velvia50');
    expect(editor.active!.history.past, hasLength(1));
    expect((find.byType(FilmLibrary).evaluate().length, editor.filmOpen), (0, false));

    // Normal takes the film out, and the card is all the stage has.
    await tester.tap(find.byType(LoadedFilmCard));
    await rest(tester);
    await tester.tap(row('Normal'));
    await rest(tester);
    expect(editor.edit['stock'], isNull);
    expect(find.text('Choose a Film…'), findsOneWidget);
    expect(find.text('Film Format'), findsNothing);
  });

  testWidgets('the photograph shows the film pointed to, and its own again after', (tester) async {
    final (editor, engine) = await show(tester);
    await tester.tap(find.byType(LoadedFilmCard));
    await rest(tester);
    final before = editor.active!.edit, mouse = await pointer(tester);
    engine.shown.clear();

    // On its way across the rows it develops none of them.
    await mouse.moveTo(tester.getCenter(row('Velvia 50')));
    await tester.pump(const Duration(milliseconds: 10));
    await mouse.moveTo(tester.getCenter(row('HP5 Plus')));
    await rest(tester);
    expect(engine.shown, ['hp5']);
    expect(editor.shownEdit(editor.active!)['stock'], 'hp5');
    expect(editor.active!.edit, same(before));
    expect(editor.active!.history.past, isEmpty);

    await mouse.moveTo(const Offset(10, 400));
    await rest(tester);
    expect(engine.shown, ['hp5', 'gold200']);

    // Closed with nothing chosen, and a film chosen as it is shown.
    await mouse.moveTo(tester.getCenter(row('Velvia 50')));
    await rest(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await rest(tester);
    expect(find.byType(FilmLibrary), findsNothing);
    expect(engine.shown, ['hp5', 'gold200', 'velvia50', 'gold200']);
    expect(editor.active!.edit, same(before));

    await tester.tap(find.byType(LoadedFilmCard));
    await rest(tester);
    await mouse.moveTo(tester.getCenter(row('Velvia 50')));
    await rest(tester);
    engine.shown.clear();
    await mouse.down(tester.getCenter(row('Velvia 50')));
    await mouse.up();
    await rest(tester);
    expect((editor.edit['stock'], editor.active!.history.past.length), ('velvia50', 1));
    // It is the picture already on show.
    expect(engine.shown.where((film) => film != 'velvia50'), isEmpty);
  });

  testWidgets('a press between two rows takes the one above', (tester) async {
    final (editor, _) = await show(tester);
    await tester.tap(find.byType(LoadedFilmCard));
    await rest(tester);
    final above = find.ancestor(of: row('Velvia 50'), matching: find.byType(StockRow));
    final edge = above.evaluate().isEmpty ? row('Velvia 50') : above;
    await tester.tapAt(tester.getRect(edge).bottomCenter + const Offset(0, .5));
    await rest(tester);
    expect(editor.edit['stock'], 'velvia50');
  });

  testWidgets('a ring turns on the film pointed to while it takes a moment', (tester) async {
    final (editor, engine) = await show(tester);
    await tester.tap(find.byType(LoadedFilmCard));
    await rest(tester);
    Finder ring([String? on]) {
      final turning = find.byKey(const ValueKey('film developing'));
      return on == null
          ? turning
          : find.descendant(
              of: find.ancestor(of: row(on), matching: find.byType(StockRow)), matching: turning);
    }

    Future<void> pass(int ms) async {
      for (var t = 0; t < ms; t += 20) {
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    // One that is there at once shows none.
    final mouse = await pointer(tester);
    await mouse.moveTo(tester.getCenter(row('HP5 Plus')));
    await pass(400);
    expect(ring(), findsNothing);

    engine.developing = Completer();
    await mouse.moveTo(tester.getCenter(row('Velvia 50')));
    await pass(100);
    expect(ring(), findsNothing);
    await pass(400);
    expect(ring('Velvia 50'), findsOneWidget);
    expect(ring(), findsOneWidget);

    // It goes with the pointer.
    await mouse.moveTo(tester.getCenter(row('HP5 Plus')));
    await pass(600);
    expect(ring('HP5 Plus'), findsOneWidget);
    expect(ring('Velvia 50'), findsNothing);
    engine.developing!.complete();
    engine.developing = null;
    await pass(1000);
    expect(ring(), findsNothing);
    expect(editor.shownEdit(editor.active!)['stock'], 'hp5');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await pass(1000);
  });

  testWidgets('the arrow keys go through the films, and Return takes one', (tester) async {
    final (editor, engine) = await show(tester);
    editor.layout.toggleFilms();
    await rest(tester);
    expect(find.byType(FilmLibrary), findsOneWidget);
    engine.shown.clear();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await rest(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await rest(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await rest(tester);
    expect(engine.shown, ['hp5', 'velvia50']);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await rest(tester);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await rest(tester);
    expect((editor.edit['stock'], editor.filmOpen), ('hp5', false));

    // What was typed finds one, and is gone the next time.
    editor.layout.toggleFilms();
    await rest(tester);
    await tester.enterText(find.byType(EditableText), 'velvia');
    await rest(tester);
    expect(find.byType(StockRow), findsOneWidget);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await rest(tester);
    expect(editor.edit['stock'], 'velvia50');
    editor.layout.toggleFilms();
    await rest(tester);
    expect(find.byType(StockRow), findsNWidgets(4));
  });

  testWidgets('a preset is shown before it is applied too', (tester) async {
    final (editor, engine) = await show(tester, film: 'velvia50');
    editor.presets.save('Slide', ['filmStock']);
    editor.chooseStock('gold200');
    editor.setPresetsTab(true);
    editor.layout.toggleFilms();
    await rest(tester);
    engine.shown.clear();
    final mouse = await pointer(tester), steps = editor.active!.history.past.length;
    await mouse.moveTo(tester.getCenter(row('Slide')));
    await rest(tester);
    expect(engine.shown, ['velvia50']);
    expect((editor.edit['stock'], editor.active!.history.past.length), ('gold200', steps));
    await tester.tap(row('Slide'));
    await rest(tester);
    expect((editor.edit['stock'], editor.filmOpen), ('velvia50', false));
  });

  testWidgets('another stage closes the films, and the photograph is on its own', (tester) async {
    final (editor, _) = await show(tester);
    editor.layout.toggleFilms();
    await rest(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await rest(tester);
    expect(editor.shownEdit(editor.active!)['stock'], 'hp5');
    editor.setPanel(Panel.print);
    await rest(tester);
    expect(find.byType(FilmLibrary), findsNothing);
    expect(editor.shownEdit(editor.active!), same(editor.active!.edit));
    expect(openOverlays.value, 0);
  });

  testWidgets('a film\'s small picture interrupted by a shown one develops after it',
      (tester) async {
    final (editor, engine) = await show(tester);
    engine.held = Completer();
    editor.layout.toggleFilms();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(engine.held, isNotNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await rest(tester);
    expect(engine.small.toSet(), {null, 'gold200', 'velvia50', 'hp5'});
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await rest(tester);
  });

  group('kept in the sidebar', () {
    /// The whole window over two photographs, on Gold 200 and without a film.
    Future<(EditorModel, _Engine)> window(WidgetTester tester) async {
      tester.view
        ..physicalSize = const Size(1400, 900)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final engine = _Engine();
      final editor = EditorModel(catalogue, settings: AppSettings.memory());
      await tester.runAsync(() => editor.loadStocks(engine));
      editor
        ..renderer = Renderer(engine: engine, catalogue: catalogue, host: editor)
        ..startup.value = StartupState.ready;
      await tester.pumpWidget(FotufilmApp(editor: editor));
      await rest(tester);
      for (final (i, film) in ['gold200', null].indexed) {
        editor.documents.add(PhotoDocument(
            path: '/$i.png', handle: i + 1, width: 600, height: 400,
            history: History(copyEdit(defaultEdit(catalogue))..['stock'] = film)));
      }
      editor
        ..selectDocument(0)
        ..setPanel(Panel.film);
      await rest(tester);
      return (editor, engine);
    }

    double left(WidgetTester tester) => tester.getTopLeft(find.byType(EditorViewer)).dx;
    final move = find.byWidgetPredicate(
        (w) => w is QuietButton && (w.tooltip == 'Keep in Sidebar' || w.tooltip == 'Move to Film & Lab'));

    testWidgets('the films move there and back, and it is remembered', (tester) async {
      final (editor, _) = await window(tester);
      expect(left(tester), 0);
      await tester.tap(find.byType(LoadedFilmCard));
      await rest(tester);
      await tester.tap(move);
      await tester.pump();
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(left(tester), inExclusiveRange(1, Metrics.foldersWidth), reason: 'it slides in');
      await rest(tester);
      expect(left(tester), Metrics.foldersWidth);
      expect(find.byType(FilmLibrary), findsOneWidget);
      expect(tester.getTopLeft(find.byType(FilmLibrary)).dx, 0);
      expect(editor.settings.get('filmsBeside'), isTrue);

      // Another stage leaves it, the card and the toolbar put it away, and a photograph chosen
      // has it too.
      editor.setPanel(Panel.print);
      await rest(tester);
      expect(left(tester), Metrics.foldersWidth);
      editor.setPanel(Panel.film);
      await rest(tester);
      await tester.tap(find.byType(LoadedFilmCard));
      await rest(tester);
      expect((left(tester), find.byType(FilmLibrary).evaluate().length), (0, 0));
      await tester.tap(find.byWidgetPredicate((w) => w is QuietButton && w.tooltip == 'Show Films'));
      await rest(tester);
      expect(left(tester), Metrics.foldersWidth);

      await tester.tap(move);
      await rest(tester);
      expect(left(tester), 0);
      expect(find.byType(FilmLibrary), findsOneWidget);
      expect((editor.filmsBeside, editor.panel, editor.filmsShown), (false, Panel.film, true));
      await tester.pump(const Duration(milliseconds: 200));
    });

    testWidgets('they show the film pointed to, and a choice leaves them open', (tester) async {
      final (editor, engine) = await window(tester);
      editor.setFilmsBeside(true);
      await rest(tester);
      final before = editor.active!.edit, mouse = await pointer(tester);
      engine.shown.clear();
      await mouse.moveTo(tester.getCenter(row('Velvia 50')));
      await rest(tester);
      expect(engine.shown, ['velvia50']);
      expect(editor.active!.edit, same(before));
      await mouse.moveTo(const Offset(700, 400));
      await rest(tester);
      expect(engine.shown, ['velvia50', 'gold200']);

      await mouse.moveTo(tester.getCenter(row('Velvia 50')));
      await rest(tester);
      await mouse.down(tester.getCenter(row('Velvia 50')));
      await mouse.up();
      await rest(tester);
      expect(editor.edit['stock'], 'velvia50');
      expect(find.byType(FilmLibrary), findsOneWidget);
      // Taken back with the pointer still there, the photograph is on the film it had.
      editor.undo();
      await rest(tester);
      expect(editor.shownEdit(editor.active!)['stock'], 'gold200');
    });

    testWidgets('a film tried on one photograph is not on it after another', (tester) async {
      final (editor, _) = await window(tester);
      editor.setFilmsBeside(true);
      await rest(tester);
      final mouse = await pointer(tester);
      await mouse.moveTo(tester.getCenter(row('Velvia 50')));
      await rest(tester);
      final first = editor.active!;
      expect(editor.shownEdit(first)['stock'], 'velvia50');
      editor.selectDocument(1);
      await rest(tester);
      editor.selectDocument(0);
      await rest(tester);
      expect(editor.shownEdit(first)['stock'], 'gold200');

      // Nor once the sidebar is put away under the pointer.
      await mouse.moveTo(tester.getCenter(row('HP5 Plus')));
      await rest(tester);
      editor.layout.toggleFilms();
      await rest(tester);
      expect(editor.shownEdit(first)['stock'], 'gold200');
      await tester.pump(const Duration(milliseconds: 200));
    });
  });
}
