import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/negative_document.dart';
import 'package:fotufilm_flutter/model/strip_frames.dart';

/// An engine that reads scans small and keeps what it was asked.
class _Engine implements EngineConnection {
  final calls = <(String, Map<String, dynamic>)>[];
  final background = <(String, Map<String, dynamic>)>[];
  var _handle = 100;

  Iterable<Map<String, dynamic>> asked(String method) =>
      [for (final c in calls) if (c.$1 == method) c.$2];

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
      [void Function(Map<String, dynamic> progress)? onProgress]) async {
    background.add((method, params));
    return EngineReply(<String, dynamic>{
      'written': [
        for (final item in params['items'] as List) {'path': '/out/${(item as Map)['filename']}'},
      ],
    }, null);
  }

  @override
  void cancel() {}
  @override
  void cancelBackground() {}
  @override
  bool get exportsInBackground => true;
  @override
  Map<String, dynamic> get capabilities => const {'batchExport': true};
  @override
  int? get address => null;
  @override
  bool get picturesAreDisplayP3 => true;
  @override
  bool get opensPaths => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  late EditorModel editor;
  late _Engine engine;
  setUpAll(() async => catalogue = await Catalogue.load());
  setUp(() {
    editor = EditorModel(catalogue);
    editor.engine = engine = _Engine();
    editor.stocks = [
      for (final id in ['gold200', 'portra400', 'ultramax400']) <String, dynamic>{'id': id},
    ];
    // A negatives folder of the library, not shown yet.
    editor.settings.set('library.folders', [
      {'id': 'f', 'path': '/roll', 'name': 'roll', 'added': 1, 'negative': true},
    ]);
  });

  StripFrames frames() => editor.strip.frames;

  Json negative(String stock) => defaultEdit(catalogue)
    ..['stock'] = stock
    ..['negative'] = newNegative('screen', 2);

  void keep(String path, Json edit) => editor.keptEdits.keepEdit('id:$path', edit);

  test('a frame nobody opened reads as the frame last edited on its roll', () async {
    // Nothing leads the roll yet: the frame starts on its own, and leads from here on.
    final alone = await frames().read('/roll/1.tif');
    expect(((alone!.edit['negative'] as Map)['scanLight']), 'white');
    expect(editor.settings.get<String>('rollLead:/roll'), 'id:/roll/1.tif');
    expect(editor.settings.get<String>('keptEdit:id:/roll/1.tif'), isNotNull);

    final doc = PhotoDocument(
        path: '/roll/2.tif',
        handle: 1,
        width: 600,
        height: 400,
        identity: 'id:/roll/2.tif',
        history: History(negative('gold200')))
      ..negativeScan = const {};
    editor.documents.add(doc);
    editor.activeIndex = 0;
    editor.keptEdits.opened(doc, saved: false);
    editor.chooseStock('portra400');
    editor.keptEdits.flush();
    await editor.closeDocument(0);
    expect(editor.documents, isEmpty);

    final joined = await frames().read('/roll/3.tif');
    expect(joined!.edit['stock'], 'portra400');
    expect((joined.edit['negative'] as Map)['scanLight'], 'screen');
    // A frame of another roll does not follow it, and a kept frame keeps its own film.
    expect(((await frames().read('/else/1.tif'))!.edit['negative'] as Map)['scanLight'], 'white');
    keep('/roll/4.tif', negative('ultramax400'));
    expect((await frames().read('/roll/4.tif'))!.edit['stock'], 'ultramax400');
  });

  test('the first frame read of a roll nobody opened leads the frames read after it', () async {
    await frames().read('/roll/1.tif');
    // Whatever that frame is kept with by the time the next is read.
    keep('/roll/1.tif', negative('ultramax400'));
    final next = await frames().read('/roll/2.tif');
    expect(next!.edit['stock'], 'ultramax400');
    expect((next.edit['negative'] as Map)['scanLight'], 'screen');
    expect(editor.settings.get<String>('rollLead:/roll'), 'id:/roll/1.tif');
    // Only the leading frame is kept for being read.
    expect(editor.settings.get<String>('keptEdit:id:/roll/2.tif'), isNull);
  });

  test('copies outside the strip are let go past the newest; what was read stays', () async {
    for (var n = 0; n < 50; n++) {
      await frames().read('/roll/$n.tif');
    }
    expect(engine.asked('release').length, 50 - StripFrames.looseCopiesLimit);
    final first = frames().peek('/roll/0.tif')!;
    expect(first.handle, isNull);
    expect(frames().peek('/roll/49.tif')!.handle, isNotNull);
    // Its edit is known without the copy; a picture of it needs the copy again.
    final reads = engine.asked('importPath').length;
    expect(await frames().read('/roll/0.tif', copy: false), same(first));
    expect(engine.asked('importPath').length, reads);
    expect((await frames().read('/roll/0.tif'))!.handle, isNotNull);
    expect(engine.asked('importPath').length, reads + 1);
    expect(frames().peek('/roll/0.tif'), same(first));
  });

  test('a frame read is forgotten once its photograph is open, and when its file goes', () async {
    await frames().read('/roll/1.tif');
    await frames().read('/roll/2.tif');
    editor.documents.add(PhotoDocument(
        path: '/roll/1.tif', handle: 1, width: 600, height: 400, history: History(negative('gold200'))));
    frames().sync();
    expect(frames().peek('/roll/1.tif'), isNull);
    frames().forget('/roll/2.tif');
    expect(frames().peek('/roll/2.tif'), isNull);
    expect(engine.asked('release').length, 2);
  });

  test('the library marks a negative edited by what its edit says past its roll', () async {
    Map? record() => editor.library.records['f/1.tif'];
    // A film and Scan Setup alone are the roll's: not an edit, and a stale mark is cleared.
    editor.library.noteEdited('/roll/1.tif', edited: true);
    expect(record()?['edit'], true);
    keep('/roll/1.tif', negative('portra400'));
    await frames().read('/roll/1.tif');
    expect(record()?['edit'], isNull);
    expect(frames().editedAt('/roll/1.tif'), isFalse);

    keep('/roll/2.tif', negative('portra400')..['rotation'] = 1);
    await frames().read('/roll/2.tif');
    expect(editor.library.records['f/2.tif']?['edit'], true);
    expect(frames().editedAt('/roll/2.tif'), isTrue);
    // One reset with Reset All Edits is not edited, whatever new photographs start with.
    editor.settings.set('halationModel', 'layered');
    keep('/roll/5.tif', negative('portra400'));
    await frames().read('/roll/5.tif');
    expect(frames().editedAt('/roll/5.tif'), isFalse);
    // A photo neither open nor read is not known.
    expect(frames().editedAt('/roll/3.tif'), isNull);
  });

  test('photos chosen in the library export from their files with the edits they open with',
      () async {
    keep('/roll/1.tif', negative('portra400'));
    final files = [
      PhotoFile('1.tif', path: '/roll/1.tif', negative: true),
      PhotoFile('2.tif', path: '/roll/2.tif', negative: true),
      PhotoFile('clip.mov', path: '/roll/clip.mov', negative: true),
    ];
    expect(editor.exporter.filesCount(files), 2);
    final saved = await editor.exporter.exportAll(directory: '/out', files: files);
    expect(saved?.count, 2);
    final (method, request) = engine.background.single;
    expect(method, 'exportBatch');
    final items = (request['items'] as List).cast<Map>();
    expect([for (final i in items) i['path']], ['/roll/1.tif', '/roll/2.tif']);
    expect(items.every((i) => !i.containsKey('handle')), isTrue);
    expect((items.first['edit'] as Map)['stock'], 'portra400');
    // Each was read once, small, and none was opened.
    expect(engine.asked('importPath').every((p) => p['proxyEdge'] == StripFrames.proxyEdge), isTrue);
    expect(editor.documents, isEmpty);
  });

  test('an export of library photos does not start once it was cancelled', () async {
    final saved = await editor.exporter.exportAll(
        directory: '/out',
        files: [PhotoFile('1.tif', path: '/roll/1.tif', negative: true)],
        cancelled: () => true);
    expect(saved, isNull);
    expect(engine.background, isEmpty);
  });
}
