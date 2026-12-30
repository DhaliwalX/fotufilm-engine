// The library's desk: the rows, months and piles its prints lie in, how it is zoomed and opened,
// and settings pasted onto its photos.
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/desk.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/host_thumbnails.dart';
import 'package:fotufilm_flutter/model/library_model.dart';
import 'package:fotufilm_flutter/model/photo_shapes.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/library/desk_view.dart';
import 'package:fotufilm_flutter/ui/workspace/library/library_bar.dart';
import 'package:fotufilm_flutter/ui/workspace/library/photo_library_view.dart';
import 'package:fotufilm_flutter/ui/workspace/picture.dart';
import 'package:material_ui/material_ui.dart' show Material, MaterialApp;

class _Engine implements EngineConnection {
  @override
  Future<EngineReply> call(String method,
          [Map<String, dynamic> params = const {}, Uint8List? payload]) async =>
      EngineReply(switch (method) {
        'fileIdentities' => <String, dynamic>{
            'identities': [for (final p in params['paths'] as List) 'id:$p'],
          },
        _ => <String, dynamic>{},
      }, null);

  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) => call(method, params);
  @override
  Map<String, dynamic> get capabilities => const {};
  @override
  int? get address => null;
  @override
  bool get picturesAreDisplayP3 => true;
  @override
  bool get opensPaths => true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// An engine whose thumbnails come when they are let go.
class _Thumbnails extends _Engine {
  final drawing = <(String, int, Completer<EngineReply>)>[];

  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) {
    final done = Completer<EngineReply>();
    drawing.add((params['path'] as String, params['maxEdge'] as int, done));
    return done.future;
  }

  List<(String, int)> get now => [for (final (path, edge, _) in drawing) (path, edge)];

  void finish(int i) => drawing.removeAt(i).$3.complete(EngineReply(<String, dynamic>{
        'width': 3, 'height': 2, //
        'payloads': {'thumbnail': [0, 24]},
      }, Uint8List(24)));
}

int _on(int year, int month, int day) => DateTime(year, month, day, 12).millisecondsSinceEpoch;

LibraryPhoto _photo(String path, int modified, {String folder = 'f', bool negative = false}) =>
    LibraryPhoto(
        folderId: folder, root: '/$folder', path: path, size: 1, modified: modified, negative: negative);

DeskPile _pile(int i) => DeskPile(folderId: 'p$i', path: '', name: 'Roll $i', count: 3);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('rows', () {
    test('fill the width at about the height asked for, and the last is not stretched', () {
      final shapes = [for (var i = 0; i < 40; i++) const [1.5, .67, 1.33, 1.0, 2.4][i % 5]];
      final places = arrangePrints(shapes, width: 1200, target: 190, border: 7, gap: 16);
      expect(places, hasLength(40));
      final rows = <double, List<Rect>>{};
      for (final place in places) {
        (rows[place.top] ??= []).add(place);
      }
      expect(rows.length, greaterThan(3));
      final last = rows.keys.last;
      rows.forEach((top, row) {
        expect(row.first.left, 0);
        expect({for (final r in row) r.height}, hasLength(1));
        for (final (i, r) in row.indexed.skip(1)) {
          expect(r.left - row[i - 1].right, closeTo(16, 1.01));
        }
        if (top != last) {
          expect(row.last.right, 1200);
          expect(row.first.height, inInclusiveRange(140, 270));
        } else {
          expect(row.first.height, lessThanOrEqualTo(190 * 1.2 + 15));
        }
      });
    });

    test('one print wider than the desk is made to fit', () {
      final place = arrangePrints([3.2], width: 300, target: 190, border: 7).single;
      expect(place.width, 300);
      expect(place.height, lessThan(190));
      expect(arrangePrints([1.5], width: 10, target: 190, border: 7), [Rect.zero]);
    });
  });

  test('photos lie under their months, or years, only in the order of their dates', () {
    final photos = [
      _photo('a.jpg', _on(2026, 12, 20)), _photo('b.jpg', _on(2026, 12, 2)),
      _photo('c.jpg', _on(2026, 1, 9)), _photo('d.jpg', _on(2025, 12, 9)), //
    ];
    List<(String?, int)> under(String sort, {bool byYear = false}) => [
          for (final s in deskStretches(photos, sort, byYear: byYear)) (s.title, s.photos.length),
        ];
    expect(under('newest'), [('December 2026', 2), ('January 2026', 1), ('December 2025', 1)]);
    expect(under('newest', byYear: true), [('2026', 3), ('2025', 1)]);
    expect(under('name'), [(null, 4)]);
    expect(deskDates(photos), 'December 2025 – December 2026');
    expect(deskDates(photos.take(2)), 'December 2026');
    expect(deskDates(photos.take(1)), 'December 20, 2026');
  });

  test('a pile shows the newest photo in it or below it', () {
    final newest = newestPhotos([
      _photo('a.jpg', 5), _photo('roll/b.jpg', 7), _photo('roll/deep/c.jpg', 9), //
    ]);
    expect(newest['']!.path, 'roll/deep/c.jpg');
    expect(newest['roll']!.path, 'roll/deep/c.jpg');
  });

  group('the layout', () {
    final photos = [
      for (var i = 0; i < 60; i++) _photo('$i.jpg', _on(2026, 12 - i ~/ 20, 28 - i % 20)),
    ];
    DeskLayout lay({int piles = 3, bool all = false, double width = 1000, DeskSize size = DeskSize.medium}) =>
        DeskLayout(
            width: width,
            size: size,
            piles: [for (var i = 0; i < piles; i++) _pile(i)],
            allPiles: all,
            stretches: deskStretches(photos, 'newest', byYear: size.byYear),
            shapeOf: (_) => null);

    test('finds what is in view and what is at a point', () {
      final layout = lay();
      final (first, end) = layout.between(600, 1200);
      for (final (i, place) in layout.prints.indexed) {
        expect(i >= first && i < end, place.bottom > 600 && place.top < 1200, reason: 'print $i');
      }
      expect(layout.at(layout.prints[30].center), photos[30].key);
      expect(layout.at(layout.pilePlaces[1].center), pileKey('p1', ''));
      expect(layout.at(Offset(500, layout.headings.first.place.center.dy)), isNull);
      expect(layout.nearest(layout.prints[30].topLeft - const Offset(3, 3)), isNotNull);
    });

    test('says how many piles one row has no room for', () {
      final row = lay(piles: 20);
      expect(row.piles.length + row.hidden, 20);
      expect(row.hidden, greaterThan(0));
      expect(row.more!.top, row.pilePlaces.first.top);
      final all = lay(piles: 20, all: true);
      expect(all.piles, hasLength(20));
      expect(all.hidden, 0);
      expect(all.more, isNotNull);
      expect(lay().more, isNull);
    });

    test('arrow keys go along the piles into the prints, and up and down to what is nearest', () {
      final layout = lay();
      expect(layout.stepped(null, along: 1), photos.first.key);
      expect(layout.stepped(pileKey('p2', ''), along: 1), photos.first.key);
      expect(layout.stepped(photos.first.key, down: -1), pileKey('p0', ''));
      final below = layout.stepped(photos.first.key, down: 1)!;
      expect(layout.placeOf(below)!.left, layout.prints.first.left);
      expect(layout.placeOf(below)!.top, greaterThan(layout.prints.first.top));
      expect(layout.stepped(photos.last.key, along: 1), photos.last.key);
      expect(layout.stepped(photos.last.key, down: 1), photos.last.key);
      final page = layout.stepped(photos.first.key, down: 1, page: 700)!;
      expect(layout.placeOf(page)!.center.dy - layout.prints.first.center.dy, closeTo(700, 200));
    });
  });

  test('the sizes step from one to the next and end', () {
    expect(DeskSize.nearest(180), DeskSize.medium);
    expect(DeskSize.nearest(10), DeskSize.smallest);
    expect(DeskSize.medium.stepped(larger: true), DeskSize.large);
    expect(DeskSize.large.stepped(larger: true), isNull);
    expect(DeskSize.smallest.stepped(larger: false), isNull);
  });

  test('shapes are learnt, kept and forgotten with their folder', () {
    final settings = AppSettings.memory();
    final shapes = PhotoShapes(settings);
    var told = 0;
    shapes.addListener(() => told++);
    shapes
      ..learn('f/a.jpg', 640, 427)
      ..learn('f/a.jpg', 192, 128)
      ..learn('g/b.jpg', 427, 640)
      ..learn('g/c.jpg', 0, 0);
    expect(told, 2, reason: 'the same shape at another size is no news');
    expect(shapes.of('f/a.jpg'), closeTo(1.5, .002));
    expect(shapes.of('g/c.jpg'), isNull);
    shapes.keep();
    expect(PhotoShapes(settings).of('g/b.jpg'), closeTo(.667, .001));
    shapes.forgetFolder('g');
    expect(PhotoShapes(settings).of('g/b.jpg'), isNull);
    expect(PhotoShapes(settings).of('f/a.jpg'), isNotNull);
  });

  testWidgets('the cameras’ own small pictures are drawn first, and scans and movies hold none up',
      (tester) async {
    await tester.runAsync(() async {
      final engine = _Thumbnails(), thumbnails = HostThumbnails(() => engine);
      Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 20));
      void ask(String path, int edge) => thumbnails.request(path, maxEdge: edge);
      for (var i = 0; i < 8; i++) {
        ask('/f/$i.tif', 128);
      }
      await settle();
      expect(engine.now, [for (var i = 7; i > 3; i--) ('/f/$i.tif', 128)]);
      ask('/f/a.nef', 640);
      ask('/f/a.nef', 128);
      ask('/f/b.jpg', 128);
      ask('/f/c.nef', 128);
      await settle();
      expect(engine.now.skip(4), [('/f/c.nef', 128), ('/f/b.jpg', 128)]);
      // Asked for again, one waiting goes first; one being drawn is not drawn twice.
      thumbnails.hurry('/f/0.tif', 128);
      ask('/f/c.nef', 128);
      engine.finish(5);
      await settle();
      expect(engine.now.last, ('/f/a.nef', 128));
      expect(engine.now.where((d) => d.$1 == '/f/c.nef'), hasLength(1));
      engine.finish(0);
      await settle();
      expect(engine.now, contains(('/f/0.tif', 128)));
      expect(engine.now, isNot(contains(('/f/a.nef', 640))));
    });
  });

  group('the library', () {
    late Catalogue catalogue;
    setUpAll(() async {
      catalogue = await Catalogue.load();
      await IconLibrary.load();
      ColourConversion.enabled = false;
    });

    EditorModel makeEditor() {
      final editor = EditorModel(catalogue)
        ..engine = _Engine()
        ..stocks = [
          for (final id in ['gold200', 'portra400']) <String, dynamic>{'id': id, 'readsNegative': true},
        ];
      void add(String id, String name, List<LibraryPhoto> photos, {bool negative = false}) {
        editor.library.folders.add(
            LibraryFolder(id: id, path: '/$id', name: name, added: 1, negative: negative)
              ..status = 'ready'
              ..photos = photos);
      }

      add('japan', 'Japan', [
        for (var i = 0; i < 4; i++) _photo('$i.jpg', _on(2026, 12, 20 - i), folder: 'japan'),
        for (var i = 0; i < 6; i++) _photo('Osaka/$i.jpg', _on(2026, 11, 20 - i), folder: 'japan'),
      ]);
      add('home', 'Home', [
        for (var i = 0; i < 30; i++) _photo('h$i.jpg', _on(2025, 6, 28 - i % 25), folder: 'home'),
      ]);
      add('roll', 'Roll 3', negative: true, [
        for (var i = 0; i < 3; i++)
          _photo('n$i.jpg', _on(2026, 12, 6 + i), folder: 'roll', negative: true),
      ]);
      return editor;
    }

    Future<EditorModel> show(WidgetTester tester, {Size size = const Size(1400, 900)}) async {
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final editor = makeEditor();
      await tester.pumpWidget(MaterialApp(
        home: PaletteScope(
          palette: Palette.light,
          child: Material(child: PhotoLibraryView(editor: editor)),
        ),
      ));
      editor.library.setOpen(true);
      await tester.pumpAndSettle();
      return editor;
    }

    Finder desk() => find.byType(DeskView).first;
    DeskViewState state(WidgetTester tester) => tester.state<DeskViewState>(desk());
    DeskLayout layout(WidgetTester tester) => state(tester).layout;
    Offset at(WidgetTester tester, String key) =>
        tester.getTopLeft(desk()) + layout(tester).placeOf(key)!.center;

    testWidgets('photos lie by month with their folders as piles, and negatives on their own',
        (tester) async {
      await show(tester);
      expect([for (final h in layout(tester).headings) h.title],
          ['December 2026', 'November 2026', 'June 2025']);
      expect([for (final p in layout(tester).piles) p.name], ['Japan', 'Home']);
      await tester.tap(find.text('Negatives'));
      await tester.pumpAndSettle();
      expect([for (final p in layout(tester).piles) p.name], ['Roll 3']);
      expect(layout(tester).photos, hasLength(3));
      await tester.tap(find.text('Folders'));
      await tester.pumpAndSettle();
      expect(layout(tester).piles, hasLength(3));
      expect(layout(tester).photos, isEmpty);
    });

    testWidgets('a pile opens to its photos and subfolders, the others beside it, and is left again',
        (tester) async {
      await show(tester);
      await tester.tapAt(at(tester, pileKey('japan', '')));
      await tester.pumpAndSettle();
      expect(layout(tester).title, 'Japan');
      expect(layout(tester).photos, hasLength(10));
      expect([for (final p in layout(tester).piles) p.name], ['Osaka']);
      final aside = tester.state<DeskViewState>(find.byType(DeskView).last).layout;
      expect([for (final p in aside.piles) p.name], ['Home']);

      await tester.tapAt(at(tester, pileKey('japan', 'Osaka')));
      await tester.pumpAndSettle();
      expect(layout(tester).title, 'Osaka');
      expect(layout(tester).photos, hasLength(6));

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(layout(tester).title, 'Japan');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(layout(tester).title, isNull);
      expect(layout(tester).photos, hasLength(40));
    });

    testWidgets('a narrow window has no piles beside the open one', (tester) async {
      await show(tester, size: const Size(760, 800));
      await tester.tapAt(at(tester, pileKey('japan', '')));
      await tester.pumpAndSettle();
      expect(find.byType(DeskView), findsOneWidget);
    });

    testWidgets('chosen prints bring up the bar, which rates them', (tester) async {
      final editor = await show(tester);
      expect(find.byType(PickedBar).hitTestable(), findsNothing);
      final photos = layout(tester).photos;
      await tester.tapAt(at(tester, photos[0].key));
      await tester.pumpAndSettle();
      expect(find.text('0.jpg'), findsOneWidget);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.tapAt(at(tester, photos[2].key));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(find.text('3 selected'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit4);
      expect([for (final p in photos.take(4)) ratingOf(editor.library.records, p.key)], [4, 4, 4, 0]);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('3 selected').hitTestable(), findsNothing);
    });

    testWidgets('a pinch goes from size to size about the print under it, and the size is kept',
        (tester) async {
      final editor = await show(tester);
      final started = tester.widget<DeskView>(desk()).size;
      final held = layout(tester).photos[5].key;
      final before = at(tester, held);
      final fingers = await tester.createGesture(kind: PointerDeviceKind.trackpad);
      await fingers.panZoomStart(before);
      for (var i = 1; i <= 20; i++) {
        await fingers.panZoomUpdate(before, scale: 1 - .025 * i);
        await tester.pump(const Duration(milliseconds: 16));
      }
      await fingers.panZoomEnd();
      await tester.pumpAndSettle();
      final now = tester.widget<DeskView>(desk()).size;
      expect(now.points, lessThan(started.points));
      expect(DeskSize.nearest(editor.settings.get<num>('library.tileSize')!), now);

      // A pinch too small to reach the next size goes back.
      final back = await tester.createGesture(kind: PointerDeviceKind.trackpad);
      await back.panZoomStart(before);
      for (var i = 1; i <= 8; i++) {
        await back.panZoomUpdate(before, scale: 1 - .012 * i);
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pump(const Duration(milliseconds: 200));
      await back.panZoomEnd();
      await tester.pumpAndSettle();
      expect(tester.widget<DeskView>(desk()).size, now);
    });

    testWidgets('the keys and Command with the wheel zoom, and stop at the ends', (tester) async {
      await show(tester);
      DeskSize size() => tester.widget<DeskView>(desk()).size;
      await tester.tapAt(at(tester, layout(tester).photos.first.key));
      await tester.pumpAndSettle();
      for (var i = 0; i < 6; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.minus);
        await tester.pumpAndSettle();
      }
      expect(size(), DeskSize.smallest);
      expect([for (final h in layout(tester).headings) h.title], ['2026', '2025']);
      await tester.sendKeyEvent(LogicalKeyboardKey.equal);
      await tester.pumpAndSettle();
      expect(size(), DeskSize.smaller);

      final wheel = TestPointer(9, PointerDeviceKind.mouse);
      final point = tester.getCenter(desk());
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendEventToBinding(wheel.hover(point));
      for (var i = 0; i < 3; i++) {
        await tester.sendEventToBinding(wheel.scroll(const Offset(0, -80)));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(size().index, greaterThan(DeskSize.smaller.index));
    });

    testWidgets('search narrows the prints and says when there are none', (tester) async {
      await show(tester);
      await tester.enterText(find.byType(EditableText).first, 'osaka');
      await tester.pumpAndSettle();
      expect(layout(tester).photos, hasLength(6));
      await tester.enterText(find.byType(EditableText).first, 'nothing like it');
      await tester.pumpAndSettle();
      expect(layout(tester).photos, isEmpty);
    });

    test('settings are pasted onto photos that are open and ones that are not', () async {
      final editor = makeEditor();
      editor.settings.set('library.folders', [for (final f in editor.library.folders) f.toJson()]);
      final photos = editor.library.folders.first.photos;
      final source = PhotoDocument(
          path: '/elsewhere.jpg', handle: 1, width: 600, height: 400, identity: 'id:/elsewhere.jpg',
          history: History(defaultEdit(catalogue)
            ..['stock'] = 'gold200'
            ..['params'] = {...(defaultEdit(catalogue)['params'] as Map), 'ev': 1.25}));
      final open = PhotoDocument(
          path: photos[0].file, handle: 2, width: 600, height: 400, identity: 'id:${photos[0].file}',
          history: History(defaultEdit(catalogue)));
      editor.documents.addAll([source, open]);
      editor.activeIndex = 0;
      editor.presets.copy(editor.presets.sections);
      await editor.library.pasteSettings([photos[0], photos[1]]);

      expect(open.edit['stock'], 'gold200');
      expect((open.edit['params'] as Map)['ev'], 1.25);
      final kept = editor.keptEdits.startingEdit('id:${photos[1].file}', null, quiet: true).edit;
      expect(kept['stock'], 'gold200');
      expect((kept['params'] as Map)['ev'], 1.25);
      expect(editor.library.records[photos[1].key]?['edit'], true);
      expect(editor.library.error, isNull);
    });
  });
}
