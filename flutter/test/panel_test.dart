import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/panel_controls.dart';
import 'package:fotufilm_flutter/model/panel_session.dart';

/// An engine that opens any path and writes every export where it is asked to.
class _Engine implements EngineConnection {
  final exports = <Map<String, dynamic>>[];
  var handles = 0;

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    if (method == 'importPath') {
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
      [void Function(Map<String, dynamic> progress)? onProgress]) async {
    exports.add(params);
    File(params['path'] as String).writeAsStringSync('developed');
    return EngineReply(<String, dynamic>{'path': params['path']}, null);
  }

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

/// A film that offers Halation and Push, printed on paper or shown on a screen.
Json _gold() => {
      'id': 'gold200',
      'name': 'Gold 200',
      'filmMedium': 'paper',
      'defaultMedium': 'screen',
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
    editor
      ..engine = engine
      ..stocks = [_gold()];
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
}
