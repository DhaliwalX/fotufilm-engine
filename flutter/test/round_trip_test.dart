import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/app/commands.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/ui/kit/buttons.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/workspace/export_dialog.dart';

/// An engine that opens any path, and writes an export's file when the test says.
class _Engine implements EngineConnection {
  final background = <(String, Map<String, dynamic>, Completer<EngineReply>)>[];
  final imports = <Map<String, dynamic>>[];
  var handles = 0;

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    if (method == 'prepare') {
      return EngineReply(<String, dynamic>{
        'stocks': ['gold200'],
        'catalogue': [
          <String, dynamic>{'id': 'gold200', 'name': 'Gold 200'},
        ],
      }, null);
    }
    if (method == 'importPath') {
      imports.add(params);
      return EngineReply(<String, dynamic>{
        'handle': ++handles,
        'naturalWidth': 600,
        'naturalHeight': 400,
        if (params['negative'] == true) 'negative': <String, dynamic>{'reading': 2},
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
      [void Function(Map<String, dynamic> progress)? onProgress]) {
    final answer = Completer<EngineReply>();
    background.add((method, params, answer));
    return answer.future;
  }

  /// The engine writes the export waiting longest, as `export` does.
  void write() {
    final (_, params, answer) = background.removeAt(0);
    File(params['path'] as String).writeAsStringSync('developed');
    answer.complete(EngineReply(<String, dynamic>{'path': params['path']}, null));
  }

  /// The export waiting longest fails, writing nothing.
  void fail() => background.removeAt(0).$3.completeError(StateError('The disk is full.'));

  @override
  void cancel() {}
  @override
  void cancelBackground() {}
  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) =>
      call(method, params);
  @override
  bool get exportsInBackground => true;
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
  late Directory folder;

  /// What the editor asked of its window.
  late List<String> window;

  String at(String name) => '${folder.path}/$name';

  /// A request as the Lightroom Classic plug-in writes it, for photos `names` in the folder.
  String request(List<String> names, {String kind = 'film', Object version = 1}) {
    final path = at('Lightroom Classic.fotufilmroundtrip');
    File(path).writeAsStringSync(jsonEncode({
      'fotufilmRoundTrip': version,
      'sender': 'Lightroom Classic',
      'kind': kind,
      'photos': [
        for (final (i, name) in names.indexed)
          {
            'source': at(name),
            'result': at('${name.split('.').first}-Fotufilm.tif'),
            'closed': at('${i + 1}.closed'),
            'name': name,
          },
      ],
    }));
    return path;
  }

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  /// Waits until the engine has a queued background export waiting to be written.
  Future<void> awaitBackground() async {
    for (var i = 0; i < 200 && engine.background.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  setUp(() async {
    editor = EditorModel(await Catalogue.load());
    engine = _Engine();
    editor.engine = engine;
    await editor.loadStocks();
    folder = Directory.systemTemp.createTempSync('fotufilm-round-trip');
    window = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('fotufilm/window'), (call) async {
      window.add(call.method);
      return call.method == 'smallerWindow' ? true : null;
    });
  });

  tearDown(() => folder.deleteSync(recursive: true));

  group('a request', () {
    Map<String, dynamic> photo(String source, String result, [String closed = '/tmp/1.closed']) =>
        {'source': source, 'result': result, 'closed': closed};
    String text(Object? photos, {Object? version = 1, Object? kind = 'film'}) => jsonEncode(
        {'fotufilmRoundTrip': version, 'sender': ' Lightroom Classic ', 'kind': kind, 'photos': photos});

    test('names its sender and its photos', () {
      final request = RoundTripRequest.parse(text([
        {...photo('/roll/a.ARW', '/roll/a-Fotufilm.tif'), 'name': 'a.ARW'},
        photo('/tmp/copies/b.tif', '/roll/b-Fotufilm.TIFF', '/tmp/2.closed'),
      ], kind: 'negative'));
      expect(request.sender, 'Lightroom Classic');
      expect(request.photos.map((p) => p.source), ['/roll/a.ARW', '/tmp/copies/b.tif']);
      expect(request.photos.map((p) => p.name), ['a.ARW', 'b.tif']);
      expect(request.photos.every((p) => p.negative && p.sender == 'Lightroom Classic'), isTrue);
    });

    test('leaves out photos it cannot hand back', () {
      final request = RoundTripRequest.parse(text([
        photo('/roll/a.ARW', '/roll/a-Fotufilm.tif'),
        // A result that is not a TIFF, one that is the photo itself, a path that is not whole,
        // a result another photo has, and one with no result at all.
        photo('/roll/b.ARW', '/roll/b-Fotufilm.jpg'),
        photo('/roll/c.tif', '/roll/c.tif'),
        photo('roll/d.ARW', '/roll/d-Fotufilm.tif'),
        photo('/roll/e.ARW', '/roll/a-Fotufilm.tif'),
        {'source': '/roll/f.ARW'},
        'g.ARW',
      ]));
      expect(request.photos.map((p) => p.source), ['/roll/a.ARW']);
    });

    test('is refused when it is not one this app reads', () {
      expect(() => RoundTripRequest.parse('not json'), throwsA(isA<RoundTripProblem>()));
      expect(() => RoundTripRequest.parse('[]'), throwsA(isA<RoundTripProblem>()));
      expect(() => RoundTripRequest.parse(text([], version: 1)), throwsA(isA<RoundTripProblem>()));
      expect(
          () => RoundTripRequest.parse(
              text([photo('/roll/a.ARW', '/roll/a-Fotufilm.tif')], kind: 'video')),
          throwsA(isA<RoundTripProblem>()));
      expect(
          () => RoundTripRequest.parse(
              text([photo('/roll/a.ARW', '/roll/a-Fotufilm.tif')], version: 2)),
          throwsA(predicate((e) => '$e'.contains('another version'))));
    });
  });

  test('a request opens its photographs, and Export to writes the shown one where the sender looks',
      () async {
    await editor.openPaths([request(['a.ARW', 'b.ARW'])]);
    // Only the first is imported; the other waits in the strip, and no folder is brought along.
    expect(engine.imports.map((i) => i['path']), [at('a.ARW')]);
    expect(engine.imports.single['negative'], isFalse);
    expect(editor.strip.items.map((i) => i.name), ['a.ARW', 'b.ARW']);
    expect(editor.roundTrips.sender, 'Lightroom Classic');
    expect(editor.roundTrips.of(editor.active)?.result, at('a-Fotufilm.tif'));

    final commands = EditorCommands(editor, CommandActions(
        open: () {}, export: () {}, copySettings: () {}, savePreset: () {},
        managePresets: () {}, importLooks: () {}));
    var state = commands.state();
    expect(state.isEnabled('saveBack'), isTrue);
    expect(state.isEnabled('saveBackAll'), isFalse, reason: 'one photograph is open');
    expect(state.titles['saveBack'], 'Export to Lightroom Classic');
    expect(state.titles['saveBackAll'], 'Export All to Lightroom Classic');

    expect(commands.run('saveBack'), isTrue);
    await settle();
    final (method, params, _) = engine.background.single;
    expect(method, 'export');
    expect(params['type'], 'image/tiff');
    expect(params['metadata'], 'preserve');
    expect(params['maxEdge'], isNull, reason: 'at full size');
    final written = params['path'] as String;
    expect(written, isNot(at('a-Fotufilm.tif')), reason: 'the result appears whole');
    expect(File(written).parent.path, folder.path);
    expect(written.split('/').last.startsWith('.'), isTrue);

    engine.write();
    for (var i = 0; i < 200 && editor.exporter.jobs.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(File(at('a-Fotufilm.tif')).readAsStringSync(), 'developed');
    expect(File(written).existsSync(), isFalse);
    expect(editor.roundTrips.of(editor.active)?.saved, isTrue);
    expect(editor.exporter.saved?.path, at('a-Fotufilm.tif'));
    expect(editor.exporter.saved?.to, 'Lightroom Classic');

    // Saved again after more editing: its own result is written over.
    final again = editor.roundTrips.save();
    await settle();
    engine.write();
    expect((await again)?.path, at('a-Fotufilm.tif'));

    // Closing a saved photograph tells the sender nothing more.
    await editor.closeDocument(0);
    expect(File(at('1.closed')).existsSync(), isFalse);
    expect(commands.state().isEnabled('saveBack'), isFalse);
  });

  test('a negative opens as one', () async {
    await editor.openPaths([request(['scan.ARW'], kind: 'negative')]);
    expect(engine.imports.single['negative'], isTrue);
    expect(editor.edit['negative'], isNotNull);
    expect(editor.roundTrips.of(editor.active)?.negative, isTrue);
  });

  test('a photograph closed unsaved, or still waiting when the app quits, ends the wait for it',
      () async {
    await editor.openPaths([request(['a.ARW', 'b.ARW', 'c.ARW'])]);
    await editor.strip.choose(editor.strip.items[1]);
    expect(editor.roundTrips.open.length, 2);

    await editor.closeDocument(0);
    expect(File(at('1.closed')).existsSync(), isTrue);
    expect(File(at('2.closed')).existsSync(), isFalse);

    // b is open and c was never chosen.
    editor.roundTrips.leave();
    expect(File(at('2.closed')).existsSync(), isTrue);
    expect(File(at('3.closed')).existsSync(), isTrue);
  });

  test('a waiting photograph closed in the strip ends the wait for it', () async {
    await editor.openPaths([request(['a.ARW', 'b.ARW'])]);
    await editor.strip.close(editor.strip.items[1]);
    expect(File(at('2.closed')).existsSync(), isTrue);
    expect(File(at('1.closed')).existsSync(), isFalse);
  });

  test('Export All saves every open photograph that goes back', () async {
    await editor.openPaths([request(['a.ARW', 'b.ARW'])]);
    await editor.strip.choose(editor.strip.items[1]);
    // A photograph opened another way is not one of them.
    await editor.openFiles([PhotoFile('own.png', path: at('own.png'))]);
    expect(editor.roundTrips.of(editor.active), isNull);
    expect(editor.roundTrips.sender, 'Lightroom Classic');

    editor.roundTrips.saveAll();
    expect(editor.exporter.jobs.length, 2);
    await awaitBackground();
    engine.write();
    await awaitBackground();
    engine.write();
    for (var i = 0; i < 200 && editor.exporter.jobs.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(File(at('a-Fotufilm.tif')).existsSync(), isTrue);
    expect(File(at('b-Fotufilm.tif')).existsSync(), isTrue);
  });

  test('a file already where the result goes is never replaced', () async {
    File(at('a-Fotufilm.tif')).writeAsStringSync('someone else\'s');
    await editor.openPaths([request(['a.ARW'])]);
    expect(await editor.roundTrips.save(), isNull);
    expect(engine.background, isEmpty);
    expect(editor.error, contains('already there'));
    expect(File(at('a-Fotufilm.tif')).readAsStringSync(), 'someone else\'s');
  });

  test('a save that fails leaves nothing behind, and closing then ends the wait', () async {
    await editor.openPaths([request(['a.ARW'])]);
    final saving = editor.roundTrips.save();
    await settle();
    // Closed while its save runs: the save answers for it.
    await editor.closeDocument(0);
    expect(File(at('1.closed')).existsSync(), isFalse);
    engine.fail();
    expect(await saving, isNull);
    expect(File(at('a-Fotufilm.tif')).existsSync(), isFalse);
    expect(folder.listSync().where((f) => f.path.contains('.saving-')), isEmpty);
    expect(File(at('1.closed')).existsSync(), isTrue);
  });

  test('a photograph sent again takes the new request\'s result', () async {
    await editor.openPaths([request(['a.ARW'])]);
    final path = at('again.fotufilmroundtrip');
    File(path).writeAsStringSync(jsonEncode({
      'fotufilmRoundTrip': 1,
      'sender': 'Lightroom Classic',
      'kind': 'film',
      'photos': [
        {'source': at('a.ARW'), 'result': at('a-Fotufilm-2.tif'), 'closed': at('again.closed')},
      ],
    }));
    await editor.openPaths([path]);
    expect(editor.documents.length, 1);
    expect(engine.imports.length, 1, reason: 'the open photograph is shown, not opened twice');
    expect(editor.roundTrips.of(editor.active)?.result, at('a-Fotufilm-2.tif'));
    expect(File(at('1.closed')).existsSync(), isTrue, reason: 'the first request is let go');
  });

  test('an empty editor takes the smaller window for a request, and gives it back', () async {
    await editor.openPaths([request(['a.ARW', 'b.ARW'])]);
    expect(window, ['smallerWindow']);
    // More photographs from the sender change nothing.
    await editor.openPaths([request(['a.ARW', 'b.ARW', 'c.ARW'])]);
    expect(window, ['smallerWindow']);

    // The window comes back once every sent photograph has closed, waiting ones included.
    await editor.closeDocument(0);
    expect(window, ['smallerWindow']);
    for (final item in [...editor.strip.items]) {
      await editor.strip.close(item);
    }
    expect(window, ['smallerWindow', 'usualWindow']);
  });

  test('an editor already showing photographs keeps its window', () async {
    await editor.openFiles([PhotoFile('own.png', path: at('own.png'))]);
    await editor.openPaths([request(['a.ARW'])]);
    await editor.closeDocument(1);
    expect(window, isEmpty);
  });

  testWidgets('Export… starts on the sender for a sent photograph, and still offers a file',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.runAsync(() async {
      await IconLibrary.load();
      await editor.openPaths([request(['a.ARW', 'b.ARW'])]);
      await editor.strip.choose(editor.strip.items[1]);
    });
    var closed = false;
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: Overlay(initialEntries: [
        OverlayEntry(
            builder: (_) =>
                Center(child: ExportDialog(editor: editor, onClose: () => closed = true))),
      ]),
    ));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Export To'), findsOneWidget);
    expect(find.text('Lightroom Classic'), findsOneWidget);
    expect(find.text('Format'), findsNothing, reason: 'the sender takes one kind of file');
    expect(find.textContaining('16-bit TIFF'), findsOneWidget);
    expect(find.text('This Photo'), findsOneWidget, reason: 'two sent photographs are open');

    await tester.tap(find.text('Export').last);
    await tester.pump();
    expect(closed, isTrue);
    expect(engine.background.single.$2['path'], contains('b-Fotufilm.tif'));
  });

  testWidgets('Export is offered for the shown photograph where the engine has no Export All',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.runAsync(() async {
      await IconLibrary.load();
      await editor.openFiles([PhotoFile('own.png', path: at('own.png'))]);
    });
    // As in the browser, whose engine exports one photograph at a time.
    expect(engine.capabilities['batchExport'], isNull);
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: Overlay(initialEntries: [
        OverlayEntry(
            builder: (_) => Center(child: ExportDialog(editor: editor, onClose: () {}))),
      ]),
    ));
    await tester.pump();
    expect(tester.takeException(), isNull);
    final export = tester.widget<PillButton>(find.widgetWithText(PillButton, 'Export'));
    expect(export.onPressed, isNotNull);
  });

  test('a request that cannot be read says so and opens nothing', () async {
    await editor.openPaths([request(['a.ARW'], version: 9)]);
    expect(editor.documents, isEmpty);
    expect(editor.error, contains('another version'));
    await editor.openPaths([at('missing.fotufilmroundtrip')]);
    expect(editor.error, contains('cannot be read'));
  });
}
