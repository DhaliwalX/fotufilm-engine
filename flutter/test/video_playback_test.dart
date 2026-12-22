// A movie's playback against a slow decoder: Play waits for its first frame and nothing else, the
// clock waits for a late picture, and a movie that was playing plays on after a seek.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/engine/presenter.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/renderer.dart';
import 'package:fotufilm_flutter/model/startup.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/video_controls.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;

/// Answers each develop when told to, and stops the one in flight when cancelled.
class _Engine implements EngineConnection {
  final requests = <Map<String, dynamic>>[];
  Completer<EngineReply>? _flight;
  int _frame = 0;

  bool get idle => _flight == null;
  Map<String, dynamic> get latest => requests.last;

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) {
    if (method != 'render') return Future.value(EngineReply(const {}, null));
    requests.add(params);
    return (_flight = Completer()).future;
  }

  void answer() {
    final flight = _flight!;
    _flight = null;
    flight.complete(EngineReply({
      'width': 1920,
      'height': 1080,
      'elapsed': 3,
      'presented': {'frame': ++_frame, 'original': 0},
    }, null));
  }

  void fail() {
    final flight = _flight!;
    _flight = null;
    flight.completeError(StateError('damaged frame'));
  }

  @override
  void cancel() {
    final flight = _flight;
    _flight = null;
    flight?.completeError(const FotufilmCancelled());
  }

  @override
  Map<String, dynamic> get capabilities => const {};
  @override
  int? get address => 1;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  late EditorModel editor;
  late _Engine engine;
  final sound = <String>[];

  setUpAll(() async {
    await IconLibrary.load();
    catalogue = await Catalogue.load();
  });

  setUp(() {
    sound.clear();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('fotufilm/presenter'), (call) async =>
        switch (call.method) {
          'attach' => {'layers': ['preview', 'detail']},
          'show' || 'stage' => {'width': 1, 'height': 1},
          _ => null,
        });
    messenger.setMockMethodCallHandler(const MethodChannel('fotufilm/soundtrack'), (call) async {
      sound.add(call.method);
      return null;
    });
  });

  Future<void> open(WidgetTester tester) async {
    engine = _Engine();
    final presenter = await NativePresenter.attach(1);
    editor = EditorModel(catalogue)
      ..startup.value = StartupState.ready
      ..engine = engine
      ..presenter = presenter;
    editor.renderer = Renderer(
        engine: engine, catalogue: catalogue, host: editor, presenter: presenter);
    editor.documents.add(PhotoDocument(
        path: '/a.mov', handle: 1, width: 3840, height: 2160,
        history: History(defaultEdit(catalogue)))
      ..descriptor = {
        'video': {'start': 0.0, 'duration': 60.0, 'frameRate': 25.0, 'audio': true},
      });
    editor.activeIndex = 0;
    editor.layOutViewer(const Size(800, 450), 1);
    editor.video;
    editor.notify();
    await tester.pump();
    sound.clear();
  }

  /// Real time passes, which the playing clock keeps.
  Future<void> pass(WidgetTester tester, int ms) async {
    await tester.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
    await tester.pump();
  }

  Future<void> answer(WidgetTester tester) async {
    engine.answer();
    await tester.pump();
    await tester.pump();
  }

  Future<void> close(WidgetTester tester) async {
    editor.video.pause();
    editor.renderer!.off = true;
    for (var i = 0; i < 40; i++) {
      if (!engine.idle) engine.answer();
      await tester.pump(const Duration(milliseconds: 20));
    }
    editor.video.dispose();
  }

  testWidgets('Play stops the settled develop a seek left, and starts with its own frame',
      (tester) async {
    await open(tester);
    editor.video.seek(20);
    await tester.pump();
    expect(engine.latest['previewQuality'], isNot('playback'));

    editor.video.play();
    await tester.pump();
    expect(engine.latest['previewQuality'], 'playback', reason: 'no wait for the settled frame');
    expect(sound, ['cue']);

    await pass(tester, 120);
    expect(editor.video.position, 20, reason: 'the clock waits for the picture');

    await answer(tester);
    expect(sound, ['cue', 'play']);
    await pass(tester, 60);
    expect(editor.video.position, greaterThan(20.04));
    await close(tester);
  });

  testWidgets('the clock and the sound wait for a picture that falls behind', (tester) async {
    await open(tester);
    editor.video.play();
    await tester.pump();
    await answer(tester);
    await pass(tester, 60);
    final asked = engine.latest['videoTime'] as double;

    // The decoder takes long over that frame.
    await pass(tester, 350);
    await answer(tester);
    expect(sound, ['cue', 'play', 'cue']);
    final held = editor.video.position;
    expect(held, greaterThan(asked + .2));
    expect(engine.latest['videoTime'], held, reason: 'the frame at the playhead is asked for');

    await pass(tester, 300);
    expect(editor.video.position, held, reason: 'it does not run on ahead of the decoder');

    await answer(tester);
    expect(sound.last, 'play');
    await pass(tester, 60);
    expect(editor.video.position, inExclusiveRange(held, held + .25));
    await close(tester);
  });

  testWidgets('a movie that was playing plays on after a seek', (tester) async {
    await open(tester);
    final video = editor.video;
    video.play();
    await tester.pump();
    await answer(tester);

    video.seek(30);
    await tester.pump();
    expect(video.playing, isTrue);
    // A frame asked for before the seek does not start the clock.
    if (engine.latest['videoTime'] != 30) await answer(tester);
    expect(engine.latest['videoTime'], 30);
    expect(sound.last, 'cue');
    await answer(tester);
    expect(sound.last, 'play');

    video.startScrub();
    video.seek(40);
    expect(video.playing, isFalse);
    video.endScrub();
    expect(video.playing, isTrue);

    video.pause();
    video.startScrub();
    video.seek(10);
    video.endScrub();
    expect(video.playing, isFalse, reason: 'a paused movie stays paused');
    await close(tester);
  });

  testWidgets('a frame that fails does not hold playback', (tester) async {
    await open(tester);
    editor.video.play();
    await tester.pump();
    engine.fail();
    await tester.pump();
    await tester.pump();
    await pass(tester, 60);
    expect(editor.video.playing, isTrue);
    expect(editor.video.position, greaterThan(0));
    await close(tester);
  });

  for (final width in [320.0, 900.0]) {
    testWidgets('the transport changes the colour space at $width points', (tester) async {
      tester.view
        ..physicalSize = Size(width, 900)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await open(tester);
      final doc = editor.active!;
      await tester.pumpWidget(MaterialApp(
        home: PaletteScope(
          palette: Palette.light,
          child: Align(
              alignment: Alignment.bottomCenter,
              child: ListenableBuilder(
                  listenable: editor,
                  builder: (context, _) => Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [VideoControls(editor: editor, doc: doc)]))),
        ),
      ));
      expect(find.text('Auto'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('video-color')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('S-Log3 · S-Gamut3.Cine'));
      await tester.pumpAndSettle();
      expect(editor.video.settings['encoding'], 'slog3Cine');
      expect(find.text('S-Log3 · S-Gamut3.Cine'), findsOneWidget);
      expect(editor.canUndo, isTrue);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await close(tester);
    });
  }
}
