// The viewport's motion: a pinch follows the view alone, the zoom commands glide, a magnified
// photograph follows a slider, and an opened photo's picture lands on its photograph.
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/engine/presenter.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/draft_pace.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/renderer.dart';
import 'package:fotufilm_flutter/model/startup.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/library/library_handoff.dart';
import 'package:fotufilm_flutter/ui/workspace/library/photo_library_view.dart';
import 'package:fotufilm_flutter/ui/workspace/picture.dart';
import 'package:fotufilm_flutter/ui/workspace/viewer.dart';
import 'package:material_ui/material_ui.dart' show Material, MaterialApp;

class _Engine implements EngineConnection {
  final requests = <Map<String, dynamic>>[];
  int _frame = 0;

  /// Develops answer once this is done.
  Future<void>? held;

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    if (method != 'render') return EngineReply(const {}, null);
    requests.add(params);
    await held;
    final edge = (params['maxEdge'] as int?) ?? 2400;
    return EngineReply({
      'width': edge,
      'height': edge * 2 ~/ 3,
      'elapsed': 3,
      'presented': {'frame': ++_frame, 'original': 0},
    }, null);
  }

  @override
  Map<String, dynamic> get capabilities => const {};
  @override
  int? get address => 1;
  @override
  bool get opensPaths => true;
  @override
  void cancel() {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  late ui.Image tile;

  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
    ColourConversion.enabled = false;
    tile = await createTestImage(width: 60, height: 40);
  });

  setUp(() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('fotufilm/presenter'), (call) async =>
        switch (call.method) {
          'attach' => {'layers': ['preview', 'detail']},
          'show' || 'stage' => {'width': 1, 'height': 1},
          _ => null,
        });
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (_) async => null);
  });

  PhotoDocument photo(String path, int handle, {int width = 2400, int height = 1600}) =>
      PhotoDocument(
          path: path, handle: handle, width: width, height: height,
          history: History(defaultEdit(catalogue)));

  Future<(EditorModel, _Engine)> open(PhotoDocument doc) async {
    final engine = _Engine();
    final presenter = await NativePresenter.attach(1);
    final editor = EditorModel(catalogue)
      ..startup.value = StartupState.ready
      ..engine = engine
      ..presenter = presenter;
    editor.renderer = Renderer(
        engine: engine, catalogue: catalogue, host: editor, presenter: presenter);
    editor.documents.add(doc);
    editor.activeIndex = 0;
    return (editor, engine);
  }

  Widget window(EditorModel editor,
          {double height = 600, bool still = false, double pixelRatio = 1}) => MediaQuery(
        data: MediaQueryData(
            size: const Size(800, 600), devicePixelRatio: pixelRatio, disableAnimations: still),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: PaletteScope(
            palette: Palette.light,
            child: Stack(children: [
              Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 800,
                  height: height,
                  child: ListenableBuilder(
                    listenable: editor,
                    builder: (context, _) =>
                        EditorViewer(editor: editor, onOpen: () {}, dropping: false),
                  ),
                ),
              ),
              Positioned.fill(child: LibraryHandoffLayer(editor: editor)),
            ]),
          ),
        ),
      );

  /// Until the view has settled, been developed for and gone quiet.
  Future<void> rest(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pumpAndSettle(const Duration(milliseconds: 150));
  }

  List<String> layers(WidgetTester tester) => [
        for (final w in tester.widgetList<PresentedLayer>(find.byType(PresentedLayer))) w.layer,
      ];

  testWidgets('a pinch moves the canvas without rebuilding the editor', (tester) async {
    final (editor, _) = await open(photo('/a.nef', 1));
    await tester.pumpWidget(window(editor));
    editor.renderer!.schedule();
    await tester.pumpAndSettle(const Duration(milliseconds: 150));

    editor.zoomAround(editor.displayZoom * 1.5, const Offset(400, 300));
    await tester.pump();
    var told = 0, moved = 0;
    editor
      ..addListener(() => told++)
      ..viewMoves.addListener(() => moved++);
    final before = tester.getSize(find.byType(PresentedLayer).first);
    for (var i = 0; i < 10; i++) {
      editor.zoomAround(editor.displayZoom * 1.02, const Offset(400, 300));
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(moved, 10);
    expect(told, 0);
    expect(tester.getSize(find.byType(PresentedLayer).first).width, greaterThan(before.width));
    // At rest everything else hears of it once, and the picture is developed for the view.
    await tester.pump(const Duration(milliseconds: 130));
    expect(told, greaterThan(0));
    await rest(tester);
  });

  testWidgets('a photograph slow to develop says so until it is on show', (tester) async {
    final (editor, engine) = await open(photo('/a.nef', 1));
    final develop = Completer<void>();
    engine.held = develop.future;
    final word = find.text('Developing a.nef…');
    await tester.pumpWidget(window(editor));
    editor.renderer!.schedule();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(word, findsNothing, reason: 'most are done by now');
    await tester.pump(const Duration(milliseconds: 400));
    expect(word, findsOneWidget);

    develop.complete();
    await rest(tester);
    expect(word, findsNothing);
    // From here on the photograph is there to look at while it develops again.
    final again = Completer<void>();
    engine.held = again.future;
    editor.renderer!.schedule();
    editor.tryEdit(copyEdit(editor.active!.edit)..['stock'] = 'velvia50');
    await tester.pump(const Duration(seconds: 1));
    expect(word, findsNothing);
    again.complete();
    await rest(tester);
  });

  testWidgets('a film pointed to shows smaller first where the whole picture takes a while',
      (tester) async {
    final (editor, engine) = await open(photo('/a.nef', 1, width: 6000, height: 4000));
    await tester.pumpWidget(window(editor));
    await rest(tester);
    Future<List<Object?>> edges(String? film) async {
      engine.requests.clear();
      editor.tryEdit(film == null ? null : (copyEdit(editor.active!.edit)..['stock'] = film));
      await rest(tester);
      return [for (final r in engine.requests) r['maxEdge']];
    }

    final small = await edges('velvia50');
    expect(small, hasLength(1));
    expect(small.single as int, lessThan(Renderer.glanceEdge));

    await tester.pumpWidget(window(editor, pixelRatio: 4));
    await edges(null);
    final large = await edges('velvia50');
    expect(large.first, Renderer.glanceEdge);
    expect(large.last as int, greaterThan(2000));
    expect(large, hasLength(2));
    await edges(null);
  });

  testWidgets('a zoom step glides, steps on from its end, and a hand takes it over', (tester) async {
    final (editor, _) = await open(photo('/a.nef', 1));
    await tester.pumpWidget(window(editor));
    await tester.pumpAndSettle();
    final from = editor.displayZoom;

    editor.zoomIn();
    expect(editor.displayZoom, from, reason: 'the first frame leaves from where it was');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(editor.displayZoom, allOf(greaterThan(from), lessThan(.5)));
    editor.zoomIn();
    await tester.pumpAndSettle();
    expect(editor.view.zoom, .75);

    editor.glideZoom(null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    editor.zoomAround(.6, const Offset(400, 300));
    await tester.pumpAndSettle();
    expect(editor.view.zoom, .6);

    editor.glideZoom(null);
    await tester.pumpAndSettle();
    expect(editor.view.zoom, isNull);
    await rest(tester);
  });

  testWidgets('the point a glide is around stays where it is', (tester) async {
    final (editor, _) = await open(photo('/a.nef', 1, width: 6000, height: 4000));
    await tester.pumpWidget(window(editor));
    await tester.pumpAndSettle();
    editor.setZoom(.5);
    const focal = Offset(500, 250);
    Offset under() {
      final rect = editor.view.photoRect(editor.photoSize);
      return Offset((focal.dx - rect.left) / rect.width, (focal.dy - rect.top) / rect.height);
    }

    final held = under();
    editor.glideZoom(2, focal: focal);
    await tester.pump();
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect((under() - held).distance, lessThan(.002));
    }
    await rest(tester);
  });

  testWidgets('with reduced motion a zoom step is there at once', (tester) async {
    final (editor, _) = await open(photo('/a.nef', 1));
    await tester.pumpWidget(window(editor, still: true));
    await tester.pump(const Duration(milliseconds: 200));
    editor.zoomIn();
    expect(editor.view.zoom, .5);
    await rest(tester);
  });

  testWidgets('a magnified photograph follows a slider, its older detail out of the way',
      (tester) async {
    final (editor, engine) = await open(photo('/a.nef', 1));
    await tester.pumpWidget(window(editor));
    editor.setZoom(1);
    await rest(tester);
    expect(layers(tester), ['preview', 'detail']);

    editor.setParam('ev', .5);
    await tester.pump();
    await tester.pump();
    expect(engine.requests.last['draft'], isTrue);
    expect(layers(tester), ['preview']);

    editor.endEdit();
    await rest(tester);
    expect(layers(tester), ['preview', 'detail']);
  });

  testWidgets('an opened photo lands on its photograph, nothing else showing behind it',
      (tester) async {
    final before = photo('/roll/before.nef', 1), opened = photo('/roll/opened.nef', 2);
    final (editor, _) = await open(before);
    await tester.pumpWidget(window(editor));
    editor.renderer!.schedule();
    await tester.pumpAndSettle(const Duration(milliseconds: 150));
    double shown() => tester
        .widget<Opacity>(
            find.ancestor(of: find.byType(PhotoCanvas), matching: find.byType(Opacity)).first)
        .opacity;
    expect(shown(), 1);

    editor.library.beginHandoff(LibraryHandoff(
        image: tile, rect: const Rect.fromLTWH(20, 20, 60, 40), path: opened.path));
    await tester.pump();
    expect(shown(), 0);
    // The strip takes room under the canvas before the photograph is developed, and the picture
    // comes round to it.
    final flying = find.byWidgetPredicate((w) => w is EnginePicture && w.fit == BoxFit.cover);
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(tester.getCenter(flying).dy, closeTo(300, 1));
    await tester.pumpWidget(window(editor, height: 500));
    var at = tester.getCenter(flying);
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      final next = tester.getCenter(flying);
      expect((next - at).distance, lessThan(12), reason: 'no jump at frame $i');
      at = next;
    }
    expect(at.dy, closeTo(250, 1));
    expect(shown(), 0, reason: 'the photograph shown before is not the one opened');
    expect(editor.library.handoff, isNotNull);

    opened.importPicture = tile;
    editor
      ..documents.add(opened)
      ..selectDocument(1);
    expect(shown(), 0);
    // Developed, it shows under the picture that landed on it.
    for (var i = 0; i < 40 && shown() == 0; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(shown(), 1);
    expect(editor.renderer!.showsDeveloped(opened), isTrue);
    expect(tester.getRect(flying), tester.getRect(find.byType(PresentedLayer).first));
    await tester.pumpAndSettle();
    expect(editor.library.handoff, isNull);
    expect(shown(), 1);
    await rest(tester);
  });

  testWidgets('what a slow opening says is over the picture from the library', (tester) async {
    final (editor, _) = await open(photo('/roll/before.nef', 1));
    await tester.pumpWidget(window(editor));
    editor.renderer!.schedule();
    await tester.pumpAndSettle(const Duration(milliseconds: 150));
    editor.status = 'Opening opened.nef…';
    editor.library.beginHandoff(LibraryHandoff(
        image: tile, rect: const Rect.fromLTWH(20, 20, 60, 40), path: '/roll/opened.nef'));
    await tester.pump();
    expect(find.text('Opening opened.nef…'), findsNothing, reason: 'most open at once');
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    final said = find.text('Opening opened.nef…');
    expect(said.hitTestable(), findsOneWidget);
    expect(find.ancestor(of: said, matching: find.byType(LibraryHandoffLayer)), findsOneWidget);
    // It goes on in the viewer once the picture is gone.
    editor.library.endHandoff();
    await tester.pump();
    expect(said.hitTestable(), findsOneWidget);
    expect(find.ancestor(of: said, matching: find.byType(LibraryHandoffLayer)), findsNothing);

    editor.library.beginHandoff(LibraryHandoff(
        image: tile, rect: const Rect.fromLTWH(20, 20, 60, 40), path: '/roll/opened.nef'));
    await tester.pump();
    editor.cancelImport();
    await rest(tester);
    expect(said, findsNothing);
    expect(editor.library.handoff, isNull, reason: 'no photograph is on its way to land under');
  });

  testWidgets('the closed library is not built again as the editor is', (tester) async {
    tester.view
      ..physicalSize = const Size(1400, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (editor, _) = await open(photo('/a.nef', 1));
    Widget view() => MaterialApp(
          home: PaletteScope(
            palette: Palette.light,
            child: Material(child: PhotoLibraryView(editor: editor)),
          ),
        );
    await tester.pumpWidget(view());
    editor.library.setOpen(true);
    await tester.pumpAndSettle();
    Widget content() => tester
        .widget<TickerMode>(find.descendant(
            of: find.byType(PhotoLibraryView), matching: find.byType(TickerMode)).first)
        .child;
    final opened = content();
    await tester.pumpWidget(view());
    expect(content(), isNot(same(opened)));

    editor.library.setOpen(false);
    await tester.pumpAndSettle();
    final closed = content();
    await tester.pumpWidget(view());
    expect(content(), same(closed));
    editor.library.setOpen(true);
    await tester.pumpAndSettle();
    expect(content(), isNot(same(closed)));
  });

  group('DraftPace', () {
    test('takes the largest size that keeps up, from the next drag', () {
      final pace = DraftPace(860);
      expect(pace.edge(6000, 4000), 860);
      // The first of a size is its scene's time.
      pace.note(860, 573, 60);
      pace.note(860, 573, 2.3);
      expect(pace.edge(6000, 4000), 860, reason: 'a drag never grows');
      pace.settle();
      expect(pace.edge(6000, 4000), 1800);
    });

    test('goes down within a drag when develops slow', () {
      final pace = DraftPace(860)
        ..note(860, 573, 3)
        ..note(860, 573, 3);
      expect(pace.edge(6000, 4000), greaterThan(860));
      for (var i = 0; i < 20; i++) {
        pace.note(1200, 800, 14);
      }
      expect(pace.edge(6000, 4000), 860);
    });
  });
}
