import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/negative_document.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async => catalogue = await Catalogue.load());

  /// An editor showing the first of three scans: two frames of one roll and one of another.
  EditorModel roll() {
    final editor = EditorModel(catalogue);
    for (final path in ['/roll/1.tif', '/roll/2.tif', '/other/3.tif']) {
      editor.documents.add(PhotoDocument(
          path: path,
          handle: editor.documents.length + 1,
          width: 600,
          height: 400,
          history: History(defaultEdit(catalogue)
            ..['stock'] = 'gold200'
            ..['negative'] = newNegative('white', 2)))
        ..negativeScan = const {});
    }
    editor.activeIndex = 0;
    return editor;
  }

  test('a film chosen on This Frame is the shown frame\'s alone', () {
    final editor = roll()..chooseStock('portra400');
    expect([for (final d in editor.documents) d.edit['stock']],
        ['portra400', 'gold200', 'gold200']);
  });

  test('Whole Roll puts the film on the roll, then every film chosen after it', () {
    final editor = roll()..chooseStock('portra400');
    editor.negatives.setFilmOnWholeRoll(true);
    expect([for (final d in editor.documents) d.edit['stock']],
        ['portra400', 'portra400', 'gold200']);
    editor.chooseStock('ultramax400');
    expect([for (final d in editor.documents) d.edit['stock']],
        ['ultramax400', 'ultramax400', 'gold200']);
    // The other frame takes each film as a step of its own history.
    expect(editor.documents[1].history.past.length, 2);
  });

  test('Whole Roll shares Scan Setup with the roll and leaves the rest of the reading', () {
    final editor = roll();
    editor.documents[1].history.present['negative']['border'] = [1, 2, 3];
    editor.negatives.readSetup({'scanLight': 'screen'});
    expect((editor.documents[1].edit['negative'] as Map)['scanLight'], 'white');
    editor.negatives.setSetupOnWholeRoll(true);
    editor.negatives.readSetup({'camera': 'scanner'});
    final other = editor.documents[1].edit['negative'] as Map;
    expect([other['scanLight'], other['camera'], other['border']],
        ['screen', 'scanner', [1, 2, 3]]);
    expect((editor.documents[2].edit['negative'] as Map)['scanLight'], 'white');
  });
}
