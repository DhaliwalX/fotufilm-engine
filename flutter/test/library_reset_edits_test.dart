import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/library_model.dart';
import 'package:fotufilm_flutter/model/negative_document.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/library/library_dialogs.dart';
import 'package:fotufilm_flutter/ui/workspace/library/library_folders.dart';

class _ResetEngine implements EngineConnection {
  final calls = <(String, Map<String, dynamic>)>[];
  var _handle = 10;

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    calls.add((method, params));
    return EngineReply(switch (method) {
      'importPath' => <String, dynamic>{
          'handle': ++_handle,
          'identity': 'id:${params['path']}',
          'negative': <String, dynamic>{'reading': 2},
        },
      'fileIdentities' => <String, dynamic>{
          'identities': [for (final p in params['paths'] as List) 'id:$p'],
        },
      _ => <String, dynamic>{},
    }, null);
  }

  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) =>
      call(method, params);

  @override
  Future<EngineReply> callWithProgress(String method, Map<String, dynamic> params,
          void Function(Map<String, dynamic> progress) onProgress) =>
      call(method, params);

  @override
  Future<EngineReply> callInBackground(String method, Map<String, dynamic> params,
          [void Function(Map<String, dynamic> progress)? onProgress]) =>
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
  int? get address => null;
  @override
  bool get picturesAreDisplayP3 => true;
  @override
  bool get opensPaths => true;
}

LibraryPhoto _photo(LibraryFolder folder, String relPath) => LibraryPhoto(
      folderId: folder.id,
      root: folder.path,
      path: relPath,
      size: 1000,
      modified: 1,
      negative: folder.negative,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
  });

  EditorModel makeEditor() {
    final editor = EditorModel(catalogue);
    editor.engine = _ResetEngine();
    editor.stocks = [
      for (final id in ['gold200', 'portra400', 'ultramax400'])
        <String, dynamic>{'id': id, 'readsNegative': true},
    ];
    return editor;
  }

  test('resetDirectoryEdits resets subfolder edits, roll leads, cached frames, and open docs while keeping ratings and siblings',
      () async {
    final editor = makeEditor();
    final folder = LibraryFolder(
      id: 'f1',
      path: '/scans',
      name: 'scans',
      added: 1,
      negative: true,
    );
    folder.status = 'ready';
    folder.photos = [
      _photo(folder, 'rollA/01.nef'),
      _photo(folder, 'rollA/02.nef'),
      _photo(folder, 'rollA/03.nef'),
      _photo(folder, 'rollB/01.nef'),
    ];
    editor.settings.set('library.folders', [folder.toJson()]);
    editor.library.folders.add(folder);

    Json editedNeg(String stock, double ev) => defaultEdit(catalogue)
      ..['stock'] = stock
      ..['params'] = {...(defaultEdit(catalogue)['params'] as Map), 'ev': ev}
      ..['negative'] = {
        ...newNegative('screen', 2),
        'dMin': 0.12,
        'dCurve': [
          [0.0, 0.0],
          [0.5, 0.72],
          [1.0, 1.0],
        ],
      };

    // Frame 01 in rollA is currently open & active with edits + history.
    final openDoc = PhotoDocument(
      path: '/scans/rollA/01.nef',
      handle: 1,
      width: 600,
      height: 400,
      identity: 'id:/scans/rollA/01.nef',
      history: History(editedNeg('portra400', 1.25)),
    )..negativeScan = const {'reading': 2};
    editor.documents.add(openDoc);
    editor.activeIndex = 0;
    editor.keptEdits.opened(openDoc, saved: true);
    editor.keptEdits.keep(openDoc);

    // Frame 02 in rollA is cached in StripFrames (waiting in strip).
    editor.keptEdits.keepEdit('id:/scans/rollA/02.nef', editedNeg('portra400', 0.8));
    await editor.strip.frames.read('/scans/rollA/02.nef');
    expect(editor.strip.frames.peek('/scans/rollA/02.nef'), isNotNull);

    // Frame 03 in rollA is unopened on disk, with a kept edit + rating + edit record.
    editor.keptEdits.keepEdit('id:/scans/rollA/03.nef', editedNeg('portra400', -0.5));
    editor.library.rate(['f1/rollA/01.nef', 'f1/rollA/03.nef', 'f1/rollB/01.nef'], 4);
    editor.library.noteEdited('/scans/rollA/01.nef', edited: true);
    editor.library.noteEdited('/scans/rollA/02.nef', edited: true);
    editor.library.noteEdited('/scans/rollA/03.nef', edited: true);

    // Roll leadership for rollA and sibling rollB.
    editor.settings.set('rollLead:/scans/rollA', 'id:/scans/rollA/01.nef');
    editor.settings.set('rollLead:/scans/rollB', 'id:/scans/rollB/01.nef');

    // Sibling folder rollB also has a kept edit + edit mark that must stay untouched.
    editor.keptEdits.keepEdit('id:/scans/rollB/01.nef', editedNeg('ultramax400', 1.0));
    editor.library.noteEdited('/scans/rollB/01.nef', edited: true);
    expect(editor.library.records['f1/rollA/01.nef'], {'rating': 4, 'edit': true});
    expect(editor.library.records['f1/rollA/02.nef'], {'edit': true});
    expect(editor.library.records['f1/rollA/03.nef'], {'rating': 4, 'edit': true});
    expect(editor.library.records['f1/rollB/01.nef'], {'rating': 4, 'edit': true});

    // Reset only subfolder rollA.
    await editor.library.resetDirectoryEdits('f1', path: 'rollA');

    // All kept edits in rollA are cleared, sibling rollB is intact.
    expect(editor.settings.get<String>('keptEdit:id:/scans/rollA/01.nef'), isNull);
    expect(editor.settings.get<String>('keptEdit:id:/scans/rollA/02.nef'), isNull);
    expect(editor.settings.get<String>('keptEdit:id:/scans/rollA/03.nef'), isNull);
    expect(editor.settings.get<String>('keptEdit:id:/scans/rollB/01.nef'), isNotNull);

    // Roll leadership cleared for rollA, kept for rollB.
    expect(editor.settings.get<String>('rollLead:/scans/rollA'), isNull);
    expect(editor.settings.get<String>('rollLead:/scans/rollB'), 'id:/scans/rollB/01.nef');

    // Cached waiting frame in rollA was forgotten.
    expect(editor.strip.frames.peek('/scans/rollA/02.nef'), isNull);

    // Edit marks cleared in rollA, star ratings preserved, sibling rollB edit mark untouched.
    expect(editor.library.records['f1/rollA/01.nef'], {'rating': 4});
    expect(editor.library.records['f1/rollA/02.nef'], isNull);
    expect(editor.library.records['f1/rollA/03.nef'], {'rating': 4});
    expect(editor.library.records['f1/rollB/01.nef'], {'rating': 4, 'edit': true});

    // Open active document reset to fresh defaults with clean history and no kept edit re-saved.
    expect((openDoc.edit['params'] as Map)['ev'], 0);
    expect((openDoc.edit['negative'] as Map)['dMin'], isNull);
    expect((openDoc.edit['negative'] as Map)['dCurve'], isNull);
    expect((openDoc.edit['negative'] as Map)['scanLight'], 'white');
    expect(openDoc.history.past, isEmpty);
    expect(openDoc.history.future, isEmpty);
    expect(editor.keptEdits.openedSaved(openDoc), isFalse);

    // Now reset the entire top-level folder 'f1' -> rollB is cleared too.
    await editor.library.resetDirectoryEdits('f1');
    expect(editor.settings.get<String>('keptEdit:id:/scans/rollB/01.nef'), isNull);
    expect(editor.settings.get<String>('rollLead:/scans/rollB'), isNull);
    expect(editor.library.records['f1/rollB/01.nef'], {'rating': 4});
  });

  testWidgets('right-clicking a folder or subfolder shows Reset All Edits and confirms before resetting',
      (tester) async {
    final folder = LibraryFolder(
      id: 'f1',
      path: '/scans',
      name: 'film',
      added: 1,
      negative: true,
    )
      ..status = 'ready';
    folder.photos = [_photo(folder, 'test-scan3/001.nef')];

    final resets = <(String, String)>[];

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: PaletteScope(
          palette: Palette.light,
          child: Overlay(
            initialEntries: [
              OverlayEntry(
                builder: (context) => SizedBox(
                  width: 260,
                  height: 400,
                  child: LibraryFolders(
                    folders: [folder],
                    scope: (folderId: 'f1', path: ''),
                    places: const [],
                    onSelect: (_) {},
                    onAdd: ({required negative}) {},
                    onRescan: (_) {},
                    onRemove: (_) {},
                    onMarkNegative: (_, _) {},
                    onResetEdits: (f, p) => showResetDirectoryEditsDialog(
                      context,
                      name: p.isEmpty ? f.name : p.split('/').last,
                      onConfirm: () => resets.add((f.id, p)),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    // Right-click top-level directory 'film'.
    final topCenter = tester.getCenter(find.text('film'));
    final topMouse = await tester.startGesture(topCenter, buttons: kSecondaryButton);
    await topMouse.up();
    await tester.pumpAndSettle();

    expect(find.text('Reset All Edits…'), findsOneWidget);
    await tester.tap(find.text('Reset All Edits…'));
    await tester.pumpAndSettle();

    expect(find.text('Reset all edits in “film”?'), findsOneWidget);
    // Cancel leaves edits intact.
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(resets, isEmpty);

    // Right-click subfolder 'test-scan3' and confirm reset.
    final subCenter = tester.getCenter(find.text('test-scan3'));
    final subMouse = await tester.startGesture(subCenter, buttons: kSecondaryButton);
    await subMouse.up();
    await tester.pumpAndSettle();

    expect(find.text('Reset All Edits…'), findsOneWidget);
    await tester.tap(find.text('Reset All Edits…'));
    await tester.pumpAndSettle();

    expect(find.text('Reset all edits in “test-scan3”?'), findsOneWidget);
    await tester.tap(find.text('Reset Edits'));
    await tester.pumpAndSettle();

    expect(resets, [('f1', 'test-scan3')]);
  });
}
