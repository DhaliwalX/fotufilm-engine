import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/crop_geometry.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/negative_document.dart';
import 'package:fotufilm_flutter/ui/workspace/film_base_sampler.dart';

void expectPoints(List<Offset> actual, List<Offset> expected) {
  expect(actual.length, expected.length);
  for (var i = 0; i < actual.length; i++) {
    expect(actual[i].dx, closeTo(expected[i].dx, 1e-9), reason: 'point $i x');
    expect(actual[i].dy, closeTo(expected[i].dy, 1e-9), reason: 'point $i y');
  }
}

void main() {
  final full = cropPoints(fullCrop());

  group('crop geometry', () {
    test('the edit keeps a whole crop in whole numbers', () {
      expect(cropJson(full), fullCrop());
      expect(cropJson(rectangleCrop(.25, 0, 1, .5)), [
        [.25, 0],
        [1, 0],
        [1, .5],
        [.25, .5],
      ]);
    });

    test('a valid crop is a convex quadrilateral inside the frame', () {
      expect(validCrop(full), isTrue);
      expect(validCrop([full[0], full[2], full[1], full[3]]), isFalse);
      expect(validCrop(rectangleCrop(-.1, 0, 1, 1)), isFalse);
    });

    test('a ratio is the largest centred crop, turned to the frame', () {
      expect(orientedRatio('3:2', 4000, 6000), '2:3');
      expect(orientedRatio('3:2', 6000, 4000), '3:2');
      expect(orientedRatio('4:5', 6000, 4000), '5:4');
      expect(orientedRatio('1:1', 4000, 6000), '1:1');
      expectPoints(cropForRatio('1:1', 6000, 4000), rectangleCrop(1 / 6, 0, 5 / 6, 1));
      expectPoints(cropForRatio('original', 6000, 4000), full);
      final crop = cropForRatio('16:9', 4000, 4000);
      final size = outputSize(crop, const Size(4000, 4000));
      expect(size.width / size.height, closeTo(16 / 9, 1e-9));
    });

    test('rotating and flipping a four-corner crop carries its corners', () {
      final quad = [const Offset(.1, .2), const Offset(.9, .1), const Offset(.8, .9), const Offset(.2, .8)];
      // Four quarter turns come back to the same crop.
      var turned = quad;
      for (var i = 0; i < 4; i++) {
        turned = rotatedCrop(turned);
        expect(validCrop(turned), isTrue);
      }
      expectPoints(turned, quad);
      expectPoints(flippedCrop(flippedCrop(quad)), quad);
      expect(validCrop(flippedCrop(quad)), isTrue);
    });

    test('moving stops at the frame', () {
      final crop = rectangleCrop(.2, .2, .6, .6);
      expectPoints(moveCrop(crop, .1, -.1), rectangleCrop(.3, .1, .7, .5));
      expectPoints(moveCrop(crop, 1, 1), rectangleCrop(.6, .6, 1, 1));
    });

    test('a corner resizes against the opposite one, held to its ratio when locked', () {
      final crop = rectangleCrop(.2, .2, .6, .4);
      expectPoints(
        resizeCrop(crop, CropGrip.bottomRight, const Offset(.8, .9), shape: 'rectangle', locked: false),
        rectangleCrop(.2, .2, .8, .9),
      );
      final locked = resizeCrop(crop, CropGrip.bottomRight, const Offset(.8, .3),
          shape: 'rectangle', locked: true);
      final size = outputSize(locked, const Size(1, 1));
      expect(size.width / size.height, closeTo(2, 1e-9));
      expect(locked[0], const Offset(.2, .2));
      // The top left corner cannot pass the frame's edge.
      expectPoints(
        resizeCrop(crop, CropGrip.topLeft, const Offset(-.5, -.5), shape: 'rectangle', locked: false),
        rectangleCrop(0, 0, .6, .4),
      );
    });

    test('an edge resizes one side, and locked keeps the ratio about the centre', () {
      final crop = rectangleCrop(.2, .2, .6, .4);
      expectPoints(
        resizeCrop(crop, CropGrip.left, const Offset(.1, .9), shape: 'rectangle', locked: false),
        rectangleCrop(.1, .2, .6, .4),
      );
      final locked = resizeCrop(crop, CropGrip.right, const Offset(.8, .3),
          shape: 'rectangle', locked: true);
      expectPoints(locked, rectangleCrop(.2, .15, .8, .45));
      // An edge cannot pass the minimum from the opposite one.
      expectPoints(
        resizeCrop(crop, CropGrip.top, const Offset(.5, .9), shape: 'rectangle', locked: false,
            minimum: const Size(.05, .05)),
        rectangleCrop(.2, .35, .6, .4),
      );
    });

    test('a four-corner crop moves only the corner held, and never folds', () {
      final moved = resizeCrop(full, CropGrip.topRight, const Offset(.8, .1),
          shape: 'corners', locked: false);
      expectPoints(moved, [Offset.zero, const Offset(.8, .1), const Offset(1, 1), const Offset(0, 1)]);
      expect(resizeCrop(full, CropGrip.topRight, const Offset(0, 1), shape: 'corners', locked: false),
          same(full));
      expect(resizeCrop(full, CropGrip.top, const Offset(.5, .5), shape: 'corners', locked: false),
          same(full));
    });

    test('the delivered size follows the turn, the crop and the snap to whole pixels', () {
      final edit = <String, dynamic>{'rotation': 1, 'crop': fullCrop()};
      expect(deliveredSize(6000, 4000, edit), const Size(4000, 6000));
      edit['crop'] = cropJson(rectangleCrop(.1, .1, .6, .35));
      // 4000 x 6000 oriented: 0.5 x 4000 by 0.25 x 6000.
      expect(deliveredSize(6000, 4000, edit), const Size(2000, 1500));
      expect(deliveredSize(6000, 4000, edit, uncropped: true), const Size(4000, 6000));
      // A rectangle that cuts through pixels grows to whole ones.
      edit
        ..['rotation'] = 0
        ..['crop'] = cropJson(rectangleCrop(.09999, 0, .5, 1));
      expect(deliveredSize(10, 10, edit), const Size(5, 10));
      // Straightened, it is sampled as drawn.
      edit['straighten'] = 3;
      expect(deliveredSize(10, 10, edit), const Size(4, 10));
    });
  });

  group('crop tool', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    late EditorModel editor;

    setUp(() async {
      editor = EditorModel(await Catalogue.load());
      editor.documents.add(PhotoDocument(
        path: '/photo.png',
        handle: 1,
        width: 6000,
        height: 4000,
        history: History(defaultEdit(editor.catalogue)),
      ));
      editor.activeIndex = 0;
    });

    test('open, the shown picture is the whole frame without the crop', () {
      editor.crop.setRatio('1:1');
      expect(editor.renderOptions(editor.active!), isEmpty);
      expect(editor.photoSize, const Size(4000, 4000));
      editor.toggleTool(Panel.crop);
      expect(editor.crop.showing, isTrue);
      final options = editor.renderOptions(editor.active!);
      expect(options['cropMode'], isTrue);
      expect((options['edit'] as Json)['crop'], fullCrop());
      expect((options['edit'] as Json)['ratio'], 'free');
      expect(editor.photoSize, const Size(6000, 4000));
      // The tool shows only while the inspector does.
      editor.toggleInspector();
      expect(editor.crop.showing, isFalse);
    });

    test('a ratio on a portrait frame turns, and the crop size reports it', () {
      editor.crop.rotateLeft();
      expect(editor.crop.frame, const Size(4000, 6000));
      editor.crop.setRatio('3:2');
      expect(editor.edit['ratio'], '3:2');
      expect(editor.crop.cropSize, const Size(4000, 6000));
      editor.crop.setRatio('16:9');
      expect(editor.crop.cropSize, const Size(3375, 6000));
    });

    test('rotating and flipping keep the crop on what it framed', () {
      editor.crop.setRatio('3:2');
      editor.crop.setCrop(rectangleCrop(.1, .2, .7, .5));
      editor.crop.rotateLeft();
      expect((editor.edit['rotation'], editor.edit['ratio']), (1, '3:2'));
      expectPoints(editor.crop.points, rectangleCrop(.2, .3, .5, .9));
      expect(editor.crop.cropSize, const Size(1200, 3600));
      editor.crop.rotateRight();
      expect(editor.edit['crop'], cropJson(rectangleCrop(.1, .2, .7, .5)));
      editor.crop.rotateRight();
      expectPoints(editor.crop.points, rectangleCrop(.5, .1, .8, .7));
      // All the way round, it is the very same crop.
      for (var i = 0; i < 3; i++) {
        editor.crop.rotateRight();
      }
      expect(editor.edit['rotation'], 0);
      expect(editor.edit['crop'], cropJson(rectangleCrop(.1, .2, .7, .5)));
      // Visually turning a mirrored frame 90° left increments stored rotation in reverse (0 → 3).
      editor.crop.flip();
      editor.crop.rotateLeft();
      expect(editor.edit['rotation'], 3);
      expectPoints(editor.crop.points, rectangleCrop(.2, .1, .5, .7));
      // An untouched frame stays untouched.
      editor.crop.reset();
      editor.crop.rotateLeft();
      expect(editor.edit['crop'], fullCrop());
      expect(editor.edit['ratio'], 'free');
    });

    test('what is placed on the picture moves with it', () {
      editor.change({
        'straighten': 4,
        'perspectiveV': 10,
        'perspectiveH': -5,
        'meterRegion': [.1, .2, .3, .4],
        'selective': {'kind': 'subject', 'point': [.25, .75]},
        'printFrameFraming': [.5, 0],
      });
      final before = editor.edit;
      List<Object?> placed() => [
            for (final key in ['straighten', 'perspectiveV', 'perspectiveH', 'meterRegion'])
              editor.edit[key],
            (editor.edit['selective'] as Map)['point'],
            editor.edit['printFrameFraming'],
          ];
      final start = placed();
      editor.crop.rotateLeft();
      expect(placed(), [4, -5, -10, [.2, .6, .4, .3], [.75, .75], [0, -.5]]);
      editor.crop.rotateRight();
      expect(placed(), start);
      editor.crop.flipHorizontal();
      expect(placed(), [-4, 10, 5, [.6, .2, .3, .4], [.75, .75], [-.5, 0]]);
      editor.crop.flipHorizontal();
      editor.crop.flipVertical();
      expect(placed(), [-4, -10, -5, [.1, .4, .3, .4], [.25, .25], [.5, 0]]);
      editor.crop.flipVertical();
      expect(placed(), start);
      expect(sameEdit(editor.edit, before), isTrue);
    });

    test('each change is one step, and Reset returns the untouched edit', () {
      editor.crop.setCrop(rectangleCrop(.1, .1, .9, .9));
      for (final v in [1.0, 2.0, 3.5]) {
        editor.crop.setGeometry('straighten', v);
      }
      editor.endEdit();
      editor.crop.setGeometry('perspectiveV', 10);
      editor.endEdit();
      expect(editor.active!.history.past.length, 3);
      expect(editor.edit['straighten'], 3.5);
      editor.undo();
      expect(editor.edit['perspectiveV'], 0);
      editor.undo();
      expect(editor.edit['straighten'], 0);
      editor.redo();
      editor.redo();
      editor.crop.reset();
      expect(editor.edited, isFalse);
    });

    test('Done leaves for the stage the tool was opened from, and zoom waits', () {
      editor.setPanel(Panel.print);
      editor.setZoom(2);
      expect(editor.zoomed, isTrue);
      editor.crop.toggle();
      expect(editor.panel, Panel.crop);
      expect(editor.zoomed, isFalse);
      editor.setZoom(2);
      expect(editor.zoomed, isFalse);
      editor.crop.done();
      expect(editor.panel, Panel.print);
      expect(editor.crop.showing, isFalse);
    });
  });

  group('a scanned negative\'s picture area', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    late EditorModel editor;
    final quad = [const Offset(.1, .2), const Offset(.9, .1), const Offset(.8, .9), const Offset(.2, .8)];

    setUp(() async {
      editor = EditorModel(await Catalogue.load());
      editor.documents.add(PhotoDocument(
        path: '/roll/frame.dng',
        handle: 1,
        width: 6000,
        height: 4000,
        history: History({...defaultEdit(editor.catalogue), 'negative': newNegative('white', 2)}),
      ));
      editor.activeIndex = 0;
    });

    test('picking shows the whole frame, with the corners where an unpicked frame measures', () {
      final scans = editor.negatives;
      expect(scans.pickedArea, isNull);
      editor.setZoom(2);
      scans.toggleArea();
      expect(scans.selectingArea, isTrue);
      expect(editor.framing, isTrue);
      expect(editor.zoomed, isFalse);
      editor.setZoom(2);
      expect(editor.zoomed, isFalse);
      final options = editor.renderOptions(editor.active!);
      expect(options['cropMode'], isTrue);
      expect((options['edit'] as Json)['crop'], fullCrop());
      expectPoints(scans.areaPoints, rectangleCrop(.1, .1, .9, .9));
      // Nothing is kept until a corner moves or the tool is done with.
      expect(editor.active!.history.past, isEmpty);
      expect(scans.pickedArea, isNull);
      scans.toggleArea();
      expect(scans.selectingArea, isFalse);
      expectPoints(scans.pickedArea!, rectangleCrop(.1, .1, .9, .9));
      expect(editor.renderOptions(editor.active!), isEmpty);
    });

    test('a cropped frame starts on its crop, and Escape keeps nothing', () {
      final scans = editor.negatives;
      editor.crop.setCrop(rectangleCrop(.2, .1, .7, .8));
      scans.toggleArea();
      expectPoints(scans.areaPoints, rectangleCrop(.2, .1, .7, .8));
      scans.leaveArea();
      expect(scans.selectingArea, isFalse);
      expect(scans.pickedArea, isNull);
    });

    test('each corner let go is one step, and a shape that folds is refused', () {
      final scans = editor.negatives;
      scans.toggleArea();
      scans.setArea(quad);
      expectPoints(scans.pickedArea!, quad);
      expect(editor.edit['negative']['area'], cropJson(quad));
      scans.setArea([quad[0], quad[2], quad[1], quad[3]]);
      expectPoints(scans.pickedArea!, quad);
      editor.undo();
      expect(scans.pickedArea, isNull);
      editor.redo();
      scans.clearArea();
      expect(scans.pickedArea, isNull);
      expect(editor.edit['negative']['area'], isNull);
    });

    test('the area turns with the frame, and Reset Crop turns it back', () {
      final scans = editor.negatives;
      scans.setArea(quad);
      editor.crop.rotateLeft();
      expectPoints(scans.pickedArea!, rotatedCrop(quad));
      editor.crop.flip();
      expectPoints(scans.pickedArea!, flippedCrop(rotatedCrop(quad)));
      editor.crop.rotateLeft();
      expect(validCrop(scans.pickedArea!), isTrue);
      editor.crop.reset();
      expect(editor.edit['rotation'], 0);
      expect(editor.edit['flip'], isFalse);
      expectPoints(scans.pickedArea!, quad);
    });

    test('the crop tool and the samplers take the photograph from it', () {
      final scans = editor.negatives;
      scans.toggleArea();
      editor.toggleTool(Panel.crop);
      expect(scans.selectingArea, isFalse);
      editor.crop.leave();
      scans.toggleArea();
      scans.setSampling(true);
      expect(scans.selectingArea, isFalse);
      expect(scans.picking, 'border');
    });

    test('clear film is picked with a click or a drawn rectangle, one at a time', () {
      final scans = editor.negatives;
      scans.setPicking('borderArea');
      expect(scans.pickingArea, isTrue);
      expect(scans.sampling, isTrue);
      scans.setSampling(true);
      expect(scans.picking, 'border');
      expect(scans.pickingArea, isFalse);
      scans.setPicking('borderArea');
      scans.toggleArea();
      expect(scans.picking, isNull);
      expect(scans.selectingArea, isTrue);
      scans.setPicking('borderArea');
      expect(scans.selectingArea, isFalse);
      // A drag is the rectangle between its ends as shares of the picture, held inside it;
      // one too small to be meant is none.
      const size = Size(400, 200);
      expect(drawnArea(const Offset(300, 150), const Offset(100, 50), size),
          const Rect.fromLTRB(.25, .25, .75, .75));
      expect(drawnArea(const Offset(-40, 20), const Offset(100, 500), size),
          const Rect.fromLTRB(0, .1, .25, 1));
      expect(drawnArea(const Offset(100, 50), const Offset(102, 150), size), isNull);
      expect(drawnArea(const Offset(100, 50), const Offset(300, 150), Size.zero), isNull);
    });

    test('density strength moves as one step and keeps the scan\'s own as none', () {
      final scans = editor.negatives;
      for (final v in [1.1, 1.2, 1.25]) {
        scans.setDensity(v);
      }
      editor.endEdit();
      expect(editor.edit['negative']['density'], 1.25);
      expect(editor.active!.history.past.length, 1);
      scans.setDensity(1);
      editor.endEdit();
      expect(editor.edit['negative']['density'], isNull);
      editor.undo();
      expect(editor.edit['negative']['density'], 1.25);
    });

    test('a photograph that is no negative has no area to pick', () {
      editor.documents[0] = PhotoDocument(
        path: '/photo.png',
        handle: 2,
        width: 6000,
        height: 4000,
        history: History(defaultEdit(editor.catalogue)),
      );
      editor.negatives.toggleArea();
      expect(editor.negatives.selectingArea, isFalse);
      editor.crop.rotateLeft();
      expect(editor.edit.containsKey('negative') && editor.edit['negative'] != null, isFalse);
    });
  });
}
