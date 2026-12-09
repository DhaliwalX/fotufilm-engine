import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async => catalogue = await Catalogue.load());

  /// An editor whose strip holds four photos of one folder, the second and third open and the
  /// second shown; the others wait.
  Future<EditorModel> strip() async {
    final editor = EditorModel(catalogue);
    final paths = [for (final n in ['1', '2', '3', '4']) '/roll/$n.tif'];
    await editor.strip.openRoll(
        [for (final p in paths) PhotoFile(p.split('/').last, path: p, negative: true)],
        shown: paths[1]);
    for (final path in paths.sublist(1, 3)) {
      editor.documents.add(PhotoDocument(
          path: path,
          handle: editor.documents.length + 1,
          width: 600,
          height: 400,
          history: History(defaultEdit(catalogue))));
    }
    editor.activeIndex = 0;
    return editor;
  }

  List<String> chosen(EditorModel editor) =>
      [for (final i in editor.selection.chosenItems) i.name];

  test('a waiting photo is chosen with a modified click and stays waiting', () async {
    final editor = await strip();
    final items = editor.strip.items;
    expect([for (final i in items) i.waiting], [true, false, false, true]);
    editor.selection.pressWaiting(items[3], toggle: true);
    expect(chosen(editor), ['2.tif', '4.tif']);
    expect(editor.selection.isChosenPath('/roll/4.tif'), isTrue);
    expect(editor.documents.length, 2);
    // Paste Settings and presets go to the open photographs among them.
    expect([for (final d in editor.selection.chosen) d.name], ['2.tif']);
    // A plain click on a waiting photo is not the selection's: the strip opens it.
    editor.selection.pressWaiting(items[0]);
    expect(chosen(editor), ['2.tif', '4.tif']);
  });

  test('Shift spans across open and waiting photos, and ⌘A takes them all', () async {
    final editor = await strip();
    final items = editor.strip.items;
    editor.selection.pressWaiting(items[3], range: true);
    expect(chosen(editor), ['2.tif', '3.tif', '4.tif']);
    editor.selection.clear();
    expect(chosen(editor), ['2.tif']);
    editor.selection.selectAll();
    expect(chosen(editor), ['1.tif', '2.tif', '3.tif', '4.tif']);
    // The strip's menu on one of them acts on them all; on a photo outside them, on it alone.
    expect(editor.strip.targetsOf(items[0]).length, 4);
    editor.selection.clear();
    expect(editor.strip.targetsOf(items[0]).single.name, '1.tif');
  });
}
