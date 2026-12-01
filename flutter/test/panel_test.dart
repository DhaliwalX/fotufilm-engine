import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/edit_settings.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/panel_controls.dart';
import 'package:fotufilm_flutter/model/panel_session.dart';

/// An engine that opens any path, returns a stable file identity, supports film-suggestion calls,
/// and optionally pauses background exports so tests can exercise mid-export cancellation.
class _Engine implements EngineConnection {
  final exports = <Map<String, dynamic>>[];
  final suggestionCalls = <String>[];
  var handles = 0;
  var cancelCount = 0;
  Completer<EngineReply>? pendingExport;
  bool holdExports = false;

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    if (method == 'prepare') {
      final gold = _gold();
      return EngineReply(<String, dynamic>{
        'stocks': [gold['id']],
        'catalogue': [gold],
      }, null);
    }
    if (method == 'importPath') {
      final path = params['path'] as String;
      return EngineReply(<String, dynamic>{
        'handle': ++handles,
        'naturalWidth': 600,
        'naturalHeight': 400,
        'identity': 'id-${path.split('/').last}',
        if (params['negative'] == true) 'negative': <String, dynamic>{'reading': 2},
      }, null);
    }
    if (method == 'suggestFilm') {
      suggestionCalls.add('suggestFilm');
      return EngineReply(<String, dynamic>{'best': 'gold200'}, null);
    }
    if (method == 'recordFilmChoice') {
      suggestionCalls.add('recordFilmChoice');
      return EngineReply(<String, dynamic>{'observations': 1}, null);
    }
    return EngineReply(<String, dynamic>{}, null);
  }

  @override
  Future<EngineReply> callWithProgress(String method, Map<String, dynamic> params,
          void Function(Map<String, dynamic> progress) onProgress) =>
      call(method, params);

  @override
  Future<EngineReply> callInBackground(String method, Map<String, dynamic> params,
      [void Function(Map<String, dynamic> progress)? onProgress]) async {
    exports.add(params);
    if (holdExports) {
      final completer = Completer<EngineReply>();
      pendingExport = completer;
      return completer.future;
    }
    File(params['path'] as String).writeAsStringSync('developed');
    return EngineReply(<String, dynamic>{'path': params['path']}, null);
  }

  @override
  void cancel() {}
  @override
  void cancelBackground() {
    cancelCount++;
    final pending = pendingExport;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(const FotufilmCancelled());
    }
  }

  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) =>
      call(method, params);
  @override
  bool get exportsInBackground => true;
  @override
  Map<String, dynamic> get capabilities => const {'filmSuggestion': true};
  @override
  int? get address => null;
  @override
  bool get picturesAreDisplayP3 => true;
  @override
  bool get opensPaths => true;
}

/// A film that offers Halation and Push, printed on paper or shown on a screen.
Json _gold() => {
      'id': 'gold200',
      'name': 'Gold 200',
      'filmMedium': 'paper',
      'defaultMedium': 'screen',
      'readsNegative': true,
      'available': ['halation', 'push'],
      'media': [
        {'id': 'screen', 'name': 'Digital Reference', 'screenConversions': true},
        {'id': 'paper', 'name': 'Paper'},
      ],
      'profile': {
        'media': {
          'screen': <String, dynamic>{'screenConversion': true},
          'paper': <String, dynamic>{},
        },
      },
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late EditorModel editor;
  late _Engine engine;
  late Directory folder;

  String at(String name) => '${folder.path}/$name';

  setUp(() async {
    editor = EditorModel(await Catalogue.load());
    engine = _Engine();
    editor.engine = engine;
    await editor.loadStocks();
    folder = Directory.systemTemp.createTempSync('fotufilm-panel');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('fotufilm/window'), (call) async => null);
  });

  tearDown(() => folder.deleteSync(recursive: true));

  group('the controls a panel is given', () {
    late PanelControls controls;
    Json control(String id) => controls.describe().firstWhere((c) => c['id'] == id);

    setUp(() async {
      await editor.openFiles([PhotoFile('a.png', path: at('a.png'))]);
      editor.change({'stock': null, 'medium': null});
      controls = PanelControls(editor);
    });

    test('are the same list whatever the film, each complete', () {
      final without = controls.describe();
      controls.set('stock', 'gold200');
      final withFilm = controls.describe();
      expect([for (final c in withFilm) c['id']], [for (final c in without) c['id']]);
      final ids = {for (final c in without) c['id']};
      expect(ids.length, without.length, reason: 'no control is listed twice');
      for (final c in withFilm) {
        expect(c['title'], isA<String>(), reason: '${c['id']}');
        expect(c['tab'], isIn(['Film', 'Light', 'Print']), reason: '${c['id']}');
        expect(c['section'], isA<String>(), reason: '${c['id']}');
        expect(c['available'], isA<bool>(), reason: '${c['id']}');
        switch (c['kind']) {
          case 'slider':
            expect((c['min'] as num) < (c['max'] as num), isTrue, reason: '${c['id']}');
            expect((c['step'] as num) > 0, isTrue, reason: '${c['id']}');
            expect(c['value'], isA<num>(), reason: '${c['id']}');
          case 'menu':
            expect(c['choices'], isA<List>(), reason: '${c['id']}');
          case 'toggle':
            expect(c['value'], isA<bool>(), reason: '${c['id']}');
          default:
            fail('${c['id']} is a ${c['kind']}');
        }
      }
      // It all goes to the plug-in as JSON.
      expect(() => jsonEncode(withFilm), returnsNormally);
    });

    test('offer what the film offers', () {
      expect(control('stock')['value'], 'none');
      expect(control('profile:halation')['available'], isFalse);
      expect(control('medium')['available'], isFalse);
      expect(control('param:ev')['available'], isTrue);

      controls.set('stock', 'gold200');
      expect(editor.edit['stock'], 'gold200');
      expect(control('stock')['value'], 'gold200');
      expect(control('profile:halation')['available'], isTrue);
      expect(control('profile:couplers')['available'], isFalse, reason: 'this film has none');
      final medium = control('medium');
      expect(medium['available'], isTrue);
      expect([for (final c in medium['choices'] as List) (c as Map)['id']],
          ['match-film', 'screen', 'paper']);
    });

    test('change the edit as the inspector does', () {
      controls.set('stock', 'gold200');
      controls.set('param:ev', 1.5);
      expect((editor.edit['params'] as Map)['ev'], 1.5);
      expect(control('param:ev')['value'], 1.5);

      controls.set('profile:halation', 0.5);
      expect((editor.edit['profile'] as Map)['halation'], 0.5);

      controls.set('medium', 'screen');
      expect(editor.edit['medium'], 'screen');
      expect(editor.edit['mediumFollowsFilm'], isFalse);
      expect(control('digitalReference')['available'], isTrue);
      controls.set('digitalReference', 'graded-print');
      expect(editor.edit['digitalReference'], 'graded-print');
      controls.set('medium', 'match-film');
      expect(editor.edit['medium'], 'paper');
      expect(editor.edit['mediumFollowsFilm'], isTrue);

      controls.set('localTone', false);
      expect(editor.edit['localTone'], isFalse);
      controls.set('sceneLight', 'custom');
      expect(control('param:sceneLightKelvin')['available'], isTrue);
    });

    test('leave the edit alone for what it has no use for', () {
      final before = jsonEncode(editor.edit);
      controls.set('stock', 'no-such-film');
      controls.set('param:ev', 'bright');
      controls.set('localTone', 'yes');
      controls.set('nothing', 1);
      controls.set('negative:balance', 'none');
      expect(jsonEncode(editor.edit), before);
    });
  });

  group('a session', () {
    late PanelSession session;

    /// A request for photos `names`, as the Lightroom Classic plug-in writes it.
    String request(List<String> names, {String kind = 'film'}) {
      final path = at('Lightroom Classic.fotufilmroundtrip');
      File(path).writeAsStringSync(jsonEncode({
        'fotufilmRoundTrip': 1,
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

    void command(int number, Object value) {
      File(at('command-$number.json.writing')).writeAsStringSync(jsonEncode(value));
      File(at('command-$number.json.writing')).renameSync(at('command-$number.json'));
    }

    /// The session's answer once it is to command `seq` (and says `status`).
    Future<Json> answer(int seq, [String status = 'ready']) async {
      for (var waited = 0; waited < 500; waited++) {
        final file = File(at('state.json'));
        if (file.existsSync()) {
          final state = jsonDecode(file.readAsStringSync()) as Json;
          if (state['seq'] == seq && state['status'] == status) return state;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      throw StateError('no answer to command $seq');
    }

    Json control(Json state, String id) =>
        (state['controls'] as List).cast<Json>().firstWhere((c) => c['id'] == id);

    test('opens the photograph, takes the panel\'s changes, and Apply exports every photograph',
        () async {
      session = PanelSession(editor, request(['a.ARW', 'b.ARW']));
      final serving = session.serve();

      var state = await answer(0);
      expect((state['photo'] as Map)['name'], 'a.ARW');
      expect((state['photo'] as Map)['count'], 2);
      expect(state['error'], isNull);
      final preview = state['preview'] as String;
      expect(File(preview).readAsStringSync(), 'developed');
      expect(engine.exports.single['type'], 'image/jpeg');
      expect(engine.exports.single['maxEdge'], PanelSession.previewEdge);
      expect(editor.documents.length, 1, reason: 'the other photograph waits for Apply');

      command(1, {
        'set': {'stock': 'gold200', 'param:ev': 1.5},
      });
      state = await answer(1);
      expect(control(state, 'stock')['value'], 'gold200');
      expect(control(state, 'param:ev')['value'], 1.5);
      expect(control(state, 'profile:halation')['available'], isTrue);
      expect(state['preview'], isNot(preview), reason: 'each develop is a new picture');
      expect((engine.exports.last['edit'] as Map)['stock'], 'gold200');

      command(2, {'reset': true});
      state = await answer(2);
      expect(control(state, 'param:ev')['value'], 0);
      expect(control(state, 'stock')['value'], 'gold200', reason: 'the film stays');

      command(3, {
        'set': {'param:ev': -1},
      });
      await answer(3);
      command(4, {'apply': true});
      state = await answer(4, 'done');
      expect(state['saved'], [at('a-Fotufilm.tif'), at('b-Fotufilm.tif')]);
      expect(File(at('a-Fotufilm.tif')).existsSync(), isTrue);
      expect(File(at('b-Fotufilm.tif')).existsSync(), isTrue);
      final written = [for (final e in engine.exports) if (e['type'] == 'image/tiff') e];
      expect(written.length, 2);
      expect(written.every((e) => e['maxEdge'] == null), isTrue, reason: 'at full size');
      expect([for (final e in written) ((e['edit'] as Map)['params'] as Map)['ev']], [-1, -1],
          reason: 'each with the panel\'s edit');
      expect(editor.documents.length, 1, reason: 'a photograph opened for Apply is closed again');

      command(5, {'close': true});
      await serving;
    });

    test('a negative opens as one and keeps its reading through Reset', () async {
      session = PanelSession(editor, request(['scan.ARW'], kind: 'negative'));
      final serving = session.serve();
      var state = await answer(0);
      expect((state['photo'] as Map)['negative'], isTrue);
      expect(control(state, 'negative:scanLight')['available'], isTrue);
      expect(control(state, 'format')['available'], isFalse);

      command(1, {
        'set': {'negative:scanLight': 'screen'},
      });
      state = await answer(1);
      expect(control(state, 'negative:scanLight')['value'], 'screen');
      command(2, {'reset': true});
      state = await answer(2);
      expect((state['photo'] as Map)['negative'], isTrue);
      expect(control(state, 'negative:scanLight')['value'], 'screen');
      command(3, {'close': true});
      await serving;
    });

    test('a request that cannot be read is answered with why, and the session ends', () async {
      File(at('bad.fotufilmroundtrip')).writeAsStringSync('{}');
      session = PanelSession(editor, at('bad.fotufilmroundtrip'));
      await session.serve();
      final state = jsonDecode(File(at('state.json')).readAsStringSync()) as Json;
      expect(state['error'], contains('not a Fotufilm request'));
      expect(state['photo'], isNull);
      expect(state['controls'], isEmpty);
    });
  });

  group('an export session', () {
    /// Writes a `.fotufilmlook` file holding `presets` and returns its path.
    String writeLook(String filename, List<Preset> presets) {
      final path = at(filename);
      File(path).writeAsStringSync(lookText(editor.catalogue, presets));
      return path;
    }

    String exportRequest(String lookPath, {String? preset, String kind = 'film'}) {
      final path = at('Lightroom Classic.fotufilmroundtrip');
      File(path).writeAsStringSync(jsonEncode({
        'fotufilmRoundTrip': 1,
        'sender': 'Lightroom Classic',
        'kind': kind,
        'mode': 'export',
        'look': {'path': lookPath, 'preset': ?preset},
        'photos': const <Json>[],
      }));
      return path;
    }

    void command(int number, Object value) {
      File(at('command-$number.json.writing')).writeAsStringSync(jsonEncode(value));
      File(at('command-$number.json.writing')).renameSync(at('command-$number.json'));
    }

    Future<Json> answer(int seq) async {
      for (var waited = 0; waited < 500; waited++) {
        final file = File(at('state.json'));
        if (file.existsSync()) {
          final state = jsonDecode(file.readAsStringSync()) as Json;
          if (state['seq'] == seq) return state;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      throw StateError('no answer to command $seq');
    }

    test('loads a .fotufilmlook file and streams JPEG, TIFF and PNG develops without kept edits',
        () async {
      final warmEdit = defaultEdit(editor.catalogue, 'gold200', 'paper');
      (warmEdit['params'] as Map)['ev'] = 0.75;
      final coolEdit = defaultEdit(editor.catalogue, 'gold200', 'screen');
      (coolEdit['params'] as Map)['ev'] = -0.5;
      final lookPath = writeLook('looks.fotufilmlook', [
        Preset('1', 'Warm Gold', CopiedSettings(['filmStock', 'lightExposure', 'printPaper'], warmEdit)),
        Preset('2', 'Cool Gold', CopiedSettings(['filmStock', 'lightExposure', 'printPaper'], coolEdit)),
      ]);

      // Pre-existing kept edit on a.ARW (matching engine identity `id-a.ARW`) and autoFilm must
      // not leak into or be overwritten by export mode.
      editor.settings.set('autoFilm', true);
      editor.settings.set('keptEdit:id-a.ARW', '{"stock":null}');

      final session = PanelSession(editor, exportRequest(lookPath, preset: 'Cool Gold'));
      final serving = session.serve();

      var state = await answer(0);
      expect(state['status'], 'ready');
      expect(state['pid'], pid);
      expect(state['error'], isNull);
      expect((state['look'] as Map)['name'], 'Cool Gold');
      expect((state['look'] as Map)['stock'], 'gold200');
      expect(state['controls'], isEmpty);

      // 1. Export JPEG with explicit quality, maxEdge, preserveWithoutLocation, overwrite = true.
      File(at('a-out.jpg')).writeAsStringSync('placeholder');
      command(1, {
        'develop': {
          'source': at('a.ARW'),
          'result': at('a-out.jpg'),
          'name': 'a.ARW',
          'type': 'image/jpeg',
          'quality': 82,
          'metadata': 'preserveWithoutLocation',
          'maxEdge': 2048,
          'overwrite': true,
        },
      });
      state = await answer(1);
      expect(state['error'], isNull);
      expect(File(at('a-out.jpg')).readAsStringSync(), 'developed');
      expect(engine.exports.last['type'], 'image/jpeg');
      expect(engine.exports.last['quality'], closeTo(0.82, 1e-6));
      expect(engine.exports.last['metadata'], 'preserveWithoutLocation');
      expect(engine.exports.last['maxEdge'], 2048);
      expect((engine.exports.last['edit'] as Map)['stock'], 'gold200');
      expect(((engine.exports.last['edit'] as Map)['params'] as Map)['ev'], -0.5);
      expect(editor.documents, isEmpty, reason: 'documents close after each streamed export');

      // 2. Refuse to overwrite an existing file when overwrite is false (batch library mode).
      File(at('b-Fotufilm.tif')).writeAsStringSync('existing');
      command(2, {
        'develop': {
          'source': at('b.ARW'),
          'result': at('b-Fotufilm.tif'),
          'name': 'b.ARW',
          'type': 'image/tiff',
          'overwrite': false,
        },
      });
      state = await answer(2);
      expect(state['error'], contains('already there'));
      expect(File(at('b-Fotufilm.tif')).readAsStringSync(), 'existing');

      // 3. Export PNG to a fresh path (state.saved stays O(1), holding only the latest result).
      command(3, {
        'develop': {
          'source': at('b.ARW'),
          'result': at('b-out.png'),
          'name': 'b.ARW',
          'type': 'image/png',
          'metadata': 'strip',
        },
      });
      state = await answer(3);
      expect(state['error'], isNull);
      expect(File(at('b-out.png')).existsSync(), isTrue);
      expect(engine.exports.last['type'], 'image/png');
      expect(engine.exports.last['metadata'], 'strip');
      expect(state['saved'], [at('b-out.png')]);

      command(4, {'close': true});
      await serving;
      // Wait past any kept-edit debounce window and verify zero side effects on Fotufilm state.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(editor.settings.get<String>('keptEdit:id-a.ARW'), '{"stock":null}');
      expect(editor.settings.get<String>('keptEdit:id-b.ARW'), isNull);
      expect(engine.suggestionCalls, isEmpty,
          reason: 'export mode never runs suggestFilm or recordFilmChoice');
    });

    test('develops scanned negatives in export mode while preserving their negative reading',
        () async {
      final edit = defaultEdit(editor.catalogue, 'gold200', 'paper');
      final lookPath = writeLook('neg.fotufilmlook', [
        Preset('1', 'Gold Print', CopiedSettings(['filmStock', 'printPaper'], edit)),
      ]);
      final session = PanelSession(editor, exportRequest(lookPath, kind: 'negative'));
      final serving = session.serve();
      await answer(0);

      command(1, {
        'develop': {
          'source': at('scan.ARW'),
          'result': at('scan-Fotufilm.tif'),
          'name': 'scan.ARW',
          'negative': true,
          'type': 'image/tiff',
        },
      });
      final state = await answer(1);
      expect(state['error'], isNull);
      expect((engine.exports.last['edit'] as Map)['negative'], isNotNull);
      expect((engine.exports.last['edit'] as Map)['stock'], 'gold200');
      expect(File(at('scan-Fotufilm.tif')).existsSync(), isTrue);

      command(2, {'close': true});
      await serving;
    });

    test('cancels an in-flight develop immediately when cancel file appears without orphan output',
        () async {
      final lookPath = writeLook('one.fotufilmlook', [
        Preset('1', 'Warm Gold',
            CopiedSettings(['filmStock'], defaultEdit(editor.catalogue, 'gold200', 'paper'))),
      ]);
      final session = PanelSession(editor, exportRequest(lookPath));
      final serving = session.serve();
      await answer(0);

      engine.holdExports = true;
      command(1, {
        'develop': {
          'source': at('a.ARW'),
          'result': at('cancelled.tif'),
          'name': 'a.ARW',
          'type': 'image/tiff',
        },
      });
      for (var i = 0; i < 100 && engine.pendingExport == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(engine.pendingExport, isNotNull);

      File(at('cancel')).writeAsStringSync('1');
      await serving;
      expect(engine.cancelCount, greaterThan(0));
      expect(File(at('cancelled.tif')).existsSync(), isFalse);
      expect(editor.documents, isEmpty);
    });

    test('ends cleanly when abandoned (no alive heartbeat)', () async {
      final lookPath = writeLook('one.fotufilmlook', [
        Preset('1', 'Warm Gold',
            CopiedSettings(['filmStock'], defaultEdit(editor.catalogue, 'gold200', 'paper'))),
      ]);
      final session = PanelSession(editor, exportRequest(lookPath),
          patience: const Duration(milliseconds: 20));
      await session.serve().timeout(const Duration(seconds: 5));
      expect(File(at('state.json')).existsSync(), isTrue);
    });

    test('panel mode pauses autoFilm, skips keptEdits on temporarySources, and handles shared sources',
        () async {
      editor.settings.set('autoFilm', true);
      final reqPath = at('Lightroom Classic.fotufilmroundtrip');
      File(reqPath).writeAsStringSync(jsonEncode({
        'fotufilmRoundTrip': 1,
        'sender': 'Lightroom Classic',
        'kind': 'film',
        'temporarySources': true,
        'photos': [
          {
            'source': at('shared.tif'),
            'result': at('shared-Fotufilm.tif'),
            'closed': at('1.closed'),
            'name': 'shared.tif',
          },
          {
            'source': at('shared.tif'),
            'result': at('shared-Fotufilm-2.tif'),
            'closed': at('2.closed'),
            'name': 'shared.tif',
          },
        ],
      }));
      final session = PanelSession(editor, reqPath);
      final serving = session.serve();
      var state = await answer(0);
      expect(engine.suggestionCalls, isEmpty, reason: 'panel mode pauses autoFilm');
      expect((state['controls'] as List).cast<Json>().firstWhere((c) => c['id'] == 'stock')['value'],
          'none');

      command(1, {'apply': true});
      state = await answer(1);
      // Wait for status == 'done'.
      for (var i = 0; i < 200 && state['status'] != 'done'; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        state = jsonDecode(File(at('state.json')).readAsStringSync()) as Json;
      }
      expect(state['status'], 'done');
      expect(state['saved'], [at('shared-Fotufilm.tif'), at('shared-Fotufilm-2.tif')]);
      expect(File(at('shared-Fotufilm.tif')).existsSync(), isTrue);
      expect(File(at('shared-Fotufilm-2.tif')).existsSync(), isTrue);
      expect(editor.settings.get<String>('keptEdit:id-shared.tif'), isNull,
          reason: 'temporarySources does not accumulate dead kept edits');

      command(2, {'close': true});
      await serving;
    });

    test('reports missing look file, missing preset, and missing film stock cleanly', () async {
      var session = PanelSession(editor, exportRequest(at('missing.fotufilmlook')));
      await session.serve();
      var state = jsonDecode(File(at('state.json')).readAsStringSync()) as Json;
      expect(state['status'], 'error');
      expect(state['error'], contains('could not be read'));

      final lookPath = writeLook('one.fotufilmlook', [
        Preset('1', 'Warm Gold',
            CopiedSettings(['filmStock'], defaultEdit(editor.catalogue, 'gold200', 'paper'))),
      ]);
      session = PanelSession(editor, exportRequest(lookPath, preset: 'No Such Preset'));
      await session.serve();
      state = jsonDecode(File(at('state.json')).readAsStringSync()) as Json;
      expect(state['status'], 'error');
      expect(state['error'], contains('No Such Preset'));

      final uninstalledPath = at('uninstalled.fotufilmlook');
      File(uninstalledPath).writeAsStringSync(jsonEncode({
        'format': 'fotufilm-look',
        'version': 1,
        'presets': [
          {
            'name': 'Rare Film',
            'settings': {
              'sections': ['filmStock'],
              'edit': defaultEdit(editor.catalogue, 'rare999', 'paper'),
            },
          },
        ],
      }));
      session = PanelSession(editor, exportRequest(uninstalledPath));
      await session.serve();
      state = jsonDecode(File(at('state.json')).readAsStringSync()) as Json;
      expect(state['status'], 'error');
      expect(state['error'], contains('rare999'));
    });

    test('rejects mismatched output extension in develop command', () async {
      final lookPath = writeLook('one.fotufilmlook', [
        Preset('1', 'Warm Gold',
            CopiedSettings(['filmStock'], defaultEdit(editor.catalogue, 'gold200', 'paper'))),
      ]);
      final session = PanelSession(editor, exportRequest(lookPath));
      final serving = session.serve();
      await answer(0);

      command(1, {
        'develop': {
          'source': at('a.ARW'),
          'result': at('a.jpg'),
          'type': 'image/png',
        },
      });
      final state = await answer(1);
      expect(state['error'], contains('does not match'));

      command(2, {'close': true});
      await serving;
    });
  });
}
