import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/editor.dart';

/// An engine whose imports answer when the test says, or fail while `failing`.
class _Engine implements EngineConnection {
  final imports = <(String, Completer<EngineReply>)>[];
  final released = <int>[];
  var failing = false;
  var handles = 0;

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    if (method == 'release') released.add(params['handle'] as int);
    if (method != 'importPath') return EngineReply(<String, dynamic>{}, null);
    if (failing) throw FotufilmException('The file is damaged.');
    final answer = Completer<EngineReply>();
    imports.add((params['path'] as String, answer));
    return answer.future;
  }

  void answer() => imports.last.$2.complete(EngineReply(
      <String, dynamic>{'handle': ++handles, 'naturalWidth': 600, 'naturalHeight': 400}, null));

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

  PhotoFile file(String name) => PhotoFile(name, path: '/roll/$name');
  Future<void> settle() => Future<void>.delayed(Duration.zero);

  setUp(() async {
    editor = EditorModel(await Catalogue.load());
    engine = _Engine();
    editor.engine = engine;
  });

  test('a photograph that could not be opened is opened again by Retry', () async {
    engine.failing = true;
    await editor.openFiles([file('a.jpg')]);
    expect(editor.error, contains('a.jpg could not be opened'));
    expect(editor.canRetry, isTrue);

    engine.failing = false;
    editor.retry();
    expect(editor.error, isNull);
    await settle();
    engine.answer();
    await settle();
    await settle();
    expect(editor.documents.single.path, '/roll/a.jpg');
  });

  test('another message drops the Retry', () async {
    engine.failing = true;
    await editor.openFiles([file('a.jpg')]);
    editor.showError('The film could not be installed.');
    expect(editor.canRetry, isFalse);
  });

  test('Cancel stops opening after the file being read, which is let go', () async {
    final opening = editor.openFiles([file('a.jpg'), file('b.jpg')]);
    await settle();
    expect(editor.importing, isTrue);
    editor.cancelImport();
    expect(editor.status, isNull);

    engine.answer();
    await opening;
    expect(engine.imports.length, 1, reason: 'b.jpg is never read');
    expect(engine.released, [1]);
    expect(editor.documents, isEmpty);
  });

  test('a slow folder is said to be opening before its file is read, and Cancel stops it',
      () async {
    final opening = editor.strip.open([file('a.jpg')]);
    expect(editor.status, 'Opening a.jpg…');
    expect(editor.importing, isTrue);
    expect(engine.imports, isEmpty, reason: 'the folder is still being listed');
    editor.cancelImport();
    await opening;
    expect(engine.imports, isEmpty);
    expect(editor.status, isNull);

    final again = editor.strip.open([file('a.jpg')]);
    while (engine.imports.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(editor.status, 'Opening a.jpg…');
    engine.answer();
    await again;
    expect(editor.status, isNull);
    expect(editor.documents.single.path, '/roll/a.jpg');
  });

  test('a file coming from a slow disk says how much is here, then the engine opens it', () async {
    late void Function(double?) part;
    final here = Completer<Future<void> Function()?>();
    var closed = false;
    editor.readAhead = (path, {required whole, required onPart, required cancelled,
        required downloaded}) {
      expect(whole, isTrue);
      part = onPart;
      return here.future;
    };
    final opening = editor.openFiles([file('a.jpg')]);
    await settle();
    part(.42);
    expect(editor.status, 'Opening a.jpg…');
    expect(editor.importPart, .42);
    expect(engine.imports, isEmpty, reason: 'the engine is free meanwhile');

    part(null);
    here.complete(() async => closed = true);
    await settle();
    expect(editor.importPart, isNull);
    expect(closed, isFalse);
    engine.answer();
    await opening;
    expect(closed, isTrue);
    expect(editor.documents.single.path, '/roll/a.jpg');
  });

  test('Cancel while a file is still coming leaves it out of the engine', () async {
    final here = Completer<Future<void> Function()?>();
    late bool Function() stopped;
    editor.readAhead = (path, {required whole, required onPart, required cancelled,
        required downloaded}) {
      stopped = cancelled;
      onPart(.1);
      return here.future;
    };
    final opening = editor.openFiles([file('a.jpg')]);
    await settle();
    editor.cancelImport();
    expect(stopped(), isTrue);
    expect(editor.importPart, isNull);
    here.complete(null);
    await opening;
    expect(engine.imports, isEmpty);
    expect(editor.documents, isEmpty);
  });
}
