import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart' hide isNegative;
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/negative_document.dart';

/// An engine that opens any file, as a scan when asked to, and says which files it was given.
class _Engine implements EngineConnection {
  final imports = <(String, bool)>[];
  final open = <int>{};
  var handles = 0;
  var failing = false;

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    switch (method) {
      case 'release':
        open.remove(params['handle']);
      case 'prepare':
        return EngineReply(<String, dynamic>{
          'stocks': ['gold200', 'portra400'],
          'catalogue': [
            for (final id in ['gold200', 'portra400'])
              {'id': id, 'name': id, 'defaultMedium': 'screen', 'readsNegative': true, 'media': []},
          ],
        }, null);
      case 'importPath':
        if (failing) throw FotufilmException('The file is damaged.');
        final path = params['path'] as String, negative = params['negative'] == true;
        imports.add((path, negative));
        open.add(++handles);
        return EngineReply(<String, dynamic>{
          'handle': handles,
          'naturalWidth': 600,
          'naturalHeight': 400,
          'identity': 'id:$path',
          if (negative)
            'negative': {
              'reading': 2,
              'suggestions': [
                {
                  'films': [
                    {'id': 'portra400', 'name': 'Portra 400'}
                  ]
                }
              ],
            },
        }, null);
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
  void cancel() {}
  @override
  void cancelBackground() {}
  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) =>
      call(method, params);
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late EditorModel editor;
  late _Engine engine;

  PhotoFile file(String name, {bool negative = false}) =>
      PhotoFile(name, path: '/roll/$name', negative: negative);

  setUp(() async {
    editor = EditorModel(await Catalogue.load());
    engine = _Engine();
    editor.engine = engine;
    await editor.loadStocks(engine);
  });

  test('an open photograph is read again as a scanned negative, in its place', () async {
    await editor.openFiles([file('a.tif'), file('b.tif'), file('c.tif')]);
    editor.selectDocument(1);
    editor.change({'rotation': 1});
    await editor.readAsNegative(true);

    expect(engine.imports.last, ('/roll/b.tif', true));
    expect([for (final d in editor.documents) d.name], ['a.tif', 'b.tif', 'c.tif']);
    expect(editor.activeIndex, 1);
    expect(isNegative(editor.edit), isTrue);
    expect(editor.active!.negativeScan, isNotNull);
    expect(editor.edit['stock'], 'portra400', reason: 'the film its base looks like');
    expect(editor.edit['rotation'], 1);
    expect([for (final d in editor.documents) isNegative(d.edit)], [false, true, false]);
    expect(engine.open, {for (final d in editor.documents) d.handle});
    expect(editor.status, isNull);
    expect(editor.canUndo, isFalse);
  });

  test('going back finds the edit of that reading, on the frame as it is now', () async {
    await editor.openFiles([file('a.tif')]);
    editor.setParam('ev', 1.5);
    await editor.readAsNegative(true);
    expect((editor.edit['params'] as Map)['ev'], isNot(1.5));
    editor.negatives.read({'density': 1.2});
    editor.change({'flip': true});

    await editor.readAsNegative(false);
    expect(engine.imports.last, ('/roll/a.tif', false));
    expect(isNegative(editor.edit), isFalse);
    expect([(editor.edit['params'] as Map)['ev'], editor.edit['flip']], [1.5, true]);

    await editor.readAsNegative(true);
    expect((editor.edit['negative'] as Map)['density'], 1.2);
  });

  test('a photograph left as a negative opens as one again', () async {
    await editor.openFiles([file('a.tif')]);
    editor.setParam('ev', 1.5);
    await editor.readAsNegative(true);
    // The photograph's edit, still waiting to be kept, does not come after the negative's.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await editor.closeDocument(0);
    expect(engine.open, isEmpty);

    await editor.openFiles([file('a.tif')]);
    expect(engine.imports.last, ('/roll/a.tif', true));
    expect(isNegative(editor.edit), isTrue);
    expect(editor.active!.negativeScan, isNotNull);
    expect(engine.open, {editor.active!.handle});
  });

  test('a scan imported as a negative is read as a photograph', () async {
    await editor.openFiles([file('a.tif', negative: true)]);
    await editor.readAsNegative(false);
    expect(isNegative(editor.edit), isFalse);
    expect(editor.active!.negativeScan, isNull);
    await editor.closeDocument(0);
    await editor.openFiles([file('a.tif')]);
    expect(isNegative(editor.edit), isFalse);
  });

  test('one that cannot be read again stays as it was, and offers Retry', () async {
    await editor.openFiles([file('a.tif')]);
    final before = editor.active;
    engine.failing = true;
    await editor.readAsNegative(true);
    expect(editor.active, before);
    expect(editor.status, isNull);
    expect(editor.error, contains('a.tif could not be opened'));
    engine.failing = false;
    editor.retry();
    await pumpEventQueue();
    expect(isNegative(editor.edit), isTrue);
  });

  test('closed or cancelled while it is read, what comes is let go', () async {
    await editor.openFiles([file('a.tif'), file('b.tif')]);
    final reading = editor.readAsNegative(true);
    await editor.closeDocument(1);
    await reading;
    expect([for (final d in editor.documents) d.name], ['a.tif']);
    expect(engine.open, {editor.active!.handle});

    final again = editor.readAsNegative(true);
    editor.cancelImport();
    await again;
    expect(isNegative(editor.edit), isFalse);
    expect(engine.open, {editor.active!.handle});
  });
}
