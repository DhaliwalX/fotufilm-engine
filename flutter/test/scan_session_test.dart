import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show DefaultMaterialLocalizations;
import 'package:fotufilm_flutter/app/commands.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/crop.dart' show FrameMove, movedEdit;
import 'package:fotufilm_flutter/model/crop_geometry.dart' show cropJson, rectangleCrop, rotatedCrop;
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/scan_session.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart' show IconLibrary;
import 'package:fotufilm_flutter/ui/kit/kit.dart'
    show PickerField, PillButton, ProgressBar, QuietButton;
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/scan/scan_session_view.dart';
import 'package:fotufilm_flutter/ui/workspace/toolbar.dart';

/// An engine with cameras on its USB ports, or on the network when the test puts one there. A
/// connected camera shows a picture each time the test says so ([show]), moves its lens as it
/// is told, and takes a picture when asked, which the engine reads and develops like any scan.
class _Engine implements EngineConnection, CameraCalls {
  _Engine({this.tethers = true, this.vogel = true});
  final bool tethers;

  /// Whether this build has the Vogel renderer.
  final bool vogel;

  /// Whether the camera takes pictures when told to, and the files one picture makes.
  bool takesPictures = true;
  List<String> shot = ['DSC_0042.NEF'];

  /// How many frames of a pixel shift series the camera took at the release, which come back
  /// merged into the one picture [shot] names; 0 for a picture taken as one.
  int merged = 0;

  /// Whether a frame asked to be retaken leaves the folder for its retake.
  bool replaces = true;

  /// Holds each capture, and each develop, until the test lets it finish.
  Completer<void>? captureGate, developGate;

  /// What a capture that is waiting at its gate reports its progress to.
  void Function(Map<String, dynamic> progress)? captureProgress;

  /// Why the next develops fail, and how many are first cancelled for another render.
  String? developProblem;
  int cancels = 0;

  /// What the engine was asked outside the camera: `importPath`, `render` and `release`.
  final asked = <(String, Map<String, dynamic>)>[];
  Iterable<Map<String, dynamic>> askedFor(String method) =>
      asked.where((call) => call.$1 == method).map((call) => call.$2);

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
      {bool view = false, void Function(Map<String, dynamic> progress)? onProgress}) async {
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
          'capture': takesPictures,
          'point': ?point,
        }, null);
      case 'cameraCapture':
        captureProgress = onProgress;
        await captureGate?.future;
        captureProgress = null;
        return EngineReply(<String, dynamic>{
          'files': [for (final name in shot) '${params['folder']}/$name'],
          if (params['replace'] != null) 'replaced': replaces,
          if (merged > 0)
            'pixelShift': {
              'frames': [
                for (var frame = 1; frame <= merged; frame++)
                  '${params['folder']}/Pixel Shift Frames/frame-$frame.NEF',
              ],
            },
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
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    if (const ['importPath', 'render', 'release'].contains(method)) asked.add((method, params));
    switch (method) {
      case 'importPath':
        return EngineReply(<String, dynamic>{
          'handle': 7,
          'naturalWidth': 6000,
          'naturalHeight': 4000,
          // A file is the same photograph each time it is read.
          'identity': 'file:${params['path']}',
          'negative': <String, dynamic>{'reading': 2},
        }, null);
      case 'render':
        await developGate?.future;
        if (cancels > 0) {
          cancels--;
          throw const FotufilmCancelled();
        }
        if (developProblem != null) throw FotufilmException(developProblem!);
        return EngineReply(<String, dynamic>{
          'payloads': {
            'preview': [0, 4]
          }
        }, Uint8List.fromList([0x89, 0x50, 0x4E, 0x47]));
    }
    return EngineReply(<String, dynamic>{}, null);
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
  Map<String, dynamic> get capabilities => {
        'cameraScan': tethers,
        'renderEngines': [
          {'id': 'halide'},
          if (vogel) {'id': 'vogel'},
        ],
      };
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

/// An engine that also makes a positive of each live-view picture it is given.
class _LiveEngine extends _Engine implements LiveViewCalls {
  /// What was asked of the live conversion, each with the film it named, if any.
  final live = <String>[];

  /// The Scan Setup the live conversion was last set up with.
  Map? liveSetup;

  /// Why the next picture cannot be made a positive.
  String? liveProblem;

  @override
  Future<EngineReply> callLiveView(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    live.add(params['stock'] == null ? method : '$method(${params['stock']})');
    if (method == 'negativeLiveConfigure') liveSetup = (params['edit'] as Map?)?['negative'] as Map?;
    if (method != 'negativeLiveFrame') return EngineReply(<String, dynamic>{}, null);
    final problem = liveProblem;
    if (problem != null) {
      liveProblem = null;
      throw FotufilmException(problem);
    }
    return EngineReply(<String, dynamic>{
      'width': 8,
      'height': 5,
      'payloads': {
        'frame': [0, 160],
      },
    }, Uint8List(160));
  }
}

/// The engine's pixels as a picture of their size, without a decoder.
Future<ui.Image> _pixels(Uint8List rgba, int width, int height) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawPaint(Paint()..color = const Color(0xFF4080C0));
  final picture = recorder.endRecording();
  try {
    return picture.toImageSync(width, height);
  } finally {
    picture.dispose();
  }
}

/// A positive the shape of a frame, without a decoder.
Future<ui.Image> _positive(Uint8List png) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawPaint(Paint()..color = const Color(0xFFC08040));
  final picture = recorder.endRecording();
  try {
    return picture.toImageSync(6, 4);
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
    return editor.scan
      ..decode = _picture
      ..decodePixels = _pixels
      ..decodePositive = _positive;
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

  group('A captured frame', () {
    test('is saved into the folder and shown as a positive developed on Vogel', () async {
      final scan = await live();
      expect(scan.canCapture, isTrue);
      engine.shot = ['DSC_0042.JPG', 'DSC_0042.NEF'];

      await scan.capture();
      expect(engine.calls.last, 'cameraCapture(/rolls)');
      expect(scan.capturing, isFalse);
      final frame = scan.captures.single;
      expect((frame.path, frame.name), ('/rolls/DSC_0042.NEF', 'DSC_0042.NEF'),
          reason: 'a raw with a JPEG is one frame, and the raw is developed');
      expect(frame.developing, isTrue);

      await settle();
      expect((frame.developing, frame.problem), (false, null));
      expect((frame.positive!.width, frame.positive!.height), (6, 4));
      final read = engine.askedFor('importPath').single;
      expect((read['path'], read['negative'], read['proxyEdge']),
          ('/rolls/DSC_0042.NEF', true, ScanSession.positiveEdge));
      final render = engine.askedFor('render').single;
      expect((render['renderEngine'], render['original'], render['handle']), ('vogel', false, 7));
      expect((render['edit'] as Map)['negative'], isNotNull, reason: 'it is read as a negative');
      expect(engine.askedFor('release').single['handle'], 7, reason: 'the engine lets the read go');
      expect(scan.camera, ScanCamera.live);
      expect(scan.editing, isFalse, reason: 'the session stays on its live view');
      await scan.close();
    });

    test('of a pixel shift series is the one picture merged from it', () async {
      final scan = session();
      scan.begin('/rolls/Roll 12');
      await settle();
      engine.show(4);
      await settle();
      engine.shot = ['Roll 12 001.tif'];
      engine.merged = 4;

      await scan.capture();
      final frame = scan.captures.single;
      expect((frame.name, frame.merged), ('Roll 12 001.tif', 4));
      await settle();
      // The merged picture is read and developed as any frame of a negative is.
      final read = engine.askedFor('importPath').single;
      expect((read['path'], read['negative']), ('/rolls/Roll 12/Roll 12 001.tif', true));
      expect((frame.developing, frame.problem, frame.positive != null), (false, null, true));

      // A picture taken as one after it says so.
      engine.shot = ['Roll 12 002.NEF'];
      engine.merged = 0;
      await scan.capture();
      expect(scan.captures.map((capture) => capture.merged), [4, 0]);
      await settle();
      await scan.close();
    });

    test('says how far along a pixel shift series is, frame by frame and then its merge', () async {
      final scan = await live();
      var told = 0;
      scan.addListener(() => told++);
      engine.merged = 16;
      engine.shot = ['rolls 001.tif'];
      engine.captureGate = Completer<void>();
      final capture = scan.capture();
      await settle();
      expect((scan.capturing, scan.seriesFrames, scan.merging), (true, 0, null));
      expect((scan.receiving, scan.received), (0, 0.0));

      // The exposure, then each picture as it comes from the camera.
      told = 0;
      engine.captureProgress!({'stage': 'exposing'});
      expect((scan.receiving, told), (0, 0), reason: 'nothing new, nothing told');
      engine.captureProgress!({'stage': 'receiving', 'picture': 1, 'progress': 0});
      engine.captureProgress!({'stage': 'receiving', 'picture': 1, 'progress': 0.4});
      expect((scan.receiving, scan.received, told), (1, 0.4, 2));

      told = 0;
      engine.captureProgress!({'stage': 'frames', 'frames': 1});
      expect((scan.seriesFrames, scan.merging, told), (1, null, 1));
      expect((scan.receiving, scan.received), (1, 0.4), reason: 'the frame it is of');
      engine.captureProgress!({'stage': 'frames', 'frames': 1});
      expect(told, 1, reason: 'nothing new, nothing told');
      engine.captureProgress!({'stage': 'frames', 'frames': 16});
      engine.captureProgress!({'stage': 'merging', 'frames': 16, 'progress': 0});
      expect((scan.seriesFrames, scan.merging), (16, 0.0));
      engine.captureProgress!({'stage': 'merging', 'frames': 16, 'progress': 0.45});
      expect(scan.merging, 0.45);
      engine.captureProgress!({'stage': 'merging', 'frames': 16, 'progress': 7});
      expect(scan.merging, 1.0);

      // The series is over with the capture, and a late word of it changes nothing.
      final late = engine.captureProgress!;
      engine.captureGate!.complete();
      engine.captureGate = null;
      await capture;
      expect((scan.capturing, scan.seriesFrames, scan.merging), (false, 0, null));
      expect((scan.receiving, scan.received), (0, 0.0));
      expect(scan.captures.single.merged, 16);
      late({'stage': 'merging', 'frames': 16, 'progress': 0.5});
      late({'stage': 'receiving', 'picture': 3, 'progress': 0.5});
      expect((scan.seriesFrames, scan.merging, scan.receiving), (0, null, 0));
      engine.merged = 0;
    });

    test('is retaken in its place, the last one, and stays if it cannot be moved', () async {
      final scan = await live();
      expect(scan.canRetake, isFalse, reason: 'no frame, nothing to retake');
      await scan.retake();
      expect(engine.count('cameraCapture'), 0);

      engine.shot = ['rolls 001.NEF'];
      await scan.capture();
      engine.shot = ['rolls 002.JPG', 'rolls 002.NEF'];
      await scan.capture();
      await settle();
      final first = scan.captures.first, old = scan.captures.last;
      expect((scan.canRetake, old.positive != null), (true, true));

      // The camera is told which frame the picture replaces, and the picture has its place.
      engine.captureGate = Completer<void>();
      final retake = scan.retake();
      await settle();
      expect((scan.capturing, scan.canRetake), (true, false));
      expect(scan.captures.last, same(old), reason: 'the frame stays until its retake is in');
      engine.captureGate!.complete();
      engine.captureGate = null;
      await retake;
      expect(engine.calls.last, 'cameraCapture(/rolls, /rolls/rolls 002.NEF)');
      expect(scan.captures.length, 2);
      expect(scan.captures.first, same(first));
      final again = scan.captures.last;
      expect(again, isNot(same(old)));
      expect((again.path, again.developing), ('/rolls/rolls 002.NEF', true));
      await settle();
      expect((again.developing, again.positive != null, old.positive), (false, true, null));

      // A frame the folder would not let go stays, and the picture is the next frame.
      engine.replaces = false;
      engine.shot = ['rolls 003.NEF'];
      await scan.retake();
      expect(scan.captures.map((capture) => capture.name),
          ['rolls 001.NEF', 'rolls 002.NEF', 'rolls 003.NEF']);
      expect(scan.captures[1], same(again));
      await settle();

      // A camera that takes no picture leaves the frames as they are.
      engine.nextProblem = 'The camera is busy.';
      await scan.retake();
      expect((scan.captures.length, scan.captureProblem), (3, 'The camera is busy.'));
      await scan.close();
    });

    test('is read as the film chosen for the session, the frames captured and those to come',
        () async {
      final scan = await live();
      editor.stocks = [
        {'id': 'gold-200', 'name': 'Gold 200', 'readsNegative': true},
        {'id': 'portra-400', 'name': 'Portra 400', 'readsNegative': true},
        {'id': 'velvia-50', 'name': 'Velvia 50'},
      ];
      expect([for (final film in scan.films) film['id']], ['gold-200', 'portra-400'],
          reason: 'a slide film has no negative to read');
      expect(scan.film, isNull, reason: 'Automatic until a film is chosen');
      String? developedAs() => (engine.askedFor('render').last['edit'] as Map)['stock'] as String?;

      await scan.capture();
      await settle();
      final first = scan.captures.single;
      expect((first.film, developedAs()), ('gold-200', 'gold-200'));
      final old = first.positive;

      // The frame captured is developed again as the film, and kept so for the editor.
      scan.setFilm('velvia-50');
      expect(scan.film, isNull, reason: 'not a film a negative is read as');
      engine.developGate = Completer<void>();
      scan.setFilm('portra-400');
      await settle();
      expect((scan.film, first.film, first.refreshing), ('portra-400', 'portra-400', true));
      expect(first.positive, same(old), reason: 'the picture stays until the new one is in');
      engine.developGate!.complete();
      engine.developGate = null;
      await settle();
      expect((first.refreshing, developedAs()), (false, 'portra-400'));
      expect(first.positive, isNot(same(old)));
      final kept = editor.keptEdits.startingEdit(first.identity, null, quiet: true);
      expect((kept.saved, kept.edit['stock']), (true, 'portra-400'));

      // The next frame is read as it from the first.
      engine.shot = ['DSC_0043.NEF'];
      await scan.capture();
      await settle();
      expect((scan.captures.last.film, developedAs()), ('portra-400', 'portra-400'));
      expect(engine.askedFor('render').length, 3, reason: 'developed once, on the film');

      // Automatic leaves the frames as they are.
      scan.setFilm(null);
      await settle();
      expect(scan.captures.map((frame) => frame.film), ['portra-400', 'portra-400']);
      expect(engine.askedFor('render').length, 3);

      // Another folder is another roll, read afresh; the same folder keeps its film.
      scan.setFilm('portra-400');
      await scan.close();
      scan.begin('/rolls');
      expect(scan.film, 'portra-400');
      await scan.close();
      scan.begin('/rolls/next');
      expect(scan.film, isNull);
      await scan.close();
    });

    test('is printed on the output medium kept for the session, the frames captured and those '
        'to come', () async {
      final scan = await live();
      editor.stocks = [
        {
          'id': 'gold-200',
          'name': 'Gold 200',
          'readsNegative': true,
          'filmMedium': 'endura',
          'media': [
            {'id': 'screen', 'name': 'Digital Reference'},
            {'id': 'endura', 'name': 'Endura'},
            {'id': 'crystal', 'name': 'Crystal Archive'},
          ],
        },
        {'id': 'portra-400', 'name': 'Portra 400', 'readsNegative': true},
      ];
      Map developed() => engine.askedFor('render').last['edit'] as Map;
      expect(scan.sessionMedium, isNull, reason: 'none kept until one is chosen');

      await scan.capture();
      await settle();
      final first = scan.captures.single;
      expect(first.film, 'gold-200');
      expect([for (final medium in scan.sessionMedia) medium.id], ['screen', 'endura', 'crystal']);
      expect(scan.sessionCanMatchFilm, isTrue);
      final renders = engine.askedFor('render').length;

      // A medium the film does not offer is not kept.
      scan.setSessionMedium('papyrus');
      await settle();
      expect((scan.sessionMedium, engine.askedFor('render').length), (null, renders));

      // The frame captured is printed on it again, and kept so for the editor.
      scan.setSessionMedium('crystal');
      await settle();
      expect(scan.sessionMedium, 'crystal');
      expect((first.edit!['medium'], first.edit!['mediumFollowsFilm']), ('crystal', false));
      expect(developed()['medium'], 'crystal');
      expect(engine.askedFor('render').length, renders + 1);
      final kept = editor.keptEdits.startingEdit(first.identity, null, quiet: true);
      expect((kept.saved, kept.edit['medium']), (true, 'crystal'));

      // The next frame starts on it.
      engine.shot = ['DSC_0043.NEF'];
      await scan.capture();
      await settle();
      final second = scan.captures.last;
      expect((second.edit!['medium'], developed()['medium']), ('crystal', 'crystal'));
      expect(engine.askedFor('render').length, renders + 2, reason: 'developed once, on it');

      // Match Film: each frame on its own film's medium.
      scan.setSessionMedium(ScanSession.matchFilm);
      await settle();
      for (final frame in scan.captures) {
        expect((frame.edit!['medium'], frame.edit!['mediumFollowsFilm']), ('endura', true));
      }
      expect(developed()['medium'], 'endura');

      // A film without that medium leaves its frames as they are; the session keeps its choice.
      scan.setSessionMedium('crystal');
      await settle();
      scan.setFilm('portra-400');
      await settle();
      expect(scan.sessionMedium, 'crystal');
      expect([for (final medium in scan.sessionMedia) medium.id], ['screen']);
      expect(first.edit!['medium'], isNot('crystal'));

      // It is kept for the next session.
      await scan.close();
      scan.begin('/rolls');
      expect(scan.sessionMedium, 'crystal');
    });

    test('is read with the session\'s Scan Setup, the frames captured and those to come', () async {
      final scan = await live();
      expect((scan.scanLight, scan.scannedWith), ('white', null));
      Map setup() => (engine.askedFor('render').last['edit'] as Map)['negative'] as Map;

      await scan.capture();
      await settle();
      final first = scan.captures.single;
      expect((setup()['scanLight'] ?? 'white', setup()['camera']), ('white', null));

      // The frame captured is developed again under the light, and kept so for the editor.
      scan.setScanLight('candle');
      expect(scan.scanLight, 'white', reason: 'not a light a roll is scanned under');
      scan.setScanLight('screen');
      await settle();
      expect((scan.scanLight, setup()['scanLight']), ('screen', 'screen'));
      expect((first.edit!['negative'] as Map)['scanLight'], 'screen');
      final kept = editor.keptEdits.startingEdit(first.identity, null, quiet: true);
      expect((kept.saved, (kept.edit['negative'] as Map)['scanLight']), (true, 'screen'));
      scan.setScannedWith('generic');
      await settle();
      expect((scan.scannedWith, setup()['camera']), ('generic', 'generic'));

      // The next frame is read with it from the first.
      final renders = engine.askedFor('render').length;
      engine.shot = ['DSC_0043.NEF'];
      await scan.capture();
      await settle();
      expect((setup()['scanLight'], setup()['camera']), ('screen', 'generic'));
      expect(engine.askedFor('render').length, renders + 1, reason: 'developed once, with it');

      // Auto takes the camera off again; the setup is the next session's too.
      scan.setScannedWith(null);
      await settle();
      expect((scan.scannedWith, setup().containsKey('camera')), (null, false));
      await scan.close();
      scan.begin('/rolls/next');
      expect((scan.scanLight, scan.scannedWith), ('screen', null));
      await scan.close();
    });

    test('is measured inside the picture area picked on the live view, the frames captured and '
        'those to come', () async {
      final scan = await live();
      Object? measured() => ((engine.askedFor('render').last['edit'] as Map)['negative'] as Map)['area'];
      await scan.capture();
      await settle();
      final first = scan.captures.single;
      expect((scan.area, measured()), (null, null), reason: 'a frame measures its middle');

      // Opened and closed as they stand, the corners on show are the area.
      scan.toggleArea();
      expect((scan.selectingArea, scan.area), (true, null));
      expect(scan.areaPoints, rectangleCrop(.1, .1, .9, .9));
      scan.toggleArea();
      await settle();
      expect(scan.selectingArea, isFalse);
      expect(scan.area, rectangleCrop(.1, .1, .9, .9));
      expect(measured(), cropJson(rectangleCrop(.1, .1, .9, .9)));

      // Moved, the frame captured is developed again inside it, and kept so for the editor.
      final picked = rectangleCrop(.2, .15, .8, .85);
      scan.setArea(picked);
      await settle();
      expect(measured(), cropJson(picked));
      expect((first.edit!['negative'] as Map)['area'], cropJson(picked));
      final kept = editor.keptEdits.startingEdit(first.identity, null, quiet: true);
      expect((kept.edit['negative'] as Map)['area'], cropJson(picked));
      // Corners that cross are no area.
      scan.setArea([picked[0], picked[2], picked[1], picked[3]]);
      expect(scan.area, picked);

      // A frame turned keeps the area on its picture, and takes a new one as it is turned.
      scan.move(first, FrameMove.left);
      await settle();
      expect(measured(), cropJson(FrameMove.left.corners(picked)));
      final wider = rectangleCrop(.12, .15, .8, .85);
      scan.setArea(wider);
      await settle();
      expect(measured(), cropJson(rotatedCrop(wider)));

      // The next frame is measured inside it from the first.
      final renders = engine.askedFor('render').length;
      engine.shot = ['DSC_0043.NEF'];
      await scan.capture();
      await settle();
      expect(measured(), cropJson(wider));
      expect(engine.askedFor('render').length, renders + 1, reason: 'developed once, with it');

      // The area is the next session's too, until it is cleared.
      await scan.close();
      scan.begin('/rolls/next');
      expect(scan.area, wider);
      scan.toggleArea();
      scan.clearArea();
      expect((scan.area, scan.selectingArea), (null, false));
      await scan.close();
    });

    test('is turned and flipped at once, and developed as it was moved', () async {
      final scan = await live();
      await scan.capture();
      final frame = scan.captures.single;
      scan.move(frame, FrameMove.left);
      expect(frame.turns, 0, reason: 'a frame not yet read has nothing to turn');
      await settle();
      expect(frame.shape, closeTo(6 / 4, 1e-9));
      Map edit() => engine.askedFor('render').last['edit'] as Map;
      expect((edit()['rotation'], edit()['flip']), (0, false));

      // The picture it has shows turned while the turned one is developed.
      engine.developGate = Completer<void>();
      scan.move(frame, FrameMove.left);
      expect((frame.turns, frame.mirrored, frame.refreshing), (1, false, true));
      expect(frame.shape, closeTo(4 / 6, 1e-9));
      await settle();
      // Turned again meanwhile: the develop under way is not the picture that stays.
      scan.move(frame, FrameMove.left);
      expect(frame.turns, 2);
      final renders = engine.askedFor('render').length;
      engine.developGate!.complete();
      engine.developGate = null;
      await settle();
      expect(engine.askedFor('render').length, renders + 1);
      expect((edit()['rotation'], edit()['flip']), (2, false));
      expect((frame.turns, frame.mirrored, frame.refreshing), (0, false, false));
      expect(frame.shape, closeTo(6 / 4, 1e-9));
      final kept = editor.keptEdits.startingEdit(frame.identity, null, quiet: true);
      expect((kept.saved, kept.edit['rotation']), (true, 2), reason: 'the editor opens it so');

      // Moves are of the picture as it shows, whichever way its edit has it.
      Json at(int rotation, bool flip) => {...frame.edit!, 'rotation': rotation, 'flip': flip};
      (Object?, Object?) moved(Json from, FrameMove move) {
        final next = movedEdit(from, move);
        return (next['rotation'], next['flip']);
      }

      expect(moved(at(0, false), FrameMove.left), (1, false));
      expect(moved(at(0, false), FrameMove.right), (3, false));
      expect(moved(at(0, false), FrameMove.mirror), (0, true));
      expect(moved(at(0, false), FrameMove.upsideDown), (2, true));
      // A flipped frame is turned before it is flipped: its turn is counted the other way.
      expect(moved(at(0, true), FrameMove.left), (3, true));
      expect(moved(at(1, true), FrameMove.right), (2, true));
      expect(moved(at(1, true), FrameMove.mirror), (1, false));
      expect(moved(at(1, true), FrameMove.upsideDown), (3, false));

      // What shows meanwhile is the same move: flipped first, then turned.
      engine.developGate = Completer<void>();
      scan.move(frame, FrameMove.left);
      scan.move(frame, FrameMove.mirror);
      expect((frame.turns, frame.mirrored), (3, true));
      scan.move(frame, FrameMove.upsideDown);
      expect((frame.turns, frame.mirrored), (3, false));
      engine.developGate!.complete();
      engine.developGate = null;
      await settle();
      expect((frame.turns, frame.mirrored), (0, false));
      await scan.close();
    });

    test('joins the pictures the folder already had, which are developed as the strip shows them',
        () async {
      final folder = Directory.systemTemp.createTempSync('fotufilm-scan-');
      addTearDown(() => folder.deleteSync(recursive: true));
      final roll = Directory('${folder.path}/Roll 12')..createSync();
      for (final name in [
        'Roll 12 010.NEF', 'Roll 12 002.NEF', 'Roll 12 002.JPG', 'Roll 12 009.tif',
        'notes.txt', '.hidden.NEF', 'clip.mov', 'card.jpg',
      ]) {
        File('${roll.path}/$name').writeAsBytesSync([1]);
      }
      Directory('${roll.path}/Pixel Shift Frames').createSync();
      File('${roll.path}/Pixel Shift Frames/Roll 12 009-1.NEF').writeAsBytesSync([1]);
      // By name as a person counts, a raw's JPEG with its raw, and nothing below the folder.
      expect([for (final path in await ScanSession.framesIn(roll.path)) path.split('/').last],
          ['card.jpg', 'Roll 12 002.NEF', 'Roll 12 009.tif', 'Roll 12 010.NEF']);

      final scan = session()..listFrames = ScanSession.framesIn;
      scan.begin(roll.path);
      await settle();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await settle();
      expect([for (final frame in scan.captures) (frame.name, frame.earlier)], [
        ('card.jpg', true), ('Roll 12 002.NEF', true), ('Roll 12 009.tif', true),
        ('Roll 12 010.NEF', true),
      ]);
      expect(scan.captured, isEmpty);
      expect(scan.canRetake, isFalse, reason: 'a retake is of a frame the session captured');
      expect(engine.askedFor('importPath'), isEmpty, reason: 'none developed until one is shown');

      // The strip shows three of them: those are developed one at a time, the first at once
      // and then the last asked first.
      final second = scan.captures[1], ninth = scan.captures[2], tenth = scan.captures[3];
      scan.need(second);
      scan.need(ninth);
      scan.need(tenth);
      scan.need(tenth);
      await settle();
      expect([for (final read in engine.askedFor('importPath')) (read['path'] as String).split('/').last],
          ['Roll 12 002.NEF', 'Roll 12 010.NEF', 'Roll 12 009.tif']);
      expect((ninth.positive != null, tenth.positive != null, scan.captures.first.positive),
          (true, true, null));

      // A frame captured joins them at the end, and is the one a retake takes again.
      engine.shot = ['Roll 12 011.NEF'];
      await scan.capture();
      await settle();
      expect(scan.captures.last.name, 'Roll 12 011.NEF');
      expect((scan.captures.length, scan.captured.length, scan.canRetake), (5, 1, true));

      // The frames of another folder take their place.
      final next = Directory('${folder.path}/Roll 13')..createSync();
      File('${next.path}/Roll 13 001.NEF').writeAsBytesSync([1]);
      scan.begin(next.path);
      await settle();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await settle();
      expect([for (final frame in scan.captures) frame.name], ['Roll 13 001.NEF']);
      await scan.close();
    });

    test('is not asked of a camera that takes no pictures from a computer', () async {
      final scan = session();
      engine.takesPictures = false;
      scan.begin('/rolls');
      await settle();
      expect((scan.camera, scan.canCapture), (ScanCamera.live, false));
      await scan.capture();
      expect(engine.count('cameraCapture'), 0);
      await scan.close();
    });

    test('is taken one at a time', () async {
      final scan = await live();
      engine.captureGate = Completer<void>();
      final first = scan.capture();
      await settle();
      expect(scan.capturing, isTrue);
      await scan.capture();
      expect(engine.count('cameraCapture'), 1, reason: 'a second press waits for the first');
      engine.captureGate!.complete();
      await first;
      expect((scan.capturing, scan.captures.length), (false, 1));
      await scan.close();
    });

    test('the live view is shown as a positive, read as the session\'s film', () async {
      // An engine without the live conversion offers none.
      final plain = await live();
      expect((plain.canShowPositive, plain.livePositive), (false, false));
      await plain.close();

      final camera = _LiveEngine();
      final scan = session(on: camera)..begin('/rolls');
      await settle();
      expect((scan.canShowPositive, scan.livePositive), (true, true));
      (int, int) shown() => (scan.frame.value!.image.width, scan.frame.value!.image.height);
      camera.show(1);
      await settle();
      // The film is read off the first picture, with no film named: the engine picks the one
      // the film looks like. That picture shows as the camera sent it, and waits for nothing.
      expect(shown(), (4, 3));
      expect(camera.live, ['negativeLiveClose', 'negativeLiveConfigure', 'negativeLiveCalibrate']);
      camera.live.clear();
      camera.show(2);
      await settle();
      expect(shown(), (8, 5), reason: 'the engine\'s positive, not the camera\'s picture');
      expect(camera.live, ['negativeLiveFrame']);
      expect(scan.frame.value!.sharpness, 2, reason: 'the sharpness is the camera picture\'s');

      // Another film, or the film read again, sets the conversion up afresh.
      editor.stocks = [
        {'id': 'gold-200', 'name': 'Gold 200', 'readsNegative': true},
      ];
      const film = 'gold-200';
      expect(scan.films, isNotEmpty);
      scan.setFilm(film);
      camera.live.clear();
      camera.show(3);
      await settle();
      camera.show(4);
      await settle();
      expect(camera.live, [
        'negativeLiveClose',
        'negativeLiveConfigure($film)',
        'negativeLiveCalibrate',
        'negativeLiveFrame',
      ]);
      // The film is read under the session's light, and again when the light changes.
      expect(camera.liveSetup, {'scanLight': 'white'});
      scan.setScanLight('halogen');
      scan.setScannedWith('generic');
      camera.live.clear();
      camera.show(41);
      await settle();
      expect(camera.live.take(3),
          ['negativeLiveClose', 'negativeLiveConfigure($film)', 'negativeLiveCalibrate']);
      expect(camera.liveSetup, {'scanLight': 'halogen', 'camera': 'generic'});
      camera.show(42);
      await settle();
      // And inside the picture area picked on it.
      scan.setArea(rectangleCrop(.2, .15, .8, .85));
      camera.live.clear();
      camera.show(43);
      await settle();
      expect(camera.live.take(3),
          ['negativeLiveClose', 'negativeLiveConfigure($film)', 'negativeLiveCalibrate']);
      expect(camera.liveSetup!['area'], cropJson(rectangleCrop(.2, .15, .8, .85)));
      camera.show(44);
      await settle();
      scan.readFilmAgain();
      camera.live.clear();
      camera.show(5);
      await settle();
      camera.show(6);
      await settle();
      expect(camera.live, [
        'negativeLiveClose',
        'negativeLiveConfigure($film)',
        'negativeLiveCalibrate',
        'negativeLiveFrame',
      ]);

      // A picture the engine cannot convert is shown as the camera sent it, and says why;
      // the positive is tried again once that is dismissed.
      camera.liveProblem = 'The Vogel live context is unavailable.';
      camera.show(2);
      await settle();
      expect((shown(), scan.positiveProblem), ((4, 3), 'The Vogel live context is unavailable.'));
      camera.live.clear();
      camera.show(2);
      await settle();
      expect(shown(), (4, 3));
      expect(camera.live, isEmpty);
      scan.dismissPositiveProblem();
      camera.show(2);
      await settle();
      camera.show(2);
      await settle();
      expect((shown(), scan.positiveProblem), ((8, 5), null));

      // Turned off, the live view is the camera's, the conversion is let go, and it stays off.
      camera.live.clear();
      scan.setLivePositive(false);
      camera.show(2);
      await settle();
      expect((shown(), scan.livePositive), ((4, 3), false));
      expect(camera.live, ['negativeLiveClose']);
      expect(editor.settings.get<bool>('scan.livePositive'), isFalse);
      scan.setLivePositive(true);
      camera.show(2);
      await settle();
      camera.show(2);
      await settle();
      expect(shown(), (8, 5));
      camera.live.clear();
      await scan.close();
      expect(camera.live, ['negativeLiveClose'], reason: 'the session lets the conversion go');
    });

    test('a capture leaves the live view showing the whole picture', () async {
      final scan = await live();
      await scan.magnify(2);
      expect(scan.magnification, 2);
      engine.captureGate = Completer<void>();
      final capture = scan.capture();
      await settle();
      // The camera shows the whole picture as it takes one; the magnifier follows at once.
      expect((scan.capturing, scan.magnification), (true, 0));
      engine.captureGate!.complete();
      engine.captureGate = null;
      await capture;
      expect(scan.magnification, 0);
      await scan.magnify(1);
      expect((scan.magnification, engine.calls.last), (1, 'cameraMagnify(1)'));
      await scan.close();
    });

    test('the camera refuses is reported, and the live view goes on', () async {
      final scan = await live();
      engine.nextProblem = 'The camera is busy. Try again in a moment.';
      await scan.capture();
      // Of the capture, not of the focus: it is shown where Capture is.
      expect((scan.captureProblem, scan.problem), ('The camera is busy. Try again in a moment.', null));
      expect((scan.captures.length, scan.capturing, scan.camera), (0, false, ScanCamera.live));
      expect(engine.askedFor('importPath'), isEmpty);
      scan.dismissCaptureProblem();
      expect(scan.captureProblem, isNull);
      // The next capture takes the last one's failure away.
      engine.nextProblem = 'The camera is busy.';
      await scan.capture();
      expect(scan.captureProblem, 'The camera is busy.');
      await scan.capture();
      expect((scan.captureProblem, scan.captures.length), (null, 1));
      await scan.close();
    });

    test('that cannot be developed is still saved, and says why', () async {
      final scan = await live();
      engine.developProblem = 'This file is not a picture the engine reads.';
      await scan.capture();
      await settle();
      final frame = scan.captures.single;
      expect((frame.developing, frame.positive), (false, null));
      expect(frame.problem, 'This file is not a picture the engine reads.');
      expect(scan.problem, isNull, reason: 'the capture itself went well');
      expect(engine.askedFor('release'), hasLength(1));
      await scan.close();
    });

    test('has no positive where the build has no Vogel renderer', () async {
      final scan = session(on: _Engine(vogel: false))..begin('/rolls');
      await settle();
      await scan.capture();
      await settle();
      final frame = scan.captures.single;
      expect(frame.positive, isNull);
      expect(frame.problem, contains('Vogel'));
      expect(engine.askedFor('render'), isEmpty, reason: 'nothing is developed on another renderer');
      await scan.close();
    });

    testWidgets('is developed again when its render was cancelled for another', (tester) async {
      final scan = session()..begin('/rolls');
      await tester.pump();
      await tester.pump();
      expect(scan.camera, ScanCamera.live);
      engine.cancels = 2;
      await scan.capture();
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 150));
      }
      expect(engine.askedFor('render'), hasLength(3));
      expect(scan.captures.single.positive, isNotNull);
      await scan.close();
      await tester.pump();
    });

    test('opens in the editor with its roll, and the session waits to be come back to', () async {
      final scan = await live();
      await scan.capture();
      engine.shot = ['DSC_0043.NEF'];
      await scan.capture();
      await settle();
      expect([for (final frame in scan.captures) frame.name], ['DSC_0042.NEF', 'DSC_0043.NEF']);
      engine.show(4);
      await settle();
      final shown = scan.frame.value;
      expect(shown, isNotNull);
      engine.asked.clear();

      await scan.edit(scan.captures.first);
      await settle();
      expect((scan.open, scan.editing, editor.library.open), (true, true, false),
          reason: 'leaving the library for a frame does not end the session');
      // The frame opens as any negative does, whole, and its roll waits in the editor's strip.
      final opened = engine.askedFor('importPath').single;
      expect((opened['path'], opened['negative'], opened['proxyEdge']),
          ('/rolls/DSC_0042.NEF', true, null));
      expect([for (final item in editor.strip.items) item.path],
          ['/rolls/DSC_0042.NEF', '/rolls/DSC_0043.NEF']);
      expect(engine.count('cameraClose'), 0, reason: 'the camera stays connected');

      // The live view rests, and so do the lens and the shutter.
      engine.show(9);
      await settle();
      expect(identical(scan.frame.value, shown), isTrue);
      final asked = engine.calls.length;
      scan.nudge(1);
      await scan.magnify(1);
      await scan.capture();
      await scan.edit(scan.captures.last);
      expect(engine.calls.length, asked);

      scan.resume();
      await settle();
      expect((scan.open, scan.editing, editor.library.open), (true, false, true));
      expect(scan.captures, hasLength(2), reason: 'the frames are as they were left');
      engine.show(7);
      await settle();
      expect(identical(scan.frame.value, shown), isFalse, reason: 'the live view is awake');
      expect(scan.frame.value!.sharpness, 7);
      engine.shot = ['DSC_0044.NEF'];
      await scan.capture();
      expect(scan.captures, hasLength(3));
      await scan.close();
      expect(engine.count('cameraClose'), 1);
    });

    test('left for the editor still ends when it is told to', () async {
      final scan = await live();
      await scan.capture();
      await settle();
      await scan.edit(scan.captures.single);
      await settle();
      await scan.close();
      expect((scan.open, scan.editing), (false, false));
      expect(engine.count('cameraClose'), 1);
      scan.resume();
      expect(scan.open, isFalse, reason: 'there is nothing to come back to');
    });

    test('keeps the height its strip was dragged to', () async {
      final scan = await live();
      expect(scan.stripHeight, ScanSession.stripHeightAtFirst);
      scan.setStripHeight(240, keep: false);
      expect((scan.stripHeightDragged, scan.stripHeight), (240, ScanSession.stripHeightAtFirst));
      scan.setStripHeight(240);
      expect((scan.stripHeightDragged, scan.stripHeight), (null, 240));
      scan.setStripHeight(10);
      expect(scan.stripHeight, ScanSession.stripHeightLeast);
      scan.setStripHeight(null);
      expect(scan.stripHeight, ScanSession.stripHeightAtFirst);
      await scan.close();
    });

    test('is in the library when the session ends, in the folder its session added as negatives', () async {
      final folder = Directory.systemTemp.createTempSync('scan-session-test').resolveSymbolicLinksSync();
      addTearDown(() => Directory(folder).deleteSync(recursive: true));
      Future<void> read() async {
        while (editor.library.folders.any((f) => f.status == 'scanning')) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }

      // The folder chosen to scan into is in the library's list at once, before any capture.
      final scan = session()..begin(folder);
      await settle();
      final added = editor.library.folders.single;
      expect((added.path, added.negative), (folder, true));
      await scan.close();
      await read();
      expect(editor.library.folders.single.photos, isEmpty);

      scan.begin(folder);
      await settle();
      await scan.capture();
      await settle();
      File('$folder/DSC_0042.NEF').writeAsBytesSync([0]);
      await scan.close();
      await read();
      expect(editor.library.folders.single, same(added));
      expect([for (final photo in added.photos) photo.path], ['DSC_0042.NEF']);

      // A folder inside one the library has is not listed beside it.
      final inside = Directory('$folder/Roll 2')..createSync();
      scan.begin(inside.path);
      await settle();
      await scan.close();
      await read();
      expect(editor.library.folders, hasLength(1));

      // Scanned into again, the folder is read again and not added twice.
      scan.begin(folder);
      await settle();
      await scan.capture();
      await settle();
      File('$folder/DSC_0043.NEF').writeAsBytesSync([0]);
      await scan.close();
      await read();
      expect(editor.library.folders, hasLength(1));
      expect(editor.library.folders.single.photos, hasLength(2));
    });

    test('still developing when the session ends is let go', () async {
      final scan = await live();
      engine.developGate = Completer<void>();
      await scan.capture();
      await settle();
      final frame = scan.captures.single;
      await scan.close();
      expect((scan.captures.length, scan.editing, scan.canCapture), (0, false, false));
      engine.developGate!.complete();
      await settle();
      expect(frame.positive, isNull, reason: 'a positive nothing shows is not kept');
      expect(engine.askedFor('release'), hasLength(1));

      // Another session starts without the frames of the last.
      scan.begin('/rolls');
      await settle();
      expect((scan.camera, scan.captures.length), (ScanCamera.live, 0));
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

    testWidgets('Capture saves the frame, and its positive joins the strip along the bottom',
        (tester) async {
      await window(tester);
      final scan = session();
      await tester.pumpWidget(host(ScanSessionView(editor: editor)));
      engine.cameras = [];
      scan.begin('/rolls');
      await tester.pump();
      bool pressable(Finder finder) =>
          tester.widget<PillButton>(finder).onPressed != null;
      Finder frame(String name) => find.byKey(ValueKey('strip frame /rolls/$name'));
      expect(pressable(find.byKey(captureButtonKey)), isFalse, reason: 'no camera, no capture');
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(engine.count('cameraCapture'), 0);

      engine.cameras = [
        {'id': 'usb:1', 'name': 'Nikon Z6III'},
      ];
      await tester.pump(ScanSession.searchEvery);
      await tester.pump();
      engine.show(4);
      await tester.pump();
      await tester.pump();
      expect(pressable(find.byKey(captureButtonKey)), isTrue);
      expect(tester.widget<QuietButton>(find.byKey(retakeButtonKey)).onPressed, isNull,
          reason: 'no frame to retake yet');
      expect(find.byKey(frameStripKey), findsNothing, reason: 'no frames, no strip');
      // What Capture, Retake and pixel shift do is behind the small help beside them.
      expect(find.textContaining('Pixel shift'), findsNothing);
      await tester.tap(find.byKey(captureHelpKey));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('Pixel shift: turn on Pixel shift shooting'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('Pixel shift'), findsNothing);
      final liveAlone = tester.getRect(find.byType(RawImage)).height;

      // A capture that fails says why under Capture, until it is dismissed.
      engine.nextProblem = 'This pixel shift series has 6 of its 8 frames.';
      await tester.tap(find.byKey(captureButtonKey));
      await tester.pump();
      await tester.pump();
      expect(find.text('This pixel shift series has 6 of its 8 frames.'), findsOneWidget);
      expect(find.text('Capture'), findsOneWidget);
      expect(find.byKey(captureProgressKey), findsNothing);
      scan.dismissCaptureProblem();
      await tester.pump();
      expect(find.text('This pixel shift series has 6 of its 8 frames.'), findsNothing);

      // The button, while the camera works.
      engine.captureGate = Completer<void>();
      await tester.tap(find.byKey(captureButtonKey));
      await tester.pump();
      expect(find.text('Capturing…'), findsOneWidget);
      expect(pressable(find.byKey(captureButtonKey)), isFalse);
      // Where the capture has got to, from the press: the exposure, each picture as it comes
      // from the camera, and of a series its frames and then how far along their merge is.
      double? bar() => tester.widget<ProgressBar>(find.byKey(captureProgressKey)).value;
      expect(find.text('Taking the picture'), findsOneWidget);
      expect(bar(), isNull);
      engine.captureProgress!({'stage': 'exposing'});
      engine.captureProgress!({'stage': 'receiving', 'picture': 1, 'progress': 0.5});
      await tester.pump();
      expect(find.text('Receiving the picture'), findsOneWidget);
      expect(bar(), 0.5);
      engine.captureProgress!({'stage': 'receiving', 'picture': 2, 'progress': 0.1});
      await tester.pump();
      expect(find.text('Receiving picture 2'), findsOneWidget);
      engine.captureProgress!({'stage': 'frames', 'frames': 4});
      engine.captureProgress!({'stage': 'receiving', 'picture': 5, 'progress': 0.75});
      await tester.pump();
      expect(find.text('Receiving frame 5'), findsOneWidget);
      expect(bar(), 0.75);
      engine.captureProgress!({'stage': 'receiving', 'picture': 5, 'progress': 1});
      engine.captureProgress!({'stage': 'frames', 'frames': 5});
      await tester.pump();
      expect(find.text('Frame 5 received'), findsOneWidget);
      engine.captureProgress!({'stage': 'merging', 'frames': 16, 'progress': 0.25});
      await tester.pump();
      expect(find.text('Merging 16 frames'), findsOneWidget);
      expect(find.textContaining('Frame 5'), findsNothing);
      expect(bar(), 0.25);
      engine.developGate = Completer<void>();
      engine.captureGate!.complete();
      await tester.pump();
      await tester.pump();
      expect(find.byKey(captureProgressKey), findsNothing);
      expect(find.textContaining('Merging'), findsNothing);
      expect(find.text('Capture'), findsOneWidget);
      expect(find.text('Developing the positive…'), findsOneWidget);
      expect(frame('DSC_0042.NEF'), findsOneWidget);
      engine.developGate!.complete();
      engine.developGate = null;
      await tester.pump();
      await tester.pump();
      expect(find.text('1 frame captured'), findsOneWidget);
      expect(find.textContaining('Merged from'), findsNothing);

      // The strip is along the bottom, the window wide, and the live view gives it room.
      await tester.pump(const Duration(milliseconds: 800));
      final strip = tester.getRect(find.byKey(frameStripKey));
      expect((strip.left, strip.right, strip.bottom), (0, 1200, 800));
      expect(strip.height, ScanSession.stripHeightAtFirst);
      expect(tester.getRect(find.byType(RawImage).first).height, lessThan(liveAlone));
      final positive = tester.getRect(
          find.descendant(of: frame('DSC_0042.NEF'), matching: find.byType(RawImage)));
      expect(positive.width / positive.height, closeTo(6 / 4, .05));

      // Space captures too, once for a key held down.
      engine.shot = ['DSC_0043.NEF'];
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(engine.count('cameraCapture'), 3);
      expect(find.text('2 frames captured'), findsOneWidget);
      expect(tester.getRect(frame('DSC_0043.NEF')).left,
          greaterThan(tester.getRect(frame('DSC_0042.NEF')).right),
          reason: 'the newest frame is at the right');

      // Retake, in front of Capture, takes the last frame again in its place: R does too.
      final retake = tester.getRect(find.byKey(retakeButtonKey));
      expect(retake.right, lessThanOrEqualTo(tester.getRect(find.byKey(captureButtonKey)).left));
      expect(tester.widget<QuietButton>(find.byKey(retakeButtonKey)).onPressed, isNotNull);
      await tester.tap(find.byKey(retakeButtonKey));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(engine.calls.last, 'cameraCapture(/rolls, /rolls/DSC_0043.NEF)');
      expect(find.text('2 frames captured'), findsOneWidget);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyR);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyR);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyR);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(engine.count('cameraCapture'), 5);
      expect(find.text('2 frames captured'), findsOneWidget);
      expect(frame('DSC_0043.NEF'), findsOneWidget);

      // A pixel shift series is one frame of the strip: the picture merged from it.
      engine.shot = ['rolls 003.tif'];
      engine.merged = 4;
      await tester.tap(find.byKey(captureButtonKey));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Merged from 4 frames'), findsOneWidget);
      expect(find.text('3 frames captured'), findsOneWidget);
      expect(frame('rolls 003.tif'), findsOneWidget);
      engine.merged = 0;

      // Dragging the strip's edge up makes the frames larger; the height is kept, and a
      // double click puts it back.
      final small = tester.getRect(frame('DSC_0042.NEF')).height;
      await tester.drag(find.byKey(frameStripEdgeKey), const Offset(0, -100));
      await tester.pump();
      expect(tester.getRect(find.byKey(frameStripKey)).height,
          closeTo(ScanSession.stripHeightAtFirst + 100, 20));
      expect(scan.stripHeightDragged, isNull);
      expect(scan.stripHeight, tester.getRect(find.byKey(frameStripKey)).height);
      expect(tester.getRect(frame('DSC_0042.NEF')).height, greaterThan(small + 60));
      // It does not take the window from the live view.
      await tester.drag(find.byKey(frameStripEdgeKey), const Offset(0, -700));
      await tester.pump();
      expect(tester.getRect(find.byKey(frameStripKey)).height, lessThanOrEqualTo(800 * .45));
      // Nor does it shut.
      await tester.drag(find.byKey(frameStripEdgeKey), const Offset(0, 700));
      await tester.pump();
      expect(tester.getRect(find.byKey(frameStripKey)).height, ScanSession.stripHeightLeast);
      expect(find.text('DSC_0042.NEF'), findsNothing, reason: 'a short strip is all picture');
      scan.setStripHeight(null);
      await tester.pump();

      // A frame without a positive says so, and is in the strip all the same.
      engine.developProblem = 'This file is not a picture the engine reads.';
      engine.shot = ['DSC_0044.NEF'];
      await tester.tap(find.byKey(captureButtonKey));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Saved. This file is not a picture the engine reads.'), findsOneWidget);
      expect(frame('DSC_0044.NEF'), findsOneWidget);

      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Done'));
      await tester.pump();
      expect(scan.open, isFalse);
    });

    testWidgets('the pointer on a strip frame shows it large, with Edit, turns and flips; the '
        'film is chosen at the side', (tester) async {
      await window(tester);
      final scan = session();
      editor.stocks = [
        {'id': 'gold-200', 'name': 'Gold 200', 'readsNegative': true},
        {'id': 'generic-c41', 'name': 'Generic Color', 'readsNegative': true},
        {'id': 'portra-400', 'name': 'Portra 400', 'readsNegative': true},
      ];
      await tester.pumpWidget(host(ListenableBuilder(
        listenable: Listenable.merge([editor, editor.library, scan]),
        builder: (_, _) => ScanSessionView(editor: editor),
      )));
      scan.begin('/rolls');
      await tester.pump();
      await tester.pump();
      engine.show(4);
      await tester.pump();
      await tester.pump();
      Future<void> wait([int milliseconds = 800]) async {
        await tester.pump();
        await tester.pump();
        await tester.pump(Duration(milliseconds: milliseconds));
        await tester.pump();
      }

      for (final name in ['DSC_0042.NEF', 'DSC_0043.NEF']) {
        engine.shot = [name];
        await tester.tap(find.byKey(captureButtonKey));
        await wait();
      }
      final first = scan.captures.first, second = scan.captures.last;
      Finder frame(ScanCapture capture) => find.byKey(ValueKey('strip frame ${capture.path}'));
      expect(find.text('Automatic: Gold 200'), findsOneWidget);

      // The pointer rests on a frame: its picture shows large over the strip, inside the window.
      final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(600, 300));
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(frame(first)));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(framePreviewKey), findsNothing, reason: 'not for a pointer passing by');
      await wait();
      expect(scan.previewed, same(first));
      final large = tester.getRect(find.byKey(framePreviewKey));
      final strip = tester.getRect(find.byKey(frameStripKey));
      expect(large.bottom, lessThanOrEqualTo(strip.top + 12));
      expect((large.left >= 0, large.top >= 0, large.right <= 1200), (true, true, true));
      final picture = tester.getRect(
          find.descendant(of: find.byKey(framePreviewKey), matching: find.byType(RawImage)));
      expect(picture.height, greaterThan(3 * tester.getRect(frame(first)).height),
          reason: 'large');
      expect(picture.width / picture.height, closeTo(6 / 4, .02));

      // Its buttons are reached without it going, and turn the frame at once.
      await mouse.moveTo(tester.getCenter(find.byKey(previewMoveKeys[FrameMove.left]!)));
      await wait(400);
      expect(find.byKey(framePreviewKey), findsOneWidget);
      engine.developGate = Completer<void>();
      await tester.tap(find.byKey(previewMoveKeys[FrameMove.left]!));
      await tester.pump();
      expect((first.turns, first.refreshing), (1, true));
      final turned = tester.getRect(
          find.descendant(of: find.byKey(framePreviewKey), matching: find.byType(RawImage)));
      expect(turned.width / turned.height, closeTo(4 / 6, .02), reason: 'upright at once');
      // In the strip the frame eases to its new shape, the next one moving over with it.
      final wide = tester.getRect(frame(first)), next = tester.getRect(frame(second));
      await tester.pump(const Duration(milliseconds: 80));
      final easing = tester.getRect(frame(first));
      expect(easing.width, allOf(lessThan(wide.width), greaterThan(wide.height * 4 / 6)));
      expect(tester.getRect(frame(second)).left, lessThan(next.left));
      await tester.pump(const Duration(milliseconds: 800));
      final thumbnail = tester.getRect(frame(first));
      expect(thumbnail.width, lessThan(thumbnail.height), reason: 'and in the strip');
      engine.developGate!.complete();
      engine.developGate = null;
      await wait();
      expect((first.turns, first.refreshing, first.edit!['rotation']), (0, false, 1));
      for (final (move, rotation, flip) in [
        (FrameMove.right, 0, false),
        (FrameMove.mirror, 0, true),
        (FrameMove.upsideDown, 2, false),
      ]) {
        await tester.tap(find.byKey(previewMoveKeys[move]!));
        await wait();
        expect((first.edit!['rotation'], first.edit!['flip']), (rotation, flip), reason: move.name);
      }

      // On another frame the picture is that frame's; off both, it goes.
      await mouse.moveTo(tester.getCenter(frame(second)));
      await wait();
      expect(scan.previewed, same(second));
      expect(find.byKey(framePreviewKey), findsOneWidget);
      await mouse.moveTo(const Offset(600, 60));
      await wait(400);
      expect(scan.previewed, isNull);
      expect(find.byKey(framePreviewKey), findsNothing);

      // A right click on a frame: its menu at the pointer, in place of the large picture.
      await mouse.moveTo(tester.getCenter(frame(first)));
      await wait();
      expect(find.byKey(framePreviewKey), findsOneWidget);
      await tester.tap(frame(first), buttons: kSecondaryButton);
      await wait();
      expect(find.byKey(framePreviewKey), findsNothing);
      expect(scan.editing, isFalse, reason: 'a right click is not a click');
      for (final label in ['Edit', 'Turn Left', 'Turn Right', 'Flip Left for Right', 'Flip Top for Bottom']) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
      expect(find.text('Retake'), findsNothing, reason: 'only the last frame is taken again');
      expect((first.edit!['rotation'], first.edit!['flip']), (2, false));
      await tester.tap(find.text('Turn Right'));
      await wait();
      expect(find.text('Turn Right'), findsNothing, reason: 'the menu goes with the choice');
      expect((first.edit!['rotation'], first.edit!['flip']), (1, false));
      // The last frame's also offers Retake; a press elsewhere puts the menu away.
      await tester.tap(frame(second), buttons: kSecondaryButton);
      await wait();
      expect(find.text('Retake'), findsOneWidget);
      await tester.tapAt(const Offset(600, 60));
      await wait();
      expect(find.text('Retake'), findsNothing);
      expect(scan.editing, isFalse);
      expect(scan.captures.last, same(second));
      await mouse.moveTo(const Offset(600, 60));
      await wait(400);

      // The film, at the side: the frames are developed again as it.
      await tester.tap(find.byKey(scanFilmKey));
      await wait();
      expect(find.text('Automatic: Gold 200'), findsWidgets);
      expect(find.text('Generic Color'), findsOneWidget);
      await tester.tap(find.text('Portra 400'));
      await wait();
      expect(scan.film, 'portra-400');
      expect(scan.captures.map((capture) => capture.film), ['portra-400', 'portra-400']);
      expect(find.text('Portra 400'), findsOneWidget, reason: 'the picker says the film');

      // Scan Setup, under it: what the roll is scanned with and under.
      expect(find.text('Scan Setup'), findsOneWidget);
      expect(find.byKey(scannedWithKey), findsOneWidget);
      await tester.ensureVisible(find.byKey(scannedUnderKey));
      await tester.tap(find.byKey(scannedUnderKey));
      await wait();
      await tester.tap(find.text('Phone or Tablet Screen'));
      await wait();
      expect(scan.scanLight, 'screen');
      expect(find.text('Phone or Tablet Screen'), findsOneWidget, reason: 'the picker says the light');

      // Edit, at the top of the large picture, opens the frame in the editor.
      await mouse.moveTo(tester.getCenter(frame(second)));
      await wait();
      await tester.tap(find.byKey(previewEditKey));
      await wait();
      expect((scan.editing, scan.previewed), (true, null));
      expect(find.byKey(framePreviewKey), findsNothing);
      expect(tester.takeException(), isNull);
      await scan.close();
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('the output medium the session keeps is chosen at the side, under the film',
        (tester) async {
      await window(tester);
      final scan = session();
      editor.stocks = [
        {
          'id': 'gold-200',
          'name': 'Gold 200',
          'readsNegative': true,
          'filmMedium': 'endura',
          'media': [
            {'id': 'screen', 'name': 'Digital Reference'},
            {'id': 'endura', 'name': 'Endura'},
            {'id': 'crystal', 'name': 'Crystal Archive'},
          ],
        },
      ];
      await tester.pumpWidget(host(ListenableBuilder(
        listenable: Listenable.merge([editor, editor.library, scan]),
        builder: (_, _) => ScanSessionView(editor: editor),
      )));
      scan.begin('/rolls');
      await tester.pump();
      await tester.pump();
      engine.show(4);
      await tester.pump();
      await tester.pump();
      Future<void> wait() async {
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 800));
        await tester.pump();
      }

      await tester.tap(find.byKey(captureButtonKey));
      await wait();
      final frame = scan.captures.single;
      PickerField<String> picker() => tester.widget(find.byKey(scanMediumKey));
      expect(find.text('Output Medium'), findsOneWidget);
      expect(picker().value, 'screen', reason: 'for the screen until one is chosen');

      await tester.ensureVisible(find.byKey(scanMediumKey));
      await tester.tap(find.byKey(scanMediumKey));
      await wait();
      expect(find.text('Match Film'), findsOneWidget);
      await tester.tap(find.text('Crystal Archive').last);
      await wait();
      expect((scan.sessionMedium, picker().value), ('crystal', 'crystal'));
      expect(frame.edit!['medium'], 'crystal', reason: 'the frame in the strip is printed on it');

      await tester.tap(find.byKey(scanMediumKey));
      await wait();
      await tester.tap(find.text('Match Film').last);
      await wait();
      expect((scan.sessionMedium, picker().value), (ScanSession.matchFilm, ScanSession.matchFilm));
      expect((frame.edit!['medium'], frame.edit!['mediumFollowsFilm']), ('endura', true));
      expect(tester.takeException(), isNull);
      await scan.close();
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('the strip shows the pictures the folder already had, before any is captured',
        (tester) async {
      await window(tester);
      final scan = session()
        ..listFrames = (folder) async => ['$folder/Roll 12 001.NEF', '$folder/Roll 12 002.NEF'];
      await tester.pumpWidget(host(ListenableBuilder(
        listenable: scan,
        builder: (_, _) => ScanSessionView(editor: editor),
      )));
      scan.begin('/rolls/Roll 12');
      await tester.pump();
      await tester.pump();
      engine.show(4);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byKey(frameStripKey), findsOneWidget);
      for (final name in ['Roll 12 001.NEF', 'Roll 12 002.NEF']) {
        final frame = find.byKey(ValueKey('strip frame /rolls/Roll 12/$name'));
        expect(find.descendant(of: frame, matching: find.byType(RawImage)), findsOneWidget,
            reason: '$name is developed once the strip shows it');
      }
      expect(find.textContaining('captured'), findsNothing);
      expect(tester.widget<QuietButton>(find.byKey(retakeButtonKey)).onPressed, isNull,
          reason: 'nothing captured in this session to take again');

      engine.shot = ['Roll 12 003.NEF'];
      await tester.tap(find.byKey(captureButtonKey));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('1 frame captured'), findsOneWidget);
      expect(scan.captures.map((capture) => capture.name),
          ['Roll 12 001.NEF', 'Roll 12 002.NEF', 'Roll 12 003.NEF']);
      expect(tester.widget<QuietButton>(find.byKey(retakeButtonKey)).onPressed, isNotNull);
      expect(tester.takeException(), isNull);
      await scan.close();
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('the strip moves: it comes up from the window\'s edge, a frame taken opens out at '
        'its end, and the live view\'s tile opens beside the frames', (tester) async {
      await window(tester);
      final scan = session();
      await tester.pumpWidget(host(ListenableBuilder(
        listenable: scan,
        builder: (_, _) => ScanSessionView(editor: editor),
      )));
      scan.begin('/rolls');
      await tester.pump();
      await tester.pump();
      engine.show(4);
      await tester.pump();
      await tester.pump();
      Future<void> until(Finder finder) async {
        for (var i = 0; i < 60 && finder.evaluate().isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(finder, findsOneWidget);
      }

      Finder frame(String name) => find.byKey(ValueKey('strip frame /rolls/$name'));
      // What a frame, or the tile, takes of the strip while it opens out.
      double room(Finder of) => tester
          .getSize(find.ancestor(of: of, matching: find.byType(SizeTransition)).first)
          .width;

      // The first frame comes with the strip, which rises from under the window's edge.
      engine.shot = ['DSC_0042.NEF'];
      await tester.tap(find.byKey(captureButtonKey));
      await until(find.byKey(frameStripKey));
      Rect strip() => tester.getRect(find.byKey(frameStripKey));
      await tester.pump(const Duration(milliseconds: 60));
      expect(strip().bottom, greaterThan(800), reason: 'still coming up');
      expect(strip().top, lessThan(800));
      await tester.pump(const Duration(milliseconds: 1000));
      expect(strip().bottom, 800);
      final had = tester.getSize(frame('DSC_0042.NEF')).width;
      expect(room(frame('DSC_0042.NEF')), had, reason: 'all there, risen with the strip');

      // The next opens out at the end, and is all there a moment later.
      engine.shot = ['DSC_0043.NEF'];
      await tester.tap(find.byKey(captureButtonKey));
      await until(frame('DSC_0043.NEF'));
      await tester.pump(const Duration(milliseconds: 60));
      expect(room(frame('DSC_0043.NEF')), allOf(greaterThan(0), lessThan(had)));
      expect(strip().bottom, 800, reason: 'the strip itself stays where it is');
      await tester.pump(const Duration(milliseconds: 1000));
      expect(room(frame('DSC_0043.NEF')), tester.getSize(frame('DSC_0043.NEF')).width);
      expect(find.text('2 frames captured'), findsOneWidget);

      // A frame shown: the live view's tile opens out at the strip's end, and closes back.
      scan.show(scan.captures.first);
      await until(find.byKey(liveTileKey));
      await tester.pump(const Duration(milliseconds: 60));
      final tile = tester.getSize(find.byKey(liveTileKey)).width;
      expect(room(find.byKey(liveTileKey)), allOf(greaterThan(0), lessThan(tile)));
      await tester.pump(const Duration(milliseconds: 1000));
      expect(room(find.byKey(liveTileKey)), greaterThan(tile));
      scan.show(null);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.byKey(liveTileKey), findsOneWidget, reason: 'closing, not gone at once');
      await tester.pump(const Duration(milliseconds: 1000));
      expect(find.byKey(liveTileKey), findsNothing);
      expect(tester.takeException(), isNull);
      await scan.close();
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('the strip is there at once where the system asks for less motion', (tester) async {
      await window(tester);
      final scan = session();
      await tester.pumpWidget(host(MediaQuery(
        data: const MediaQueryData(size: Size(1200, 800), disableAnimations: true),
        child: ListenableBuilder(
          listenable: scan,
          builder: (_, _) => ScanSessionView(editor: editor),
        ),
      )));
      scan.begin('/rolls');
      await tester.pump();
      await tester.pump();
      engine.show(4);
      await tester.pump();
      await tester.pump();
      Finder frame(String name) => find.byKey(ValueKey('strip frame /rolls/$name'));
      for (final name in ['DSC_0042.NEF', 'DSC_0043.NEF']) {
        engine.shot = [name];
        await tester.tap(find.byKey(captureButtonKey));
        for (var i = 0; i < 60 && frame(name).evaluate().isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        await tester.pump();
        expect(tester.getRect(find.byKey(frameStripKey)).bottom, 800);
        expect(
            tester
                .getSize(find.ancestor(of: frame(name), matching: find.byType(SizeTransition)).first)
                .width,
            tester.getSize(frame(name)).width);
      }
      await tester.pump(const Duration(milliseconds: 1000));
      expect(tester.takeException(), isNull);
      await scan.close();
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('a click on a frame of the strip shows it in the live view\'s place, over a bar '
        'of what can be done to it', (tester) async {
      await window(tester);
      final scan = session();
      await tester.pumpWidget(host(ListenableBuilder(
        listenable: Listenable.merge([editor, editor.library, scan]),
        builder: (_, _) => ScanSessionView(editor: editor),
      )));
      scan.begin('/rolls');
      await tester.pump();
      await tester.pump();
      engine.show(4);
      await tester.pump();
      await tester.pump();
      Future<void> wait([int milliseconds = 800]) async {
        await tester.pump();
        await tester.pump();
        await tester.pump(Duration(milliseconds: milliseconds));
        await tester.pump();
      }

      for (final name in ['DSC_0042.NEF', 'DSC_0043.NEF']) {
        engine.shot = [name];
        await tester.tap(find.byKey(captureButtonKey));
        await wait();
      }
      final first = scan.captures.first, second = scan.captures.last;
      Finder frame(ScanCapture capture) => find.byKey(ValueKey('strip frame ${capture.path}'));
      expect(find.byKey(shownBarKey), findsNothing);

      // A click: the frame is in the live view's place, large, with its bar under it. The bar
      // rises into its place, fading in.
      double barShows() => tester
          .widget<FadeTransition>(
              find.ancestor(of: find.byKey(shownBarKey), matching: find.byType(FadeTransition)).first)
          .opacity
          .value;
      await tester.tap(frame(first));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final rising = tester.getRect(find.byKey(shownBarKey));
      expect(barShows(), allOf(greaterThan(0), lessThan(1)));
      await wait();
      expect(barShows(), 1);
      expect(tester.getRect(find.byKey(shownBarKey)).top, lessThan(rising.top));
      expect(scan.shown, same(first));
      expect(scan.editing, isFalse);
      final picture = tester.getRect(find.byKey(shownFrameKey));
      final bar = tester.getRect(find.byKey(shownBarKey));
      final strip = tester.getRect(find.byKey(frameStripKey));
      expect(picture.height, greaterThan(3 * tester.getRect(frame(first)).height), reason: 'large');
      expect(picture.width / picture.height, closeTo(6 / 4, .02));
      expect((bar.top >= picture.bottom, bar.bottom <= strip.top), (true, true),
          reason: 'the bar floats under the picture, over the strip');
      expect(find.descendant(of: find.byKey(shownBarKey), matching: find.text('DSC_0042.NEF')),
          findsOneWidget);
      expect(find.byKey(shownRetakeKey), findsNothing, reason: 'only the last frame is taken again');
      expect(tester.widget<QuietButton>(find.byKey(shownBeforeKey)).onPressed, isNull);

      // The pointer on the frame showing brings no second large picture.
      final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(600, 60));
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(frame(first)));
      await wait(400);
      expect((scan.previewed, find.byKey(framePreviewKey).evaluate().length), (null, 0));
      await mouse.moveTo(const Offset(600, 60));
      await wait(400);

      // Its turns and flips act at once, as the strip's do.
      engine.developGate = Completer<void>();
      await tester.tap(find.byKey(shownMoveKeys[FrameMove.left]!));
      await tester.pump();
      final turned = tester.getRect(find.byKey(shownFrameKey));
      expect(turned.width / turned.height, closeTo(4 / 6, .02), reason: 'upright at once');
      engine.developGate!.complete();
      engine.developGate = null;
      await wait();
      expect(first.edit!['rotation'], 1);
      await tester.tap(find.byKey(shownMoveKeys[FrameMove.mirror]!));
      await wait();
      expect(first.edit!['flip'], true);

      // The frames beside it, by the bar and by the arrow keys, which leave the focus alone.
      final drives = engine.calls.where((call) => call.startsWith('cameraFocus(')).length;
      await tester.tap(find.byKey(shownAfterKey));
      await wait();
      expect(scan.shown, same(second));
      expect(find.byKey(shownRetakeKey), findsOneWidget);
      expect(tester.widget<QuietButton>(find.byKey(shownAfterKey)).onPressed, isNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await wait();
      expect(scan.shown, same(first));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await wait();
      expect(scan.shown, same(second));
      expect(engine.calls.where((call) => call.startsWith('cameraFocus(')).length, drives);

      // Escape, the bar's close and a click on the frame showing all bring the live view back.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(scan.shown, isNull);
      expect(barShows(), allOf(greaterThan(0), lessThan(1)), reason: 'the bar sinks away');
      await tester.tap(find.byKey(shownEditKey), warnIfMissed: false);
      expect(scan.editing, isFalse, reason: 'and is not pressed while it goes');
      await wait();
      expect((scan.shown, find.byKey(shownBarKey).evaluate().length), (null, 0));
      await tester.tap(frame(second));
      await wait();
      expect(scan.shown, same(second));
      await tester.tap(frame(second));
      await wait();
      expect(scan.shown, isNull);
      await tester.tap(frame(first));
      await wait();
      await tester.tap(find.byKey(shownLiveKey));
      await wait();
      expect(scan.shown, isNull);

      // A capture is set up on the live view: the frame showing gives way to it.
      await tester.tap(frame(first));
      await wait();
      engine.shot = ['DSC_0044.NEF'];
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await wait();
      expect((scan.shown, scan.captures.length), (null, 3));

      expect(tester.takeException(), isNull);
      await scan.close();
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('Edit on the bar of the frame showing opens it in the editor, and Back to Scanning '
        'returns to the live view', (tester) async {
      await window(tester);
      final scan = session();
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
        builder: (_, _) => Column(children: [
          EditorToolbar(commands: commands),
          Expanded(child: ScanSessionView(editor: editor)),
        ]),
      )));
      scan.begin('/rolls');
      await tester.pump();
      await tester.pump();
      engine.show(4);
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byKey(captureButtonKey));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(backToScanningKey), findsNothing);

      await tester.tap(find.byKey(const ValueKey('strip frame /rolls/DSC_0042.NEF')));
      await tester.pump();
      await tester.pump();
      expect(scan.shown, same(scan.captures.single), reason: 'a click shows the frame in the session');
      expect(scan.editing, isFalse);
      // Once its bar has come up.
      await tester.pump(const Duration(milliseconds: 800));
      await tester.tap(find.byKey(shownEditKey));
      await tester.pump();
      await tester.pump();
      expect((scan.open, scan.editing, editor.library.open), (true, true, false));
      expect(scan.shown, isNull);
      expect(find.text('Done'), findsNothing, reason: 'the session is out of sight');
      // Once the bars have changed over.
      Future<void> settled() async {
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
      }

      await settled();
      expect(find.text('Back to Scanning'), findsOneWidget);
      expect(find.byKey(scanButtonKey), findsNothing);

      // From the library too, should the person go there instead.
      editor.library.setOpen(true);
      await settled();
      expect((scan.open, scan.editing), (true, true));
      expect(find.text('Done'), findsNothing);
      expect(find.text('Back to Scanning'), findsOneWidget);
      editor.library.setOpen(false);
      await settled();

      await tester.tap(find.byKey(backToScanningKey));
      await settled();
      expect((scan.open, scan.editing, editor.library.open), (true, false, true));
      expect(find.text('Done'), findsOneWidget);
      expect(find.text('Back to Scanning'), findsNothing);
      expect(find.byKey(const ValueKey('strip frame /rolls/DSC_0042.NEF')), findsOneWidget);
      // The keys are the session's again.
      engine.show(5);
      await tester.pump();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(engine.calls.last, 'cameraFocus(1)');

      expect(tester.takeException(), isNull);
      await scan.close();
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('the frame showing is the editor\'s own picture of it: magnified, cropped and printed '
        'on another medium from its bar, with the live view at the strip\'s end', (tester) async {
      await window(tester);
      final scan = session();
      editor.stocks = [
        {
          'id': 'gold-200',
          'name': 'Gold 200',
          'readsNegative': true,
          'defaultMedium': 'screen',
          'filmMedium': 'endura',
          'media': [
            {'id': 'screen', 'name': 'Digital Reference'},
            {'id': 'endura', 'name': 'Endura Paper'},
            {'id': 'crystal', 'name': 'Crystal Archive'},
          ],
        },
      ];
      await tester.pumpWidget(host(ListenableBuilder(
        listenable: Listenable.merge([editor, editor.library, scan]),
        builder: (_, _) => ScanSessionView(editor: editor),
      )));
      scan.begin('/rolls');
      await tester.pump();
      await tester.pump();
      engine.show(4);
      await tester.pump();
      await tester.pump();
      Future<void> wait([int milliseconds = 800]) async {
        await tester.pump();
        await tester.pump();
        await tester.pump(Duration(milliseconds: milliseconds));
        await tester.pump();
        await tester.pump();
      }

      for (final name in ['DSC_0042.NEF', 'DSC_0043.NEF']) {
        engine.shot = [name];
        await tester.tap(find.byKey(captureButtonKey));
        await wait();
      }
      final first = scan.captures.first, second = scan.captures.last;
      Finder frame(ScanCapture capture) => find.byKey(ValueKey('strip frame ${capture.path}'));
      scan.setFilm('gold-200');
      await wait();
      expect(find.byKey(liveTileKey), findsNothing, reason: 'the live view has its own place');
      expect(editor.documents, isEmpty);

      // Shown, the frame is opened behind the session, which stays as it is.
      await tester.tap(frame(first));
      await tester.pump();
      expect((scan.looking, scan.lookedAt), (true, null));
      expect(find.byKey(shownFrameKey), findsOneWidget, reason: 'its positive stands in meanwhile');
      expect(tester.widget<QuietButton>(find.byKey(shownCropKey)).onPressed, isNull);
      await wait();
      expect([for (final doc in editor.documents) doc.path], [first.path]);
      expect(scan.lookedAt, same(editor.active));
      expect((scan.open, scan.editing, editor.library.open), (true, false, true));

      // Once the editor has a picture of it, its canvas has the place, with the room it has here.
      final image = (await tester.runAsync(() => _positive(Uint8List(0))))!;
      addTearDown(image.dispose);
      editor.active!.importPicture = image;
      editor.setZoom(null);
      await wait();
      expect(find.byKey(shownCanvasKey), findsOneWidget);
      expect(find.byKey(shownFrameKey), findsNothing);
      final canvas = tester.getRect(find.byKey(shownCanvasKey));
      final bar = tester.getRect(find.byKey(shownBarKey));
      expect(editor.view.viewer, canvas.size);
      expect(canvas.bottom <= bar.top, isTrue);

      // The magnification: the scan's pixels and back, by the bar and by the keys.
      String zoom() => tester.widget<QuietButton>(find.byKey(shownZoomKey)).label!;
      expect((editor.zoomed, zoom()), (false, 'Fit'));
      expect(tester.widget<QuietButton>(find.byKey(shownZoomOutKey)).onPressed, isNull);
      await tester.tap(find.byKey(shownZoomKey));
      await wait();
      expect((editor.view.zoom, zoom()), (1, '100%'));
      await tester.tap(find.byKey(shownZoomInKey));
      await wait();
      expect((editor.view.zoom, zoom()), (1.5, '150%'));
      await tester.tap(find.byKey(shownZoomOutKey));
      await wait();
      expect(editor.view.zoom, 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit0);
      await wait();
      expect((editor.zoomed, zoom()), (false, 'Fit'));
      await tester.sendKeyEvent(LogicalKeyboardKey.equal);
      await wait();
      expect(editor.zoomed, isTrue);

      // The crop is the editor's tool, on the whole frame, with the bar its own: the bar eases
      // to the width of what the crop needs.
      final whole = tester.getSize(find.byKey(shownBarKey)).width;
      await tester.tap(find.byKey(shownCropKey));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final easing = tester.getSize(find.byKey(shownBarKey)).width;
      // What the frame's bar held fades out as the crop's fades in, around the turns and flips
      // both have.
      expect(find.byKey(shownBeforeKey), findsOneWidget);
      expect(find.byKey(shownCropDoneKey), findsOneWidget);
      expect(find.byKey(shownMoveKeys[FrameMove.left]!), findsOneWidget);
      await tester.tap(find.byKey(shownEditKey), warnIfMissed: false);
      expect(scan.editing, isFalse, reason: 'what is going is not pressed');
      await wait();
      expect((editor.crop.showing, editor.zoomed), (true, false));
      final cropBar = tester.getSize(find.byKey(shownBarKey)).width;
      expect(cropBar, lessThan(whole));
      expect(easing, allOf(lessThan(whole), greaterThan(cropBar)));
      // Out and back in before the bar has finished changing: it follows without a stumble.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(editor.crop.showing, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(tester.takeException(), isNull);
      await wait();
      expect(editor.crop.showing, isTrue);
      expect(tester.getSize(find.byKey(shownBarKey)).width, cropBar);
      expect(find.byKey(shownCropDoneKey), findsOneWidget);
      expect(find.byKey(shownBeforeKey), findsNothing);
      expect(find.byKey(shownEditKey), findsNothing);
      await tester.tap(find.byKey(shownCropRatioKey));
      await wait();
      await tester.tap(find.text('1:1').last);
      await wait();
      expect(editor.active!.edit['ratio'], '1:1');
      // Escape leaves the crop, not the frame.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await wait();
      expect(editor.crop.showing, isFalse);
      expect(scan.shown, same(first));
      expect(first.edit!['ratio'], '1:1', reason: 'the strip follows');
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await wait();
      expect(editor.crop.showing, isTrue);
      await tester.tap(find.byKey(shownCropDoneKey));
      await wait();
      expect(editor.crop.showing, isFalse);

      // The output medium, as the editor lists it for the frame's film.
      expect(scan.medium, 'screen');
      expect([for (final medium in scan.media) medium.id], ['screen', 'endura', 'crystal']);
      await tester.tap(find.byKey(shownMediumKey));
      await wait();
      expect(find.text('Match Film'), findsWidgets);
      await tester.tap(find.text('Crystal Archive').last);
      await wait();
      expect((editor.active!.edit['medium'], editor.active!.edit['mediumFollowsFilm']),
          ('crystal', false));
      expect(first.edit!['medium'], 'crystal');
      // Undo is the frame's while the session has the keys.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await wait();
      expect(editor.active!.edit['medium'], isNot('crystal'));
      scan.setMedium('crystal');
      scan.setMedium(null);
      await wait();
      expect((scan.mediumMatchesFilm, editor.active!.edit['medium']), (true, 'endura'));

      // The camera goes on at the strip's end, after the last frame.
      final tile = tester.getRect(find.byKey(liveTileKey));
      expect(tile.left >= tester.getRect(frame(second)).right, isTrue);
      expect(find.text('Live View'), findsOneWidget);
      // Its border is the live view's own: red, and heavier than a frame's.
      final edge = (tester.widget<DecoratedBox>(find.byKey(liveTileBorderKey)).decoration
              as BoxDecoration)
          .border! as Border;
      expect(edge.top.width, 2);
      expect((edge.top.color.r > .8, edge.top.color.g < .4), (true, true));
      final before = scan.frame.value;
      engine.show(5);
      await wait();
      expect(identical(scan.frame.value, before), isFalse, reason: 'the live view goes on');

      // The frame beside it: the one the session opened is closed, the next opened, fitted.
      editor.setZoom(2);
      final released = engine.askedFor('release').length;
      await tester.tap(find.byKey(shownAfterKey));
      await tester.pump();
      expect(editor.zoomed, isFalse);
      await wait();
      expect([for (final doc in editor.documents) doc.path], [second.path]);
      expect(engine.askedFor('release').length, greaterThan(released), reason: 'let go');
      expect(first.edit!['medium'], 'endura', reason: 'its edit is kept');
      expect(first.edit!['ratio'], '1:1');

      // The tile brings the live view back, and the editor is left with nothing open.
      await tester.tap(find.byKey(liveTileKey));
      await wait();
      expect((scan.shown, scan.looking), (null, false));
      expect(find.byKey(liveTileKey), findsNothing);
      expect(editor.documents, isEmpty);

      // Edit hands the frame to the editor, which keeps it open when the session is come back to.
      await tester.tap(frame(first));
      await wait();
      await tester.tap(find.byKey(shownEditKey));
      await wait();
      expect((scan.editing, editor.active?.path, editor.documents.length), (true, first.path, 1));
      scan.resume();
      await wait();
      expect((scan.editing, scan.shown, editor.documents.length), (false, null, 1));
      // Shown again and left, a frame the editor had open stays open.
      await tester.tap(frame(first));
      await wait();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await wait();
      expect([for (final doc in editor.documents) doc.path], [first.path]);

      expect(tester.takeException(), isNull);
      await scan.close();
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('the picture area is picked on the live view: its corners and sides drag, and '
        'Done keeps them', (tester) async {
      await window(tester);
      final scan = session();
      await tester.pumpWidget(host(ListenableBuilder(
        listenable: Listenable.merge([editor, editor.library, scan]),
        builder: (_, _) => ScanSessionView(editor: editor),
      )));
      scan.begin('/rolls');
      await tester.pump();
      await tester.pump();
      engine.show(4);
      await tester.pump();
      await tester.pump();
      String button() => tester.widget<PillButton>(find.byKey(pictureAreaKey)).label;
      expect((button(), find.byKey(pictureAreaOverlayKey).evaluate().length), ('Select', 0));
      expect(find.byKey(pictureAreaClearKey), findsNothing);

      await tester.tap(find.byKey(pictureAreaKey));
      await tester.pump();
      expect((scan.selectingArea, button()), (true, 'Done'));
      final picture = tester.getRect(find.byKey(pictureAreaOverlayKey));
      Offset at(double x, double y) =>
          picture.topLeft + Offset(x * picture.width, y * picture.height);
      void near(List<Offset>? area, List<Offset> wanted) {
        expect(area, isNotNull);
        for (var i = 0; i < 4; i++) {
          expect((area![i] - wanted[i]).distance, lessThan(.02), reason: 'corner $i of $area');
        }
      }

      // A corner by itself.
      await tester.dragFrom(at(.1, .1), Offset(.1 * picture.width, .05 * picture.height));
      await tester.pump();
      near(scan.area, const [Offset(.2, .15), Offset(.9, .1), Offset(.9, .9), Offset(.1, .9)]);
      // A side, square to itself, with both its corners.
      await tester.dragFrom(at(.9, .5), Offset(-.1 * picture.width, .2 * picture.height));
      await tester.pump();
      near(scan.area, const [Offset(.2, .15), Offset(.8, .1), Offset(.8, .9), Offset(.1, .9)]);
      // The whole of it from inside, which stops at the picture's edge.
      await tester.dragFrom(at(.5, .5), Offset(.5 * picture.width, 0));
      await tester.pump();
      near(scan.area, const [Offset(.4, .15), Offset(1, .1), Offset(1, .9), Offset(.3, .9)]);
      // The focus point stays where it was: the clicks are the area's.
      expect(engine.count('cameraFocusPoint'), 0);

      // Done keeps it, drawn over the live view; the keys open and close it too.
      await tester.tap(find.byKey(pictureAreaKey));
      await tester.pump();
      expect((scan.selectingArea, button()), (false, 'Adjust'));
      expect(find.byKey(pictureAreaOverlayKey), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.pump();
      expect(scan.selectingArea, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect((scan.selectingArea, scan.open), (false, true));

      await tester.tap(find.byKey(pictureAreaClearKey));
      await tester.pump();
      expect((scan.area, button()), (null, 'Select'));

      expect(tester.takeException(), isNull);
      await scan.close();
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('a camera that takes no pictures from a computer says so', (tester) async {
      await window(tester);
      final scan = session();
      engine.takesPictures = false;
      await tester.pumpWidget(host(ScanSessionView(editor: editor)));
      scan.begin('/rolls');
      await tester.pump();
      await tester.pump();
      expect(scan.camera, ScanCamera.live);
      expect(find.text('This camera does not take pictures from a computer.'), findsOneWidget);
      expect(tester.widget<PillButton>(find.byKey(captureButtonKey)).onPressed, isNull);
      await scan.close();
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

    testWidgets('several cameras, on USB and on the network, are listed to choose from', (tester) async {
      await window(tester);
      final scan = session();
      engine.cameras = [
        {'id': 'usb:1', 'name': 'Nikon Z6III', 'connection': 'usb'},
        {'id': 'net:10.0.0.7:15740', 'name': 'Nikon Z6III', 'connection': 'network'},
      ];
      await tester.pumpWidget(host(ScanSessionView(editor: editor)));
      scan.begin('/rolls');
      await tester.pump();
      await tester.pump();
      // None is taken before the person says which; each says where it is.
      expect((scan.camera, engine.count('cameraOpen')), (ScanCamera.searching, 0));
      expect(find.text('Choose a camera'), findsOneWidget);
      expect(find.text('Nikon Z6III · USB'), findsOneWidget);

      await tester.tap(find.text('Nikon Z6III · Network'));
      await tester.pump();
      await tester.pump();
      expect((scan.camera, scan.overNetwork), (ScanCamera.live, true));
      expect(engine.calls.last, 'cameraOpen(net:10.0.0.7:15740)');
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
