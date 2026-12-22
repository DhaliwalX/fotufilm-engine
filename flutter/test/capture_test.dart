import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/capture.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/histogram_panel.dart';

void main() {
  const capture = {
    'make': 'NIKON CORPORATION',
    'model': 'NIKON Z5_2',
    'lens': 'NIKKOR Z 40mm f/2',
    'focalLength': 40.0,
    'fNumber': 2.8,
    'exposureTime': 0.004,
    'iso': 400,
  };

  test('the exposure reads as a camera writes it', () {
    final info = CaptureInfo.of({'capture': capture})!;
    expect(info.exposure, ['ISO 400', '40 mm', 'ƒ/2.8', '1/250 s']);
    expect(const CaptureInfo(focalLength: 5.7, fNumber: 8).exposure, ['5.7 mm', 'ƒ/8']);
    expect(CaptureInfo.of({'naturalWidth': 10}), isNull);
    expect(shutterLabel(1 / 8000), '1/8000 s');
    expect(shutterLabel(.4), '0.4 s');
    expect(shutterLabel(30), '30 s');
  });

  test('a camera names its maker once', () {
    expect(CaptureInfo.of({'capture': capture})!.camera, 'NIKON Z5_2');
    expect(const CaptureInfo(make: 'SONY', model: 'ILCE-7CM2').camera, 'Sony ILCE-7CM2');
    expect(const CaptureInfo(make: 'Canon', model: 'Canon EOS R5').camera, 'Canon EOS R5');
    expect(const CaptureInfo().camera, isNull);
  });

  Future<void> show(WidgetTester tester, Json descriptor, {double width = 240}) =>
      tester.pumpWidget(MaterialApp(
        home: PaletteScope(
          palette: Palette.light,
          child: Center(
            child: SizedBox(
              width: width,
              child: CaptureLines(
                doc: PhotoDocument(
                    path: 'a.nef', handle: 1, width: 60, height: 40, history: History(const {}))
                  ..descriptor = descriptor,
              ),
            ),
          ),
        ),
      ));

  testWidgets('the exposure, the camera and the lens stand under the histogram', (tester) async {
    await show(tester, {'capture': capture});
    for (final text in ['ISO 400', '40 mm', 'ƒ/2.8', '1/250 s', 'NIKON Z5_2  ·  NIKKOR Z 40mm f/2']) {
      expect(find.text(text), findsOneWidget);
    }
    final height = tester.getSize(find.byType(CaptureLines)).height;

    // One without records keeps the room, so the panel under it stays put between photographs.
    await show(tester, {});
    expect(find.text('No exposure data'), findsOneWidget);
    expect(tester.getSize(find.byType(CaptureLines)).height, closeTo(height, 2));
  });

  testWidgets('a movie shows none', (tester) async {
    await show(tester, {
      'video': {'start': 0, 'duration': 1, 'frameRate': 24},
    });
    expect(tester.getSize(find.byType(CaptureLines)).height, 0);
  });
}
