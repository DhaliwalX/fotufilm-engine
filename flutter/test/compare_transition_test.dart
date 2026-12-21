import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/engine/presenter.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/print_frame.dart';
import 'package:fotufilm_flutter/model/renderer.dart';
import 'package:fotufilm_flutter/model/startup.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/overlays.dart';
import 'package:fotufilm_flutter/ui/workspace/picture.dart';
import 'package:fotufilm_flutter/ui/workspace/viewer.dart';

Future<ui.Image> _solidImage(int width, int height, int r, int g, int b) async {
  final pixels = Uint8List(width * height * 4);
  for (var i = 0; i < pixels.length; i += 4) {
    pixels[i] = r;
    pixels[i + 1] = g;
    pixels[i + 2] = b;
    pixels[i + 3] = 255;
  }
  final descriptor = ui.ImageDescriptor.raw(
    await ui.ImmutableBuffer.fromUint8List(pixels),
    width: width,
    height: height,
    pixelFormat: ui.PixelFormat.rgba8888,
  );
  final codec = await descriptor.instantiateCodec();
  final frame = await codec.getNextFrame();
  codec.dispose();
  descriptor.dispose();
  return frame.image;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Catalogue catalogue;
  late ui.Image previewImg;
  late ui.Image originalImg;
  late ui.Image importImg;
  late ui.Image croppedPreviewImg;

  setUpAll(() async {
    catalogue = await Catalogue.load();
    ColourConversion.enabled = false;
    previewImg = await _solidImage(60, 40, 200, 120, 80);
    originalImg = await _solidImage(60, 40, 80, 120, 200);
    importImg = await _solidImage(60, 40, 100, 100, 100);
    croppedPreviewImg = await _solidImage(40, 40, 200, 100, 50);
  });

  EditorModel makeEditor() => EditorModel(catalogue)..startup.value = StartupState.ready;

  PhotoDocument makeDoc({int handle = 1, String path = '/a.png', int width = 600, int height = 400}) =>
      PhotoDocument(
        path: path,
        handle: handle,
        width: width,
        height: height,
        history: History(defaultEdit(catalogue)),
      );

  Widget wrapViewer(EditorModel editor, {bool disableAnimations = false}) {
    return MediaQuery(
      data: MediaQueryData(
        size: const Size(800, 600),
        devicePixelRatio: 1,
        disableAnimations: disableAnimations,
      ),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: PaletteScope(
          palette: Palette.light,
          child: SizedBox(
            width: 800,
            height: 600,
            child: ListenableBuilder(
              listenable: editor,
              builder: (context, _) => EditorViewer(
                editor: editor,
                onOpen: () {},
                dropping: false,
              ),
            ),
          ),
        ),
      ),
    );
  }

  group('mouse hold to compare gestures', () {
    testWidgets('quick click and double-click to zoom do not flash comparing', (tester) async {
      final editor = makeEditor();
      final doc = makeDoc();
      doc.previewImage = previewImg;
      doc.originalImage = originalImg;
      editor.documents.add(doc);
      editor.activeIndex = 0;
      editor.updateViewer(const Size(800, 600), 1);

      await tester.pumpWidget(wrapViewer(editor));
      await tester.pump();

      final center = tester.getCenter(find.byType(PhotoCanvas));
      // Quick click (50 ms) must not enter comparing.
      final click = await tester.startGesture(center, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 50));
      expect(editor.comparing, isFalse);
      await click.up();
      await tester.pump(const Duration(milliseconds: 250));
      expect(editor.comparing, isFalse);

      // Double-click zooms in without flashing comparing.
      final first = await tester.startGesture(center, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 40));
      await first.up();
      await tester.pump(const Duration(milliseconds: 50));
      final second = await tester.startGesture(center, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 40));
      await second.up();
      expect(editor.comparing, isFalse);
      // It glides there.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(editor.zoomed, isTrue);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 150));
      expect(editor.view.zoom, 1);
      expect(editor.comparing, isFalse);
    });

    testWidgets('holding mouse enters comparing smoothly and tolerates slight drift on fitted photo',
        (tester) async {
      final editor = makeEditor();
      final doc = makeDoc();
      doc.previewImage = previewImg;
      doc.originalImage = originalImg;
      editor.documents.add(doc);
      editor.activeIndex = 0;
      editor.updateViewer(const Size(800, 600), 1);

      await tester.pumpWidget(wrapViewer(editor));
      await tester.pump();

      final center = tester.getCenter(find.byType(PhotoCanvas));
      final hold = await tester.startGesture(center, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 110));
      expect(editor.comparing, isTrue);

      // Mid-transition opacity is strictly between 0 and 1 (smooth crossfade, not a snap).
      await tester.pump(const Duration(milliseconds: 90));
      final fade = tester.widget<FadeTransition>(find.byType(FadeTransition).first);
      expect(fade.opacity.value, greaterThan(0.05));
      expect(fade.opacity.value, lessThan(0.95));

      // Slight mouse drift on a fitted, non-framable photo keeps comparing active.
      await hold.moveBy(const Offset(12, 8));
      await tester.pump(const Duration(milliseconds: 120));
      expect(editor.comparing, isTrue);
      expect(fade.opacity.value, closeTo(1.0, 1e-3));

      // Releasing begins a smooth fade back to developed without jumping straight to 0.
      await hold.up();
      await tester.pump();
      expect(editor.comparing, isFalse);
      await tester.pump(const Duration(milliseconds: 75));
      expect(fade.opacity.value, greaterThan(0.05));
      expect(fade.opacity.value, lessThan(0.95));

      await tester.pumpAndSettle();
      expect(fade.opacity.value, closeTo(0.0, 1e-3));
    });

    testWidgets('dragging to pan while zoomed cancels hold without flashing comparing',
        (tester) async {
      final editor = makeEditor();
      final doc = makeDoc(width: 2400, height: 1600);
      doc.previewImage = previewImg;
      doc.originalImage = originalImg;
      editor.documents.add(doc);
      editor.activeIndex = 0;
      editor.updateViewer(const Size(800, 600), 1);
      editor.setZoom(1);

      await tester.pumpWidget(wrapViewer(editor));
      await tester.pump();

      final center = tester.getCenter(find.byType(PhotoCanvas));
      final drag = await tester.startGesture(center, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 50));
      expect(editor.comparing, isFalse);
      await drag.moveBy(const Offset(30, 20));
      await tester.pump(const Duration(milliseconds: 220));
      expect(editor.comparing, isFalse);
      await drag.up();
      await tester.pump(const Duration(milliseconds: 200));

      // Holding still while zoomed enters comparing after the drag-hold threshold.
      final hold = await tester.startGesture(center, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 190));
      expect(editor.comparing, isTrue);
      await hold.up();
      await tester.pumpAndSettle();
      expect(editor.comparing, isFalse);
    });
  });

  group('native presenter compare without platform view churn', () {
    final calls = <MethodCall>[];

    setUp(() {
      calls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('fotufilm/presenter'),
        (call) async {
          calls.add(call);
          return switch (call.method) {
            'attach' => {'layers': ['preview', 'preview.original', 'detail', 'detail.original']},
            'show' => {'width': 600, 'height': 400},
            'compare' => null,
            _ => null,
          };
        },
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        (call) async => null,
      );
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('fotufilm/presenter'), null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform_views, null);
    });

    testWidgets('keeps the same PresentedLayer mounted and animates via presenter channel',
        (tester) async {
      final presenter = await NativePresenter.attach(1);
      expect(presenter, isNotNull);
      final engine = _FakePresentedEngine();
      final editor = makeEditor()
        ..engine = engine
        ..presenter = presenter;
      editor.renderer = Renderer(
          engine: engine, catalogue: catalogue, host: editor, presenter: presenter);
      final doc = makeDoc();
      editor.documents.add(doc);
      editor.activeIndex = 0;
      editor.updateViewer(const Size(800, 600), 1);
      editor.renderer!.schedule();
      await tester.pump();
      await tester.pump();

      // Atomic show sent both frame and original together in one channel call.
      final showCalls = calls.where((c) => c.method == 'show').toList();
      expect(showCalls, hasLength(1));
      expect(showCalls.single.arguments, {'frame': 11, 'original': 12});

      await tester.pumpWidget(wrapViewer(editor));
      await tester.pump();

      expect(find.byType(PresentedLayer), findsOneWidget);
      expect(tester.widget<PresentedLayer>(find.byType(PresentedLayer)).layer, 'preview');
      final elementBefore = tester.element(find.byType(AppKitView));

      calls.clear();
      editor.setComparing(true);
      await tester.pump();

      // Same AppKitView element stays mounted — zero teardown or recreation.
      expect(tester.element(find.byType(AppKitView)), same(elementBefore));
      expect(tester.widget<PresentedLayer>(find.byType(PresentedLayer)).layer, 'preview');
      final compareIn = calls.where((c) => c.method == 'compare').toList();
      expect(compareIn, hasLength(1));
      expect(compareIn.single.arguments, {'comparing': true, 'durationMs': 180});

      calls.clear();
      editor.setComparing(false);
      await tester.pump();

      expect(tester.element(find.byType(AppKitView)), same(elementBefore));
      final compareOut = calls.where((c) => c.method == 'compare').toList();
      expect(compareOut, hasLength(1));
      expect(compareOut.single.arguments, {'comparing': false, 'durationMs': 150});
      await tester.pumpAndSettle();
    });

    testWidgets('honors reduced motion by passing zero duration', (tester) async {
      final presenter = await NativePresenter.attach(1);
      final engine = _FakePresentedEngine();
      final editor = makeEditor()
        ..engine = engine
        ..presenter = presenter;
      editor.renderer = Renderer(
          engine: engine, catalogue: catalogue, host: editor, presenter: presenter);
      editor.documents.add(makeDoc());
      editor.activeIndex = 0;
      editor.updateViewer(const Size(800, 600), 1);
      editor.renderer!.schedule();
      await tester.pump();
      await tester.pump();

      await tester.pumpWidget(wrapViewer(editor, disableAnimations: true));
      await tester.pump();
      calls.clear();

      editor.setComparing(true);
      await tester.pump();
      final compareCalls = calls.where((c) => c.method == 'compare').toList();
      expect(compareCalls, hasLength(1));
      expect(compareCalls.single.arguments, {'comparing': true, 'durationMs': 0});
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
    });

    testWidgets('keeps both preview and detail PresentedLayers mounted while zoomed',
        (tester) async {
      final presenter = await NativePresenter.attach(1);
      final engine = _FakePresentedEngine();
      final editor = makeEditor()
        ..engine = engine
        ..presenter = presenter;
      editor.renderer = Renderer(
          engine: engine, catalogue: catalogue, host: editor, presenter: presenter);
      final doc = makeDoc(width: 2400, height: 1600);
      editor.documents.add(doc);
      editor.activeIndex = 0;
      editor.updateViewer(const Size(800, 600), 1);
      editor.setZoom(1);
      editor.renderer!.schedule();
      await tester.pump();
      await tester.pump();

      await tester.pumpWidget(wrapViewer(editor));
      await tester.pump();

      final layersBefore = tester
          .widgetList<PresentedLayer>(find.byType(PresentedLayer))
          .map((w) => w.layer)
          .toList();
      expect(layersBefore, ['preview', 'detail']);
      final elementsBefore = tester.elementList(find.byType(AppKitView)).toList();

      editor.setComparing(true);
      await tester.pump();

      final layersDuring = tester
          .widgetList<PresentedLayer>(find.byType(PresentedLayer))
          .map((w) => w.layer)
          .toList();
      expect(layersDuring, ['preview', 'detail']);
      expect(tester.elementList(find.byType(AppKitView)).toList(), elementsBefore);

      editor.setComparing(false);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(tester.elementList(find.byType(AppKitView)).toList(), elementsBefore);
    });
  });

  group('cropped and framed layout stability', () {
    test('framedSizeFromPlan scales preview frame placement to full photograph pixels', () {
      // Uncropped paper border: 6000x4000 photo rendered at 1200x800 inside 1360x960 frame.
      final paperPlan = {
        'configuration': {'frame': 'paper'},
        'placement': {
          'size': {'width': 1360, 'height': 960},
          'image': {'x': 80, 'y': 80, 'width': 1200, 'height': 800},
        },
      };
      final paper = framedSizeFromPlan(paperPlan, const Size(6000, 4000));
      expect(paper, isNotNull);
      expect(paper!.width, closeTo(6800, 0.5));
      expect(paper.height, closeTo(4800, 0.5));

      // Cropping film border: 4000x3000 photo cropped to 3:2 (cropFraction height = 8/9).
      final filmPlan = {
        'configuration': {'frame': 'film'},
        'cropFraction': {'x': 0.0, 'y': 1 / 18, 'width': 1.0, 'height': 8 / 9},
        'placement': {
          'size': {'width': 1380, 'height': 1020},
          'image': {'x': 90, 'y': 110, 'width': 1200, 'height': 800},
        },
      };
      final film = framedSizeFromPlan(filmPlan, const Size(4000, 3000));
      expect(film, isNotNull);
      expect(film!.width / film.height, closeTo(1380 / 1020, 1e-6));
      expect(film.width, closeTo(4600, 1));
      expect(film.height, closeTo(3400, 1));
    });

    test('photoSize follows shownFramedSize until a new frame render lands', () {
      final editor = makeEditor();
      final doc = makeDoc(width: 6000, height: 4000)
        ..shownSize = const Size(6000, 4000)
        ..shownFramedSize = null;
      editor.documents.add(doc);
      editor.activeIndex = 0;

      // Turning on a print frame does not prematurely stretch the unframed render on screen.
      editor.change({'printFrame': 'paper'});
      expect(editor.photoSize, const Size(6000, 4000));

      // Once the framed render lands, photoSize matches the rendered framed geometry.
      doc.shownFramedSize = const Size(6800, 4800);
      expect(editor.photoSize, const Size(6800, 4800));

      // Turning off the print frame keeps the framed geometry until the unframed render lands.
      editor.change({'printFrame': 'none'});
      expect(editor.photoSize, const Size(6800, 4800));

      doc.shownFramedSize = null;
      expect(editor.photoSize, const Size(6000, 4000));
    });

    testWidgets('fallback does not stretch uncropped importPicture over a cropped previewImage',
        (tester) async {
      final editor = makeEditor();
      final doc = makeDoc(width: 600, height: 400);
      doc.importPicture = importImg;
      doc.previewImage = croppedPreviewImg;
      doc.originalImage = null;
      editor.documents.add(doc);
      editor.activeIndex = 0;
      editor.updateViewer(const Size(800, 600), 1);

      await tester.pumpWidget(wrapViewer(editor));
      await tester.pump();

      // Without a matching originalImage, only previewImage is drawn (no stretched importPicture).
      final canvasImage =
          find.descendant(of: find.byType(PhotoCanvas), matching: find.byType(RawImage));
      expect(canvasImage, findsOneWidget);
      expect(tester.widget<RawImage>(canvasImage).image, same(doc.previewImage));
      await tester.pump(const Duration(milliseconds: 200));
    });

    testWidgets('OriginalBadge animates opacity smoothly and ignores pointer events',
        (tester) async {
      final editor = makeEditor();
      final doc = makeDoc();
      doc.previewImage = previewImg;
      doc.originalImage = originalImg;
      editor.documents.add(doc);
      editor.activeIndex = 0;
      editor.updateViewer(const Size(800, 600), 1);

      await tester.pumpWidget(wrapViewer(editor));
      await tester.pump();

      final badgeFinder = find.byType(OriginalBadge);
      expect(badgeFinder, findsOneWidget);
      expect(find.descendant(of: badgeFinder, matching: find.byType(IgnorePointer)), findsOneWidget);
      final opacityFinder =
          find.descendant(of: badgeFinder, matching: find.byType(AnimatedOpacity));
      expect(tester.widget<AnimatedOpacity>(opacityFinder).opacity, 0.0);

      editor.setComparing(true);
      await tester.pump();
      expect(tester.widget<AnimatedOpacity>(opacityFinder).opacity, 1.0);
      await tester.pumpAndSettle();

      // Closing the document resets comparing so OriginalBadge hides cleanly.
      await editor.closeDocument(0);
      await tester.pump();
      expect(editor.comparing, isFalse);
      expect(tester.widget<AnimatedOpacity>(opacityFinder).opacity, 0.0);
      await tester.pumpAndSettle();
    });
  });
}

class _FakePresentedEngine implements EngineConnection {
  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    if (method == 'render') {
      return EngineReply({
        'width': 600,
        'height': 400,
        'backend': 'Halide/Metal',
        'elapsed': 2,
        'presented': {'frame': 11, 'original': 12, 'dynamicRange': 'sdr', 'headroom': 1.0},
      }, null);
    }
    return EngineReply(const {}, null);
  }

  @override
  Future<EngineReply> callWithProgress(String method, Map<String, dynamic> params,
          void Function(Map<String, dynamic> progress) onProgress) =>
      call(method, params);

  @override
  Future<EngineReply> callInBackground(String method, Map<String, dynamic> params,
          [void Function(Map<String, dynamic> progress)? onProgress]) =>
      call(method, params);

  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) =>
      call(method, params);

  @override
  void cancel() {}

  @override
  void cancelBackground() {}

  @override
  bool get exportsInBackground => false;

  @override
  Map<String, dynamic> get capabilities => const {};

  @override
  int? get address => 1;

  @override
  bool get picturesAreDisplayP3 => true;

  @override
  bool get opensPaths => true;
}
