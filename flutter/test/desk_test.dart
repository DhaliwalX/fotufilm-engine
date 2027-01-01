// The library's desk: the rows and months its prints lie in, how it is zoomed, the folders and a
// photo's information at its sides, and settings pasted onto its photos.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/app/commands.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/desk.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/host_thumbnails.dart';
import 'package:fotufilm_flutter/model/library_model.dart';
import 'package:fotufilm_flutter/model/photo_captures.dart';
import 'package:fotufilm_flutter/model/photo_info.dart';
import 'package:fotufilm_flutter/model/photo_shapes.dart';
import 'package:fotufilm_flutter/ui/kit/buttons.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/kit/menu.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/library/desk_pictures.dart';
import 'package:fotufilm_flutter/ui/workspace/library/desk_view.dart';
import 'package:fotufilm_flutter/ui/workspace/library/library_bar.dart';
import 'package:fotufilm_flutter/ui/workspace/library/library_folders.dart';
import 'package:fotufilm_flutter/ui/workspace/library/library_settings.dart';
import 'package:fotufilm_flutter/ui/workspace/library/photo_info_panel.dart';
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
        'photoInfo' => <String, dynamic>{
            'width': 6048, 'height': 4024, 'taken': '2026:12:14 15:41:02', //
            'capture': {'make': 'NIKON', 'model': 'NIKON Z5_2', 'iso': 400, 'fNumber': 2.8},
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

  test('a photo’s facts are said in full, and what its file leaves out is not', () {
    final photo = LibraryPhoto(
        folderId: 'f', root: '/f', path: 'a.nef', size: 28400000, modified: _on(2026, 12, 20));
    expect(photoFacts(photo, null), [
      ('File Date', 'December 20, 2026 at 12:00 PM'), ('Kind', 'NEF camera RAW'), //
      ('File Size', '28.4 MB'),
    ]);
    final info = PhotoInfo.fromJson({
      'width': 6048, 'height': 4024, 'taken': '2026:12:14 00:05:02', 'colorProfile': 'Adobe RGB (1998)', //
    });
    expect(photoFacts(photo, info), [
      ('Taken', 'December 14, 2026 at 12:05 AM'), ('Dimensions', '6048 × 4024'), //
      ('Resolution', '24.3 MP'), ('Kind', 'NEF camera RAW'),
      ('File Size', '28.4 MB'),
    ]);
    expect(photoFacts(_photo('a.jpg', 0), info), contains(('Color', 'Adobe RGB (1998)')));
    final movie = LibraryPhoto(folderId: 'f', root: '/f', path: 'b.mov', size: 1240000000, modified: 0);
    final facts = photoFacts(movie, const PhotoInfo(duration: 3849.2, frameRate: 23.976));
    expect(facts.skip(1), [
      ('Length', '1:04:09'), ('Frame Rate', '23.98 fps'), ('Kind', 'MOV'), ('File Size', '1.24 GB'), //
    ]);
    expect(PhotoInfo.fromJson({'taken': '0000:00:00 00:00:00'}).taken, isNull);
  });

  test('a folder is told by the newest photo in it or below it', () {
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
    DeskLayout lay({DeskSize size = DeskSize.medium}) => DeskLayout(
            width: 1000,
            size: size,
            stretches: deskStretches(photos, 'newest', byYear: size.byYear),
            shapeOf: (_) => null);

    test('finds what is in view and what is at a point', () {
      final layout = lay();
      final (first, end) = layout.between(600, 1200);
      for (final (i, place) in layout.prints.indexed) {
        expect(i >= first && i < end, place.bottom > 600 && place.top < 1200, reason: 'print $i');
      }
      expect(layout.at(layout.prints[30].center), photos[30].key);
      expect(layout.at(Offset(500, layout.headings.first.place.center.dy)), isNull);
      expect(layout.nearest(layout.prints[30].topLeft - const Offset(3, 3)), isNotNull);
    });

    test('arrow keys go along the prints, and up and down to what is nearest', () {
      final layout = lay();
      expect(layout.stepped(null, along: 1), photos.first.key);
      expect(layout.stepped(photos.first.key, along: 1), photos[1].key);
      expect(layout.stepped(photos.first.key, down: -1), photos.first.key);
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
      Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 150));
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

  testWidgets('prints in view with nothing to show are drawn before sharper ones', (tester) async {
    await tester.runAsync(() async {
      final engine = _Thumbnails();
      final editor = EditorModel(await Catalogue.load())..engine = engine;
      final pictures = DeskPictures(editor.library, beside: true);
      addTearDown(pictures.dispose);
      pictures.want([
        for (final name in ['a.nef', 'b.nef', 'c.nef', 'd.nef', 'e.tif', 'f.mov', 'below.tif'])
          (_photo(name, 1), 480),
      ], inView: 6);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(engine.now, [
        for (final name in ['a', 'b', 'c', 'd']) ('/f/$name.nef', 128), // the cameras' own
        ('/f/e.tif', 480), ('/f/f.mov', 480),
      ]);
    });
  });

  test('a print asks for the least picture that looks sharp on it', () {
    expect([for (final px in [59.0, 150.0, 190.0, 200.0, 350.0, 540.0, 900.0, 3000.0]) DeskPictures.edgeFor(px)],
        [128, 128, 160, 480, 480, 640, 1024, 1024]);
  });

  group('the library', () {
    late Catalogue catalogue;
    setUpAll(() async {
      catalogue = await Catalogue.load();
      await IconLibrary.load();
      ColourConversion.enabled = false;
      // In the app's own type: the tests' is twice as wide.
      await (FontLoader('Satoshi')..addFont(rootBundle.load('assets/generated/fonts/Satoshi-Regular.otf')))
          .load();
    });

    EditorModel makeEditor() {
      final editor = EditorModel(catalogue)
        ..engine = _Engine()
        ..stocks = [
          for (final id in ['gold200', 'portra400'])
            <String, dynamic>{'id': id, 'name': id, 'readsNegative': true},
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
      // Nothing is read from these folders, which would turn a ring at each for ever.
      for (final folder in editor.library.folders) {
        folder.status = 'ready';
      }
      await tester.pumpAndSettle();
      return editor;
    }

    Finder desk() => find.byType(DeskView).first;
    DeskViewState state(WidgetTester tester) => tester.state<DeskViewState>(desk());
    DeskLayout layout(WidgetTester tester) => state(tester).layout;
    Offset at(WidgetTester tester, String key) =>
        tester.getTopLeft(desk()) +
        layout(tester).placeOf(key)!.center -
        Offset(0, tester.state<ScrollableState>(
            find.descendant(of: desk(), matching: find.byType(Scrollable))).position.pixels);

    double room(WidgetTester tester) => tester.getSize(desk()).width;

    testWidgets('the sidebar chooses the photos, the negatives, a folder and its subfolders',
        (tester) async {
      await show(tester);
      expect(layout(tester).title, isNull);
      expect([for (final h in layout(tester).headings) h.title],
          ['December 2026', 'November 2026', 'June 2025']);
      expect(find.text('Osaka'), findsNothing);
      await tester.tap(find.text('Negatives'));
      await tester.pumpAndSettle();
      expect(layout(tester).photos, hasLength(3));

      await tester.tap(find.text('Japan'));
      await tester.pumpAndSettle();
      expect(layout(tester).title, 'Japan');
      expect(layout(tester).photos, hasLength(10));
      await tester.tap(find.text('Osaka'));
      await tester.pumpAndSettle();
      expect(layout(tester).title, 'Osaka');
      expect(layout(tester).photos, hasLength(6));

      // The keyboard is the desk's again, and goes up a folder at a time.
      Future<void> up() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pumpAndSettle();
      }

      await up();
      expect(layout(tester).title, 'Japan');
      await up();
      expect(layout(tester).title, isNull);
      expect(layout(tester).photos, hasLength(40));
    });

    testWidgets('the filters choose RAW files and cameras, and stay open for more', (tester) async {
      final editor = await show(tester);
      editor.library.folders.first.photos = [
        ...editor.library.folders.first.photos,
        _photo('5.nef', _on(2026, 12, 2), folder: 'japan'),
      ];
      editor.library.dismissError();
      await tester.pumpAndSettle();
      expect(layout(tester).photos, hasLength(41));
      await tester.tap(find.bySemanticsLabel('Sort and filter'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('RAW only'));
      await tester.pumpAndSettle();
      expect([for (final p in layout(tester).photos) p.name], ['5.nef']);
      // The bar names what is on.
      final named = find.descendant(of: find.byType(LibraryBar), matching: find.text('RAW'));
      expect(named, findsOneWidget);
      // The cameras are counted among the photos the other filters leave.
      await tester.tap(find.text('Camera'));
      await tester.pumpAndSettle();
      expect(find.descendant(of: find.byType(MenuList), matching: find.text('1')), findsOneWidget);
      await tester.tap(find.text('Camera'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('RAW only'));
      await tester.tap(find.text('Camera'));
      await tester.pumpAndSettle();
      // Every photo the engine was asked about here is a Nikon's.
      await tester.tap(find.text('NIKON Z5_2'));
      await tester.pumpAndSettle();
      expect(find.text('41'), findsWidgets);
      expect(layout(tester).photos, hasLength(41));
      await tester.tap(find.text('Camera'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear Filters'));
      await tester.pumpAndSettle();
      expect(find.text('RAW only'), findsNothing);
      expect(layout(tester).photos, hasLength(41));
      expect(named, findsNothing);
    });

    testWidgets('the bar names the filters that are on, and a press takes one off', (tester) async {
      var filters = const LibraryFilters(minRating: 3, editedOnly: true, rawOnly: true, captures: {
        CaptureFacet.camera: {'NIKON Z5_2', 'Sony ILCE-7M3'},
        CaptureFacet.iso: {'ISO 101–400'},
      });
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Future<void> show(double width) async {
        tester.view.physicalSize = Size(width, 200);
        await tester.pumpWidget(MaterialApp(
          home: PaletteScope(
            palette: Palette.light,
            child: Material(
              child: Align(
                alignment: Alignment.topCenter,
                child: StatefulBuilder(
                  builder: (context, setState) => LibraryBar(
                    sidebar: true, onSidebar: () {}, imports: () => const [], sort: 'name', onSort: (_) {}, //
                    size: DeskSize.medium, photos: (_) => const [], onStep: ({required larger}) {},
                    filters: filters, onFilters: (f) => setState(() => filters = f),
                  ),
                ),
              ),
            ),
          ),
        ));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      await show(1200);
      for (final text in ['★★★+', 'Edited', 'RAW', '+2']) {
        expect(find.text(text), findsOneWidget);
      }
      await show(460);
      expect(find.text('+4'), findsOneWidget);
      await show(1200);
      await tester.tap(find.text('Edited'));
      await tester.pumpAndSettle();
      expect((filters.editedOnly, filters.rawOnly, filters.minRating), (false, true, 3));
      expect(find.text('Camera: 2'), findsOneWidget);
      expect(find.text('+1'), findsOneWidget);
      await tester.tap(find.text('Camera: 2'));
      await tester.pumpAndSettle();
      expect(find.text('ISO 101–400'), findsOneWidget);
      for (final text in ['RAW', '★★★+', 'ISO 101–400']) {
        await tester.tap(find.text(text));
        await tester.pumpAndSettle();
      }
      expect(filters.chosen, isFalse);
    });

    testWidgets('photos and negatives are imported from the bar and the sidebar', (tester) async {
      final editor = await show(tester);
      const items = ['Photo Folder…', 'Negatives Folder…', 'Negative Files…'];
      Future<void> opens(Finder button) async {
        await tester.tap(button);
        await tester.pumpAndSettle();
        for (final item in items) {
          expect(find.text(item), findsOneWidget);
        }
        await tester.tapAt(const Offset(700, 890));
        await tester.pumpAndSettle();
        expect(find.text(items.first), findsNothing);
      }

      await opens(find.text('Import'));
      await opens(find.descendant(
          of: find.byType(LibraryFolders),
          matching: find.byWidgetPredicate((w) => w is QuietButton && w.icon == 'plus')));
      // A narrow bar keeps the button without its name.
      tester.view.physicalSize = const Size(480, 900);
      await tester.pumpAndSettle();
      expect(find.text('Import'), findsNothing);
      expect(find.byWidgetPredicate((w) => w is QuietButton && w.icon == 'import'), findsOneWidget);
      tester.view.physicalSize = const Size(1400, 900);
      editor.library.folders.clear();
      editor.library.show(allNegatives);
      await tester.pumpAndSettle();
      expect(find.text('Import Negatives Folder'), findsOneWidget);
    });

    testWidgets('a folder open in the sidebar can be folded, and stays so', (tester) async {
      final editor = await show(tester);
      await tester.tap(find.text('Japan'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Hide subfolders'));
      await tester.pumpAndSettle();
      expect(find.text('Osaka'), findsNothing);
      editor.library.rate({layout(tester).photos.first.key}, 3);
      await tester.pumpAndSettle();
      expect(find.text('Osaka'), findsNothing);
    });

    testWidgets('the sidebar is hidden and shown, and lies over a narrow desk', (tester) async {
      final editor = await show(tester);
      expect(room(tester), 1400 - 250);
      await tester.tap(find.byWidgetPredicate((w) => w is QuietButton && w.icon == 'sidebar'));
      await tester.pump();
      final after = layout(tester);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      // The desk's edge keeps to the sidebar's, and the rows are laid out once for the whole way.
      expect(room(tester), inExclusiveRange(1150, 1400));
      expect(tester.getTopRight(find.byType(LibraryFolders)).dx,
          closeTo(tester.getTopLeft(desk()).dx, .5));
      expect(after.width, 1400);
      expect(layout(tester), same(after));
      await tester.pumpAndSettle();
      expect(room(tester), 1400);
      expect(find.text('Japan'), findsNothing);
      expect(editor.settings.get<bool>('library.sidebar'), false);

      tester.view.physicalSize = const Size(720, 700);
      await tester.pumpAndSettle();
      await tester.tap(find.byWidgetPredicate((w) => w is QuietButton && w.icon == 'sidebar'));
      await tester.pumpAndSettle();
      expect(room(tester), 720);
      await tester.tap(find.text('Home'));
      await tester.pumpAndSettle();
      expect(layout(tester).title, 'Home');
      expect(find.byType(LibraryFolders), findsNothing);
    });

    testWidgets('one click shows a photo’s information, and the photo keeps its place',
        (tester) async {
      await show(tester);
      final photos = layout(tester).photos;
      double top(String key) => at(tester, key).dy;
      final before = top(photos[5].key);
      await tester.tapAt(at(tester, photos[5].key));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(PhotoInfoPanel), findsNothing);
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
      expect(room(tester), 1400 - 250 - PhotoInfoPanel.width);
      expect(find.text('NIKON Z5_2'), findsOneWidget);
      expect(find.text('6048 × 4024'), findsOneWidget);
      expect(find.text('Japan › Osaka'), findsOneWidget);
      expect(top(photos[5].key), closeTo(before, 40));

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.tapAt(at(tester, photos[7].key));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(find.text('3 photos'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(PhotoInfoPanel), findsNothing);
      expect(room(tester), 1400 - 250);
    });

    testWidgets('a second click opens the photo first clicked, though the desk moved between',
        (tester) async {
      final editor = await show(tester);
      final photo = layout(tester).photos[5], point = at(tester, photo.key);
      await tester.tapAt(point);
      await tester.pump(const Duration(milliseconds: 310));
      await tester.pump(const Duration(milliseconds: 100));
      expect(state(tester).layout.width, 1400 - 250 - PhotoInfoPanel.width);
      expect(state(tester).layout.at(point - tester.getTopLeft(desk())), isNot(photo.key));
      await tester.tapAt(point);
      await tester.pump();
      // Opening it finds that this library is made up.
      expect(editor.library.error, '${photo.name} is no longer in its folder.');
    });

    testWidgets('its information hidden, a photo stays chosen', (tester) async {
      await show(tester, size: const Size(860, 700));
      await tester.tapAt(at(tester, layout(tester).photos[0].key));
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
      expect(find.byType(PhotoInfoPanel), findsOneWidget);
      expect(room(tester), 860 - 250);
      await tester.tap(find.byWidgetPredicate((w) => w is QuietButton && w.icon == 'close'));
      await tester.pumpAndSettle();
      expect(find.byType(PhotoInfoPanel), findsNothing);
      expect(find.byType(PickedBar).hitTestable(), findsOneWidget);
    });

    testWidgets('the bar stays between the folders and the information', (tester) async {
      for (final width in const [1400.0, 1380.0, 1240.0, 1100.0, 960.0]) {
        await show(tester, size: Size(width, 700));
        await tester.tapAt(at(tester, layout(tester).photos[0].key));
        await tester.pumpAndSettle();
        final bar = tester.getRect(find.descendant(
            of: find.byType(PickedBar), matching: find.byType(FittedBox)).first);
        expect(bar.left, greaterThanOrEqualTo(250), reason: '$width');
        expect(bar.right, lessThanOrEqualTo(width - PhotoInfoPanel.width), reason: '$width');
        expect(find.text('Open').hitTestable(), findsOneWidget, reason: '$width');
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('chosen prints bring up the bar, which rates them', (tester) async {
      final editor = await show(tester);
      expect(find.byType(PickedBar).hitTestable(), findsNothing);
      final photos = layout(tester).photos;
      await tester.tapAt(at(tester, photos[0].key));
      await tester.pumpAndSettle();
      expect(find.descendant(of: find.byType(PickedBar), matching: find.text('0.jpg')), findsOneWidget);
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

    testWidgets('P, X and U flag the chosen photos, and the keys go on where one leaves the view',
        (tester) async {
      final editor = await show(tester);
      final photos = [...layout(tester).photos];
      PhotoFlag flag(int i) => flagOf(editor.library.records, photos[i].key);
      await tester.tapAt(at(tester, photos[0].key));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      expect(flag(0), PhotoFlag.flagged);
      // All photos on show, it stays chosen.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyX);
      expect(flag(0), PhotoFlag.rejected);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyU);
      expect(editor.library.records[photos[0].key], isNull);

      await tester.tap(find.bySemanticsLabel('Sort and filter'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Unflagged'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      // One after another, each leaving the view as it is flagged.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await tester.pumpAndSettle();
      expect(find.descendant(of: find.byType(PickedBar), matching: find.text(photos[1].name)),
          findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyX);
      await tester.pumpAndSettle();
      expect([for (var i = 0; i < 3; i++) flag(i)],
          [PhotoFlag.flagged, PhotoFlag.rejected, PhotoFlag.unflagged]);
      expect(layout(tester).photos, hasLength(photos.length - 2));

      // The bar flags too, and takes a flag off again.
      await tester.tap(find.bySemanticsLabel('Remove Unflagged'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Reject (X)'));
      await tester.pumpAndSettle();
      expect(flag(2), PhotoFlag.rejected);
      await tester.tap(find.bySemanticsLabel('Reject (X)'));
      await tester.pumpAndSettle();
      expect(flag(2), PhotoFlag.unflagged);
    });

    testWidgets('a chosen photo the filters hide is left as it is', (tester) async {
      final editor = await show(tester);
      final photo = layout(tester).photos.first;
      await tester.tapAt(at(tester, photo.key));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText).first, 'osaka');
      await tester.pumpAndSettle();
      tester.widget<DeskView>(desk()).focusNode!.requestFocus();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyX);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit3);
      expect(editor.library.records, isEmpty);
    });

    testWidgets('the bar for the chosen photos fits beside the folders at any width', (tester) async {
      // With every action a Mac has.
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await show(tester, size: const Size(1400, 700));
      await tester.tapAt(at(tester, layout(tester).photos.first.key));
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
      expect(find.text('Show in Finder'), findsOneWidget);
      for (var width = 1400.0; width >= 720; width -= 40) {
        tester.view.physicalSize = Size(width, 700);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '$width wide');
      }
      debugDefaultTargetPlatformOverride = null;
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

    Json editWith(double ev) => defaultEdit(catalogue)
      ..['stock'] = 'gold200'
      ..['params'] = {...(defaultEdit(catalogue)['params'] as Map), 'ev': ev};

    double evOf(EditorModel editor, LibraryPhoto photo) => ((editor.keptEdits
            .startingEdit('id:${photo.file}', null, quiet: true)
            .edit['params'] as Map)['ev'] as num)
        .toDouble();

    /// The dialogs' rows fit in the app's typeface, which is narrower than the tests' own.
    void narrowText(WidgetTester tester) {
      tester.platformDispatcher.textScaleFactorTestValue = .8;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    }

    testWidgets('a photo’s settings are copied from its menu without opening it', (tester) async {
      narrowText(tester);
      final editor = await show(tester);
      final photos = layout(tester).photos;
      editor.keptEdits.keepEdit('id:${photos[0].file}', editWith(1.25));
      await tester.tapAt(at(tester, photos[0].key), buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy Settings…').last);
      await tester.pumpAndSettle();
      expect(editor.presets.copied, isNull);
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      expect((editor.presets.copied!.edit['params'] as Map)['ev'], 1.25);
      expect(editor.presets.copied!.edit['stock'], 'gold200');
      expect(editor.documents, isEmpty);
      expect(editor.library.open, isTrue);
    });

    testWidgets('the Edit menu and its keys copy and paste settings on the picked photos',
        variant: const TargetPlatformVariant({TargetPlatform.macOS}), (tester) async {
      narrowText(tester);
      tester.view
        ..physicalSize = const Size(1400, 900)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final editor = makeEditor();
      editor.settings.set('library.folders', [for (final f in editor.library.folders) f.toJson()]);
      late BuildContext window;
      void none() {}
      final commands = EditorCommands(
        editor,
        CommandActions(
          open: none, export: none, savePreset: none, managePresets: none, importLooks: none, //
          copySettings: () =>
              copyLibrarySettings(window, editor, editor.library.picked.value.single),
          pasteInLibrary: () => pasteLibrarySettings(window, editor, editor.library.picked.value),
        ),
      );
      await tester.pumpWidget(MaterialApp(
        home: PaletteScope(
          palette: Palette.light,
          child: Builder(builder: (context) {
            window = context;
            return Focus(
              onKeyEvent: (_, event) => commands.handleKey(event),
              child: Material(child: PhotoLibraryView(editor: editor)),
            );
          }),
        ),
      ));
      editor.library.setOpen(true);
      for (final folder in editor.library.folders) {
        folder.status = 'ready';
      }
      await tester.pumpAndSettle();
      Future<void> press(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pumpAndSettle();
      }

      // With nothing picked there is nothing to copy from or paste onto.
      expect(commands.state().isEnabled('copySettings'), isFalse);
      final photos = layout(tester).photos;
      editor.keptEdits.keepEdit('id:${photos[0].file}', editWith(1.25));
      await tester.tapAt(at(tester, photos[0].key));
      await tester.pumpAndSettle();
      expect(commands.state().isEnabled('copySettings'), isTrue);
      expect(commands.state().isEnabled('pasteSettings'), isFalse);
      await press(LogicalKeyboardKey.keyC);
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();

      await tester.tapAt(at(tester, photos[1].key));
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.tapAt(at(tester, photos[2].key));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(commands.state().isEnabled('copySettings'), isFalse);
      expect(commands.state().title('pasteSettings', ''), 'Paste Settings to 2 Photos');
      await press(LogicalKeyboardKey.keyV);
      expect([for (final p in photos.take(4)) evOf(editor, p)], [1.25, 1.25, 1.25, 0]);

      // Edits a photo has already are asked about before they are replaced.
      editor.keptEdits.keepEdit('id:${photos[1].file}', editWith(-1));
      await press(LogicalKeyboardKey.keyV);
      expect(find.text('Paste settings onto 2 photos?'), findsOneWidget);
      expect(evOf(editor, photos[1]), -1);
      await tester.tap(find.text('Paste'));
      await tester.pumpAndSettle();
      expect(evOf(editor, photos[1]), 1.25);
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
