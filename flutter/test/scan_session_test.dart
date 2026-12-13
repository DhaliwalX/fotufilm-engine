import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show DefaultMaterialLocalizations;
import 'package:fotufilm_flutter/app/commands.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/scan_session.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart' show IconLibrary;
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/scan/scan_session_view.dart';
import 'package:fotufilm_flutter/ui/workspace/toolbar.dart';

/// An engine with cameras on its USB ports, or on the network when the test puts one there. A
/// connected camera shows a picture each time the test says so ([show]), and moves its lens as
/// it is told.
class _Engine implements EngineConnection, CameraCalls {
  _Engine({this.tethers = true});
  final bool tethers;

  List<Map<String, String>> cameras = [
    {'id': 'usb:1', 'name': 'Nikon Z6III'},
  ];

  /// Every camera call made, as `method` or `method(argument)`.
  final calls = <String>[];

  /// Why the camera will not connect, show its live view, or do what it is next asked.
  String? openProblem, viewProblem, nextProblem;

  /// The end of the lens's travel is reached by the next drive.
  bool atLimit = false;

  /// Holds each focus drive until the test lets it finish.
  Completer<void>? focusGate;

  /// Pictures asked for on the lane the focus drives use, where each would wait for the other.
  int offLane = 0;

  /// What the camera's pictures show: it changes as the camera magnifies or moves its view.
  String showing = 'whole';

  /// Where the camera's focus area is when it is connected.
  List<double>? point;

  int _sequence = 0;
  Completer<double?>? _picture;

  /// The camera has a new picture, this sharp.
  void show(double? sharpness) {
    final waiting = _picture;
    _picture = null;
    waiting?.complete(sharpness);
  }

  int count(String method) => calls.where((c) => c == method || c.startsWith('$method(')).length;

  @override
  Future<EngineReply> callCamera(String method, Map<String, dynamic> params,
      {bool view = false}) async {
    if (method != 'cameraFrame') {
      calls.add(params.isEmpty ? method : '$method(${params.values.join(', ')})');
    }
    final problem = nextProblem;
    if (problem != null && method != 'cameraFrame' && method != 'cameraList') {
      nextProblem = null;
      throw FotufilmException(problem);
    }
    switch (method) {
      case 'cameraList':
        return EngineReply(<String, dynamic>{'cameras': cameras}, null);
      case 'cameraOpen':
        if (openProblem != null) throw FotufilmException(openProblem!);
        final camera = cameras.firstWhere((c) => c['id'] == params['id']);
        return EngineReply(<String, dynamic>{
          'name': camera['name'],
          'connection': camera['connection'] ?? 'usb',
          'magnifications': 2,
          'focusPoint': true,
          'point': ?point,
        }, null);
      case 'cameraFrame':
        if (!view) offLane++;
        if (viewProblem != null) throw FotufilmException(viewProblem!);
        final sharpness = await (_picture = Completer<double?>()).future;
        return EngineReply(<String, dynamic>{
          'sequence': ++_sequence,
          'width': 4,
          'height': 3,
          'sharpness': ?sharpness,
          'view': showing,
          'payloads': {
            'jpeg': [0, 2]
          }
        }, Uint8List.fromList([0xFF, 0xD8]));
      case 'cameraFocus':
        await focusGate?.future;
        return EngineReply(<String, dynamic>{'limit': atLimit}, null);
    }
    return EngineReply(<String, dynamic>{}, null);
  }

  @override
  Future<EngineReply> call(String method,
          [Map<String, dynamic> params = const {}, Uint8List? payload]) async =>
      EngineReply(<String, dynamic>{}, null);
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
  Map<String, dynamic> get capabilities => {'cameraScan': tethers};
  @override
  int? get address => null;
  @override
  bool get picturesAreDisplayP3 => true;
  @override
  bool get opensPaths => true;
}

/// A picture the size of a live-view frame, without a decoder.
Future<ui.Image> _picture(Uint8List jpeg) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawPaint(Paint()..color = const Color(0xFF808080));
  final picture = recorder.endRecording();
  try {
    return picture.toImageSync(4, 3);
  } finally {
    picture.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  late _Engine engine;
  late EditorModel editor;

  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
  });

  ScanSession session({_Engine? on}) {
    engine = on ?? _Engine();
    editor = EditorModel(catalogue, settings: AppSettings.memory())..engine = engine;
    editor.library.setOpen(true);
    return editor.scan..decode = _picture;
  }

  /// Lets the calls in flight be answered.
  Future<void> settle() => pumpEventQueue(times: 50);

  /// A session with its only camera connected and showing.
  Future<ScanSession> live() async {
    final scan = session()..begin('/rolls');
    await settle();
    expect(scan.camera, ScanCamera.live);
    return scan;
  }

  group('a scan session', () {
    test('is offered where the engine tethers cameras', () {
      expect(session().available, isTrue);
      final without = session(on: _Engine(tethers: false));
      expect(without.available, isFalse);
      without.begin('/rolls');
      expect(without.open, isFalse);
    });

    test('opens on the chosen folder and remembers it', () async {
      final scan = session()..begin('/rolls/2026/');
      expect((scan.open, scan.folder), (true, '/rolls/2026'));
      expect(editor.settings.get<String>('scan.folder'), '/rolls/2026');
      await scan.close();
    });

    test('connects the only camera at once and shows its live view', () async {
      final scan = await live();
      expect(engine.calls, ['cameraList', 'cameraOpen(usb:1)']);
      expect((scan.cameraName, scan.magnifications, scan.movesFocusPoint), ('Nikon Z6III', 2, true));
      expect(scan.frame.value, isNull);

      engine.show(3);
      await settle();
      expect((scan.frame.value!.sharpness, scan.frame.value!.best), (3, 3));
      expect((scan.frame.value!.image.width, scan.frame.value!.image.height), (4, 3));
      expect(engine.offLane, 0, reason: 'pictures come on the live view\'s own lane');
      await scan.close();
    });

    test('keeps the sharpest reading until it is reset', () async {
      final scan = await live();
      for (final sharpness in [3.0, 5.0, 4.0]) {
        engine.show(sharpness);
        await settle();
      }
      expect((scan.frame.value!.sharpness, scan.frame.value!.best), (4, 5));

      scan.clearBest();
      expect(scan.frame.value!.best, 4);
      engine.show(2);
      await settle();
      expect((scan.frame.value!.sharpness, scan.frame.value!.best), (2, 2));
      await scan.close();
    });

    test('looks for the sharpest afresh when the camera shows another view', () async {
      final scan = await live();
      engine.show(8);
      await settle();
      // A picture the camera sent before it magnified is still of the old view.
      engine.show(7);
      await settle();
      expect(scan.frame.value!.best, 8);

      engine.showing = 'magnified';
      engine.show(2);
      await settle();
      expect((scan.frame.value!.sharpness, scan.frame.value!.best), (2, 2));
      await scan.close();
    });

    test('starts its mark where the camera\'s focus area is', () async {
      final scan = session();
      engine.point = [0.543, 0.5];
      scan.begin('/rolls');
      await settle();
      expect(scan.point, (x: 0.543, y: 0.5));
      await scan.close();
    });

    test('shows a picture the camera could not measure', () async {
      final scan = await live();
      engine.show(null);
      await settle();
      expect((scan.frame.value!.sharpness, scan.frame.value!.best), (null, null));
      await scan.close();
    });

    test('leaves the choice to the person when several cameras are connected', () async {
      final scan = session();
      engine.cameras = [
        {'id': 'usb:1', 'name': 'Nikon Z6III'},
        {'id': 'usb:2', 'name': 'Nikon Z8'},
      ];
      scan.begin('/rolls');
      await settle();
      expect(scan.camera, ScanCamera.searching);
      expect([for (final c in scan.cameras) c.name], ['Nikon Z6III', 'Nikon Z8']);
      expect(engine.count('cameraOpen'), 0);

      await scan.connect('usb:2');
      expect((scan.camera, scan.cameraName), (ScanCamera.live, 'Nikon Z8'));
      expect(engine.calls.last, 'cameraOpen(usb:2)');
      await scan.close();
    });

    testWidgets('looks for a camera each second until one is plugged in', (tester) async {
      final scan = session();
      engine.cameras = [];
      scan.begin('/rolls');
      await tester.pump();
      expect((scan.camera, engine.count('cameraList')), (ScanCamera.searching, 1));

      await tester.pump(ScanSession.searchEvery);
      expect(engine.count('cameraList'), 2);

      engine.cameras = [
        {'id': 'usb:1', 'name': 'Nikon Z6III'},
      ];
      await tester.pump(ScanSession.searchEvery);
      await tester.pump();
      expect(scan.camera, ScanCamera.live, reason: '${scan.problem}');

      // Connected, it stops looking.
      final looked = engine.count('cameraList');
      await tester.pump(ScanSession.searchEvery * 3);
      expect(engine.count('cameraList'), looked);
      await scan.close();
    });

    testWidgets('does not try a camera that failed again by itself', (tester) async {
      final scan = session();
      engine.openProblem = 'Nikon Z6III is connected but is not taking commands.';
      scan.begin('/rolls');
      await tester.pump();
      expect((scan.camera, scan.problem), (ScanCamera.failed, engine.openProblem));

      await tester.pump(ScanSession.searchEvery * 3);
      expect(engine.count('cameraOpen'), 1);

      // Try Again, with the camera woken.
      engine.openProblem = null;
      scan.retry();
      await tester.pump();
      expect((scan.camera, scan.problem), (ScanCamera.live, null));
      expect(engine.count('cameraOpen'), 2);
      await scan.close();
    });

    testWidgets('tries a failed camera again once it has been plugged back in', (tester) async {
      final scan = session();
      engine.openProblem = 'Another program is using the camera.';
      scan.begin('/rolls');
      await tester.pump();
      expect(scan.camera, ScanCamera.failed);

      engine
        ..cameras = []
        ..openProblem = null;
      await tester.pump(ScanSession.searchEvery);
      engine.cameras = [
        {'id': 'usb:1', 'name': 'Nikon Z6III'},
      ];
      await tester.pump(ScanSession.searchEvery);
      await tester.pump();
      expect(scan.camera, ScanCamera.live);
      await scan.close();
    });

    test('says why when the live view stops, and lets the camera go', () async {
      final scan = await live();
      engine.show(3);
      await settle();
      engine.viewProblem = 'The camera was disconnected.';
      engine.show(3);
      await settle();
      expect((scan.camera, scan.problem), (ScanCamera.failed, 'The camera was disconnected.'));
      expect(scan.frame.value, isNull);
      expect(engine.calls.last, 'cameraClose');
      await scan.close();
    });

    test('ends by letting the camera go, and with the library', () async {
      final scan = await live();
      await scan.close();
      expect((scan.open, scan.cameraName), (false, null));
      expect(engine.calls.last, 'cameraClose');

      final again = await live();
      editor.library.setOpen(false);
      await settle();
      expect(again.open, isFalse);
      expect(engine.calls.last, 'cameraClose');
    });
  });

  group('focus', () {
    test('a press drives the lens one step of the chosen size', () async {
      final scan = await live();
      scan.nudge(1);
      await settle();
      scan
        ..setStep(FocusStep.medium)
        ..nudge(-1);
      await settle();
      scan
        ..setStep(FocusStep.coarse)
        ..nudge(1, times: 5);
      await settle();
      expect(engine.calls.sublist(2), ['cameraFocus(1)', 'cameraFocus(-8)', 'cameraFocus(320)']);
      expect(scan.position, 1 - 8 + 320);

      scan.markPosition();
      expect(scan.position, 0);
      await scan.close();
    });

    test('presses made while the lens moves are driven together', () async {
      final scan = await live();
      engine.focusGate = Completer<void>();
      scan.nudge(1);
      await settle();
      expect((scan.driving, scan.position), (true, 0));

      scan
        ..nudge(1)
        ..nudge(1)
        ..nudge(-1)
        ..nudge(1);
      engine.focusGate!.complete();
      await settle();
      expect(engine.calls.sublist(2), ['cameraFocus(1)', 'cameraFocus(2)']);
      expect((scan.driving, scan.position), (false, 3));
      await scan.close();
    });

    test('stops at the end of the lens\'s travel, and leaves it the other way', () async {
      final scan = await live()..setStep(FocusStep.coarse);
      engine
        ..atLimit = true
        ..focusGate = Completer<void>();
      scan
        ..nudge(1)
        ..nudge(1);
      await settle();
      // Pressed again while the lens ran into its end.
      scan.nudge(1);
      engine.focusGate!.complete();
      await settle();
      expect(scan.limit, 1);
      expect(engine.count('cameraFocus'), 1);

      engine.atLimit = false;
      scan.nudge(-1);
      await settle();
      expect((scan.limit, engine.calls.last), (0, 'cameraFocus(-64)'));
      await scan.close();
    });

    test('a drive the camera refuses is reported and can be dismissed', () async {
      final scan = await live();
      engine.nextProblem = 'The lens is set to manual focus.';
      scan.nudge(1);
      await settle();
      expect((scan.problem, scan.position, scan.driving), ('The lens is set to manual focus.', 0, false));
      expect(scan.camera, ScanCamera.live);

      scan.dismissProblem();
      expect(scan.problem, isNull);
      await scan.close();
    });

    test('magnifies in the camera, within what it offers', () async {
      final scan = await live();
      engine.show(6);
      await settle();
      await scan.magnify(1);
      expect((scan.magnification, engine.calls.last), (1, 'cameraMagnify(1)'));
      // Sharpness reads differently magnified.
      expect(scan.frame.value!.best, 6);
      engine.show(2);
      await settle();
      expect(scan.frame.value!.best, 2);

      await scan.magnify(3);
      await scan.magnify(-1);
      expect((scan.magnification, engine.count('cameraMagnify')), (1, 1));

      engine.nextProblem = 'The camera is busy.';
      await scan.magnify(2);
      expect((scan.magnification, scan.problem), (1, 'The camera is busy.'));
      await scan.close();
    });

    test('centres the magnifier where the picture was clicked', () async {
      final scan = await live();
      await scan.focusOn(.25, 1.4);
      expect(scan.point, (x: .25, y: 1.0));
      expect(engine.calls.last, 'cameraFocusPoint(0.25, 1.0)');
      await scan.close();
    });
  });

  group('a camera on the network', () {
    const wireless = {'id': 'net:10.0.0.7:15740', 'name': 'Nikon Z6III', 'connection': 'network'};

    test('is taken like one on USB, and the session says how it is reached', () async {
      final scan = session();
      engine.cameras = [wireless];
      scan.begin('/rolls');
      await settle();
      expect(engine.calls, ['cameraList', 'cameraOpen(net:10.0.0.7:15740)']);
      expect((scan.camera, scan.cameraName, scan.connection, scan.overNetwork),
          (ScanCamera.live, 'Nikon Z6III', 'network', true));
      await scan.close();
      expect((scan.connection, scan.overNetwork), (null, false));
    });

    test('on USB is not said to be on the network', () async {
      final scan = await live();
      expect((scan.connection, scan.overNetwork), ('usb', false));
      await scan.close();
    });

    test('is looked for where the person said it is', () async {
      final scan = session();
      engine.cameras = [];
      scan.begin('/rolls');
      await settle();
      expect(engine.calls, ['cameraList']);
      expect(scan.cameraAddress, isNull);

      // Saying where it is looks there at once, and at every look after.
      scan.setCameraAddress('  10.0.0.7 ');
      await settle();
      expect(scan.cameraAddress, '10.0.0.7');
      expect(editor.settings.get<String>('scan.cameraAddress'), '10.0.0.7');
      expect(engine.calls.last, 'cameraList(10.0.0.7)');
      expect(scan.camera, ScanCamera.searching);

      engine.cameras = [wireless];
      scan.setCameraAddress('10.0.0.7');
      await settle();
      expect(engine.count('cameraOpen'), 0, reason: 'the same address asks nothing new');

      // Emptied, it is forgotten.
      engine.cameras = [];
      scan.setCameraAddress('');
      await settle();
      expect(scan.cameraAddress, isNull);
      expect(engine.calls.last, 'cameraList');
      await scan.close();
    });

    testWidgets('that leaves the network fails with why, and is taken again when it is back',
        (tester) async {
      final scan = session();
      engine.cameras = [wireless];
      scan.begin('/rolls');
      await tester.pump();
      expect(scan.camera, ScanCamera.live);
      engine.viewProblem = "The camera's network connection was lost.";
      engine.show(1);
      await tester.pump();
      expect((scan.camera, scan.problem), (ScanCamera.failed, engine.viewProblem));
      await tester.pump(ScanSession.searchEvery * 3);
      expect(engine.count('cameraOpen'), 1, reason: 'a camera that failed is not tried by itself');

      // Out of the list and in again, it is taken without being asked.
      engine.viewProblem = null;
      engine.cameras = [];
      await tester.pump(ScanSession.searchEvery);
      engine.cameras = [wireless];
      await tester.pump(ScanSession.searchEvery);
      await tester.pump();
      expect((scan.camera, scan.overNetwork, scan.problem), (ScanCamera.live, true, null));
      await scan.close();
    });
  });

  group('on screen', () {
    Widget host(Widget child) => Localizations(
          locale: const Locale('en'),
          delegates: const [
            DefaultMaterialLocalizations.delegate,
            DefaultWidgetsLocalizations.delegate,
          ],
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
              data: const MediaQueryData(size: Size(1200, 800)),
              child: PaletteScope(
                palette: Palette.darkPalette,
                child: Overlay(initialEntries: [OverlayEntry(builder: (_) => child)]),
              ),
            ),
          ),
        );

    Future<void> window(WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
    }

    testWidgets('Scan is at the right of the toolbar over the library', (tester) async {
      await window(tester);
      final scan = session();
      editor.library.setOpen(false);
      void none() {}
      final commands = EditorCommands(
        editor,
        CommandActions(
            open: none,
            export: none,
            copySettings: none,
            savePreset: none,
            managePresets: none,
            importLooks: none),
      );
      await tester.pumpWidget(host(ListenableBuilder(
        listenable: Listenable.merge([editor, editor.library, scan]),
        builder: (_, _) => Align(
            alignment: Alignment.topCenter, child: EditorToolbar(commands: commands)),
      )));
      expect(find.byKey(scanButtonKey), findsNothing, reason: 'the photograph\'s controls show');

      editor.library.setOpen(true);
      await tester.pump();
      expect(find.text('Scan…'), findsOneWidget);
      expect(tester.getRect(find.byKey(scanButtonKey)).right, greaterThan(1200 - 40));
      expect(tester.takeException(), isNull);

      // A session in progress: the button reads as on, and ends it.
      scan.begin('/rolls');
      await tester.pump();
      expect(find.text('Scan…'), findsNothing);
      await tester.tap(find.byKey(scanButtonKey));
      await tester.pump();
      expect(scan.open, isFalse);
      expect(find.text('Scan…'), findsOneWidget);
    });

    testWidgets('the session shows the folder, the camera and the focus controls', (tester) async {
      await window(tester);
      final scan = session();
      await tester.pumpWidget(host(ScanSessionView(editor: editor)));
      expect(find.text('Done'), findsNothing, reason: 'nothing shows until a session opens');

      engine.cameras = [];
      scan.begin('/Volumes/Film/Scans/2026');
      await tester.pump();
      expect(find.text('…/Scans/2026'), findsOneWidget);
      expect(find.text('Connect a camera'), findsOneWidget);
      expect(find.text('No camera'), findsOneWidget);
      expect(tester.getRect(find.text('Done')).right, greaterThan(1200 - 60),
          reason: 'Done stays at the right');

      engine.cameras = [
        {'id': 'usb:1', 'name': 'Nikon Z6III'},
      ];
      await tester.pump(ScanSession.searchEvery);
      await tester.pump();
      expect(find.text('Nikon Z6III'), findsOneWidget);
      expect(find.text('Starting the live view…'), findsOneWidget);
      expect(find.text('No reading'), findsOneWidget);

      engine.show(4);
      await tester.pump();
      await tester.pump();
      expect(find.byType(RawImage), findsOneWidget);
      expect(find.text('Sharpest so far'), findsOneWidget);
      engine.show(2);
      await tester.pump();
      await tester.pump();
      expect(find.text('50% of the sharpest'), findsOneWidget);

      await tester.tap(find.text('Far ›'));
      await tester.pump();
      expect(engine.calls.last, 'cameraFocus(1)');
      expect(find.text('1 step farther'), findsOneWidget);

      await tester.tap(find.text('Coarse'));
      await tester.pump();
      await tester.tap(find.text('‹ Near'));
      await tester.pump();
      expect(engine.calls.last, 'cameraFocus(-64)');
      expect(find.text('63 steps nearer'), findsOneWidget);

      // The arrow keys step the focus, five steps with Shift.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(engine.calls.last, 'cameraFocus(64)');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(engine.calls.last, 'cameraFocus(-320)');

      // A click on the whole picture chooses where the magnifier looks.
      final picture = tester.getRect(find.byType(RawImage));
      await tester.tapAt(picture.topLeft + Offset(picture.width * .25, picture.height * .75));
      await tester.pump();
      expect(engine.calls.last, 'cameraFocusPoint(0.25, 0.75)');
      await tester.sendKeyEvent(LogicalKeyboardKey.equal);
      await tester.pump();
      expect(engine.calls.last, 'cameraMagnify(1)');
      expect(find.text('Step 1 of 2'), findsOneWidget);

      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Done'));
      await tester.pump();
      expect(scan.open, isFalse);
      expect(find.text('Done'), findsNothing);
    });

    testWidgets('a camera that is not ready says why and offers Try Again', (tester) async {
      await window(tester);
      final scan = session();
      engine.openProblem = 'Nikon Z6III is connected but is not taking commands. '
          'Switch the camera on, wake it, and try again.';
      await tester.pumpWidget(host(ScanSessionView(editor: editor)));
      scan.begin('/rolls');
      await tester.pump();
      await tester.pump();
      expect(find.text(engine.openProblem!), findsOneWidget);
      expect(find.text('Camera not ready'), findsOneWidget);

      engine.openProblem = null;
      await tester.tap(find.text('Try Again'));
      await tester.pump();
      await tester.pump();
      expect(scan.camera, ScanCamera.live);
      await scan.close();
    });

    testWidgets('a camera on the network is found by itself or where its address says', (tester) async {
      await window(tester);
      final scan = session();
      engine.cameras = [];
      await tester.pumpWidget(host(ScanSessionView(editor: editor)));
      scan.begin('/rolls');
      await tester.pump();
      expect(find.textContaining('Wi-Fi network'), findsOneWidget);
      expect(find.text('Camera Address…'), findsOneWidget);

      await tester.tap(find.byKey(cameraAddressButtonKey));
      await tester.pump();
      expect(find.text('Camera Address'), findsOneWidget);
      await tester.enterText(find.byType(EditableText), '10.0.0.7');
      // The arrow keys are the field's while it is open, not the lens's.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.tap(find.text('Done').last);
      await tester.pump();
      await tester.pump();
      expect(find.text('Camera Address'), findsNothing);
      expect(find.text('Camera Address: 10.0.0.7'), findsOneWidget);
      expect(engine.calls.last, 'cameraList(10.0.0.7)');
      expect(engine.count('cameraFocus'), 0);

      // Found, it connects like any camera and the header says how it is reached.
      engine.cameras = [
        {'id': 'net:10.0.0.7:15740', 'name': 'Nikon Z6III', 'connection': 'network'},
      ];
      await tester.pump(ScanSession.searchEvery);
      await tester.pump();
      expect(find.text('Nikon Z6III · Network'), findsOneWidget);
      expect(find.text('Starting the live view…'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await scan.close();
    });

    testWidgets('Camera Address… is left as it was by Cancel', (tester) async {
      await window(tester);
      final scan = session();
      engine.cameras = [];
      await tester.pumpWidget(host(ScanSessionView(editor: editor)));
      scan.begin('/rolls');
      await tester.pump();
      await tester.tap(find.byKey(cameraAddressButtonKey));
      await tester.pump();
      await tester.enterText(find.byType(EditableText), '10.0.0.9');
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(scan.cameraAddress, isNull);
      expect(find.text('Camera Address…'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await scan.close();
    });
  });
}
