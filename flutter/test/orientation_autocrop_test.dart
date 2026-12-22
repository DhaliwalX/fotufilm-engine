import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show DefaultMaterialLocalizations;
import 'package:fotufilm_flutter/app/commands.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/crop.dart';
import 'package:fotufilm_flutter/model/crop_geometry.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/renderer.dart';
import 'package:fotufilm_flutter/ui/inspector/controls.dart';
import 'package:fotufilm_flutter/ui/inspector/crop_panel.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/orientation_motion.dart';
import 'package:fotufilm_flutter/ui/workspace/toolbar.dart';
import 'package:vector_math/vector_math_64.dart' show Vector3;

/// Exact 2D dihedral matrix of the engine's forward transform `T(rotation, flip) = F^flip * R(rotation)`.
Matrix4 _engineMatrix(int rotation, bool flip) {
  final r = ((rotation % 4) + 4) % 4;
  final angle = -r * (math.pi / 2);
  final c = math.cos(angle);
  final s = math.sin(angle);
  final fx = flip ? -1.0 : 1.0;
  return Matrix4(
    fx * c, s, 0, 0,
    -fx * s, c, 0, 0,
    0, 0, 1, 0,
    0, 0, 0, 1,
  );
}

void _expectMatrixClose(Matrix4 actual, Matrix4 expected, {String? reason}) {
  for (final p in [Vector3(1, 0, 0), Vector3(0, 1, 0), Vector3(0.37, -0.81, 0)]) {
    final a = actual.transformed3(p);
    final e = expected.transformed3(p);
    expect(a.x, closeTo(e.x, 1e-6), reason: '${reason ?? ''} x for $p');
    expect(a.y, closeTo(e.y, 1e-6), reason: '${reason ?? ''} y for $p');
  }
}

class _FakeEngine implements EngineConnection {
  _FakeEngine();

  int renderCalls = 0;
  int autoCropCalls = 0;
  Json? autoCropReply;

  @override
  Map<String, dynamic> get capabilities => const {};

  @override
  int? get address => null;

  @override
  bool get exportsInBackground => false;

  @override
  bool get opensPaths => true;

  @override
  bool get picturesAreDisplayP3 => false;

  @override
  void cancel() {}

  @override
  void cancelBackground() {}

  @override
  Future<EngineReply> call(String method, [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    if (method == 'render') {
      renderCalls++;
      return EngineReply(<String, dynamic>{
        'width': 100,
        'height': 80,
        'renderMilliseconds': 1.0,
      }, null);
    }
    if (method == 'autoCrop') {
      autoCropCalls++;
      return EngineReply(
        autoCropReply ??
            <String, dynamic>{
              'detected': true,
              'alreadyCropped': false,
              'cropShape': 'rectangle',
              'angleDegrees': 0,
              'crop': [
                [0.1, 0.05],
                [0.9, 0.05],
                [0.9, 0.95],
                [0.1, 0.95],
              ],
              'source': 'photoBorder',
            },
        null,
      );
    }
    return EngineReply(<String, dynamic>{}, null);
  }

  @override
  Future<EngineReply> callWithProgress(
    String method,
    Map<String, dynamic> params,
    void Function(Map<String, dynamic> progress) onProgress,
  ) =>
      call(method, params);

  @override
  Future<EngineReply> callInBackground(
    String method,
    Map<String, dynamic> params, [
    void Function(Map<String, dynamic> progress)? onProgress,
  ]) =>
      call(method, params);

  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) =>
      call(method, params);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('OrientationMotion dihedral & spring rebase math', () {
    test('safeCos never drops below minScale so macOS AppKitView never collapses', () {
      for (var deg = -720; deg <= 720; deg++) {
        final c = OrientationMotion.safeCos(deg * math.pi / 180.0);
        expect(c.abs(), greaterThanOrEqualTo(OrientationMotion.minScale));
      }
    });

    test('every FrameMove from every D4 state matches movedEdit exactly', () {
      for (var rot = 0; rot < 4; rot++) {
        for (final flip in const [false, true]) {
          for (final move in FrameMove.values) {
            final start = <String, dynamic>{'rotation': rot, 'flip': flip, 'crop': fullCrop()};
            final next = movedEdit(start, move);
            final pose = OrientationMotion.applyMove(const OrientationPose(), move);
            final composed = OrientationMotion.matrix(
                  angle: pose.angle,
                  flipX: pose.flipX,
                  flipY: pose.flipY,
                ) *
                _engineMatrix(rot, flip);
            _expectMatrixClose(
              composed,
              _engineMatrix((next['rotation'] as int), next['flip'] == true),
              reason: 'from=($rot,$flip) move=$move',
            );
          }
        }
      }
    });

    test('500 random move/jump/mid-flight-rebase sequences preserve exact pixel continuity', () {
      final rng = math.Random(42);
      var shownRot = 0;
      var shownFlip = false;
      var editRot = 0;
      var editFlip = false;
      var pose = const OrientationPose();

      for (var step = 0; step < 500; step++) {
        final action = rng.nextInt(6);
        if (action < 4) {
          final move = FrameMove.values[action];
          final next = movedEdit({'rotation': editRot, 'flip': editFlip, 'crop': fullCrop()}, move);
          editRot = next['rotation'] as int;
          editFlip = next['flip'] == true;
          pose = OrientationMotion.applyMove(pose, move);
        } else if (action == 4) {
          // Indirect jump (Undo / Reset / Load Edits) to an arbitrary D4 state.
          final newRot = rng.nextInt(4);
          final newFlip = rng.nextBool();
          pose = OrientationMotion.applyIndirectJump(
            pose,
            oldEditRot: editRot,
            oldEditFlip: editFlip,
            newEditRot: newRot,
            newEditFlip: newFlip,
          );
          editRot = newRot;
          editFlip = newFlip;
        } else {
          // Mid-flight buffer rebase to current edit orientation while spring is mid-motion.
          final curA = pose.angle + (rng.nextDouble() - 0.5) * 1.2;
          final curX = pose.flipX + (rng.nextDouble() - 0.5) * 1.2;
          final curY = pose.flipY + (rng.nextDouble() - 0.5) * 1.2;
          final beforeMatrix =
              OrientationMotion.matrix(angle: curA, flipX: curX, flipY: curY) *
                  _engineMatrix(shownRot, shownFlip);

          final rebased = OrientationMotion.rebase(
            oldShownRot: shownRot,
            oldShownFlip: shownFlip,
            newShownRot: editRot,
            newShownFlip: editFlip,
            curAngle: curA,
            velAngle: 1.5,
            targetAngle: pose.angle,
            curFlipX: curX,
            velFlipX: -2.0,
            targetFlipX: pose.flipX,
            curFlipY: curY,
            velFlipY: 0.75,
            targetFlipY: pose.flipY,
          );
          shownRot = editRot;
          shownFlip = editFlip;
          pose = OrientationPose(
            angle: rebased.targetAngle,
            flipX: rebased.targetFlipX,
            flipY: rebased.targetFlipY,
          );
          final afterMatrix = OrientationMotion.matrix(
                angle: rebased.curAngle,
                flipX: rebased.curFlipX,
                flipY: rebased.curFlipY,
              ) *
              _engineMatrix(shownRot, shownFlip);
          // Visual continuity at the exact frame the new buffer arrives!
          _expectMatrixClose(afterMatrix, beforeMatrix, reason: 'mid-flight rebase step $step');
          // Target should now be identity since shown caught up to edit!
          expect(pose.isIdentity, isTrue, reason: 'settled target identity step $step');
        }

        // At every step, target pose over shown buffer equals target edit orientation!
        final targetMatrix = OrientationMotion.matrix(
              angle: pose.angle,
              flipX: pose.flipX,
              flipY: pose.flipY,
            ) *
            _engineMatrix(shownRot, shownFlip);
        _expectMatrixClose(targetMatrix, _engineMatrix(editRot, editFlip),
            reason: 'target invariant step $step');
      }
    });
  });

  group('CropTool fast orientation & autoCrop', () {
    late EditorModel editor;
    late _FakeEngine engine;

    setUp(() async {
      final catalogue = await Catalogue.load();
      engine = _FakeEngine();
      editor = EditorModel(catalogue)..engine = engine;
      editor.renderer = Renderer(engine: engine, catalogue: catalogue, host: editor);
      editor.documents.add(PhotoDocument(
        path: '/photo.png',
        handle: 1,
        width: 6000,
        height: 4000,
        history: History(defaultEdit(catalogue)),
      ));
      editor.activeIndex = 0;
    });

    tearDown(() {
      editor.renderer?.cancelDeferred();
    });

    test('flipVertical preserves rectangular crop and mirrors coordinates vertically', () {
      editor.crop.setCrop(rectangleCrop(0.1, 0.2, 0.8, 0.5));
      editor.crop.flipVertical();
      expect(editor.edit['rotation'], 2);
      expect(editor.edit['flip'], isTrue);
      final pts = editor.crop.points;
      expect(pts[0].dx, closeTo(0.1, 1e-6));
      expect(pts[0].dy, closeTo(0.5, 1e-6));
      expect(pts[2].dx, closeTo(0.8, 1e-6));
      expect(pts[2].dy, closeTo(0.8, 1e-6));
      // Flipping vertically a second time restores exact original orientation and crop.
      editor.crop.flipVertical();
      expect(editor.edit['rotation'], 0);
      expect(editor.edit['flip'], isFalse);
      final back = editor.crop.points;
      expect(back[0].dy, closeTo(0.2, 1e-6));
      expect(back[2].dy, closeTo(0.5, 1e-6));
    });

    test('rapid rotate/flip bursts coalesce into a single render, and double-flip renders 0 times',
        () async {
      // Establish initial rendered signature.
      editor.renderer!.schedule();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final baseline = engine.renderCalls;
      expect(baseline, 1);

      // Rapid 3-tap burst (270°) triggers only ONE coalesced render after debounce.
      editor.crop.rotateRight();
      editor.crop.rotateRight();
      editor.crop.rotateRight();
      expect(engine.renderCalls, baseline);
      await Future<void>.delayed(const Duration(milliseconds: 240));
      expect(engine.renderCalls, baseline + 1);
      expect(editor.edit['rotation'], 1);

      // Rapid double flip back to identical edit triggers ZERO renders!
      final beforeDoubleFlip = engine.renderCalls;
      editor.crop.flipHorizontal();
      editor.crop.flipHorizontal();
      await Future<void>.delayed(const Duration(milliseconds: 240));
      expect(engine.renderCalls, beforeDoubleFlip);
    });

    test('autoCrop orients detected rectangle into rotated frame and resets straighten', () async {
      editor.crop.rotateLeft();
      editor.crop.setGeometry('straighten', 2.5);
      editor.endEdit();

      await editor.crop.autoCrop();
      expect(engine.autoCropCalls, 1);
      expect(editor.edit['cropShape'], 'rectangle');
      expect(editor.edit['straighten'], 0);
      // Raw [0.1..0.9] x [0.05..0.95] rotated 90° left -> [0.05..0.95] x [0.1..0.9].
      final pts = editor.crop.points;
      expect(pts[0].dx, closeTo(0.05, 1e-6));
      expect(pts[0].dy, closeTo(0.10, 1e-6));
      expect(pts[2].dx, closeTo(0.95, 1e-6));
      expect(pts[2].dy, closeTo(0.90, 1e-6));
    });

    test('autoCrop surfaces a non-intrusive note when already cropped', () async {
      engine.autoCropReply = const {
        'detected': false,
        'alreadyCropped': true,
        'cropShape': 'rectangle',
        'angleDegrees': 0,
        'crop': [
          [0, 0],
          [1, 0],
          [1, 1],
          [0, 1],
        ],
        'source': 'none',
      };
      await editor.crop.autoCrop();
      expect(editor.crop.autoCropNote, isNotNull);
      expect(editor.edit['crop'], fullCrop());
    });

    test('autoCrop applies full-bleed scene perspective and orients it for rotated frames',
        () async {
      editor.crop.rotateLeft(); // rotation = 1
      engine.autoCropReply = const {
        'detected': true,
        'alreadyCropped': false,
        'cropShape': 'rectangle',
        'angleDegrees': -3.2,
        'straighten': -3.2,
        'perspectiveV': -12.0,
        'perspectiveH': 4.0,
        'crop': [
          [0, 0],
          [1, 0],
          [1, 1],
          [0, 1],
        ],
        'source': 'scenePerspective',
      };
      await editor.crop.autoCrop();
      expect(editor.edit['crop'], fullCrop());
      expect(editor.edit['straighten'], closeTo(-3.2, 1e-6));
      // Rotated 90° left maps raw (V=-12, H=+4) -> oriented (V=-4, H=-12).
      expect(editor.edit['perspectiveV'], closeTo(-4.0, 1e-6));
      expect(editor.edit['perspectiveH'], closeTo(-12.0, 1e-6));
    });
  });

  group('Toolbar, Crop Panel, and Icons UI', () {
    late EditorModel editor;
    late EditorCommands commands;

    setUp(() async {
      await IconLibrary.load();
      final catalogue = await Catalogue.load();
      final engine = _FakeEngine();
      editor = EditorModel(catalogue)..engine = engine;
      editor.documents.add(PhotoDocument(
        path: '/photo.png',
        handle: 1,
        width: 6000,
        height: 4000,
        history: History(defaultEdit(catalogue)),
      ));
      editor.activeIndex = 0;
      void noop() {}
      commands = EditorCommands(
        editor,
        CommandActions(
          open: noop,
          export: noop,
          copySettings: noop,
          savePreset: noop,
          managePresets: noop,
          importLooks: noop,
        ),
      );
    });

    test('IconLibrary resolves bespoke crop, autoCrop, rotate and flip icons', () {
      const palette = Palette.light;
      expect(IconLibrary.shared.glyph('fotu.tab.geometry', palette), contains('M6.5 3.5V16.25'));
      expect(IconLibrary.shared.symbol('autoCrop'), contains('M12 7.5L13.15'));
      expect(IconLibrary.shared.symbol('rotateLeft'), contains('M19.75 15.25'));
      expect(IconLibrary.shared.symbol('rotateRight'), contains('M4.25 15.25'));
      expect(IconLibrary.shared.symbol('flipHorizontal'), contains('M12 3.75V20.25'));
      expect(IconLibrary.shared.symbol('flipVertical'), contains('M3.75 12H20.25'));
    });

    testWidgets('desktop toolbar exposes rotate and flip buttons cleanly without overflow',
        (tester) async {
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      for (final width in const [1200.0, 840.0]) {
        tester.view.physicalSize = Size(width, 800);
        editor.layout.window = width;
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: PaletteScope(
              palette: Palette.light,
              child: Align(
                alignment: Alignment.topCenter,
                child: SizedBox(width: width, child: EditorToolbar(commands: commands)),
              ),
            ),
          ),
        );
        expect(find.byKey(const ValueKey('toolbar-rotate-left')), findsOneWidget);
        expect(find.byKey(const ValueKey('toolbar-rotate-right')), findsOneWidget);
        expect(find.byKey(const ValueKey('toolbar-flip-horizontal')), findsOneWidget);
        expect(find.byKey(const ValueKey('toolbar-flip-vertical')), findsOneWidget);
        expect(tester.takeException(), isNull);
      }

      await tester.tap(find.byKey(const ValueKey('toolbar-rotate-right')));
      await tester.pump(const Duration(milliseconds: 60));
      expect(editor.edit['rotation'], 3);

      await tester.tap(find.byKey(const ValueKey('toolbar-flip-horizontal')));
      await tester.pump(const Duration(milliseconds: 60));
      expect(editor.edit['flip'], isTrue);

      await tester.tap(find.byKey(const ValueKey('toolbar-flip-vertical')));
      await tester.pump(const Duration(milliseconds: 60));
      expect(editor.edit['rotation'], 1);
      expect(editor.edit['flip'], isFalse);

      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('desktop crop panel shows Auto Crop and omits desktop Orientation buttons',
        (tester) async {
      editor.layout.window = 1200;
      await tester.pumpWidget(
        Localizations(
          locale: const Locale('en'),
          delegates: const [
            DefaultWidgetsLocalizations.delegate,
            DefaultMaterialLocalizations.delegate,
          ],
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: PaletteScope(
              palette: Palette.light,
              child: ListView(children: cropPanel(InspectorControls(editor))),
            ),
          ),
        ),
      );
      expect(find.byKey(const ValueKey('crop-auto-crop')), findsOneWidget);
      expect(find.text('Auto Crop'), findsOneWidget);
      expect(find.text('Orientation'), findsNothing);
      expect(find.text('Rotate Left'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('crop-auto-crop')));
      await tester.pumpAndSettle();
      expect(editor.crop.points[0].dx, closeTo(0.1, 1e-6));
    });

    testWidgets('the phone crop page has its tools as icons, under no headings', (tester) async {
      tester.view
        ..physicalSize = const Size(329, 1200)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        Localizations(
          locale: const Locale('en'),
          delegates: const [
            DefaultWidgetsLocalizations.delegate,
            DefaultMaterialLocalizations.delegate,
          ],
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: PaletteScope(
              palette: phonePalette,
              child: ListView(children: cropPage(InspectorControls(editor))),
            ),
          ),
        ),
      );
      for (final heading in ['Orientation', 'Crop', 'Perspective', 'Finish', 'Done']) {
        expect(find.text(heading), findsNothing, reason: heading);
      }
      for (final tool in [
        'Rotate Left',
        'Rotate Right',
        'Flip Horizontal',
        'Flip Vertical',
        'Auto Crop',
        'Four-Corner Crop',
      ]) {
        expect(find.text(tool), findsNothing, reason: tool);
        expect(find.bySemanticsLabel(tool), findsOneWidget, reason: tool);
      }
      final turned = editor.edit['rotation'];
      await tester.tap(find.bySemanticsLabel('Rotate Right'));
      await tester.pumpAndSettle();
      expect(editor.edit['rotation'], isNot(turned));
      expect(tester.takeException(), isNull);
    });
  });
}
