// Photos whose contents are not on this computer: browsing neither downloads nor reads them whole.
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/host_thumbnails.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/photo_strip.dart';

class _Engine implements EngineConnection {
  _Engine({this.away = false, this.network = false});
  bool away, network;
  final calls = <(String, Map<String, dynamic>)>[];

  Iterable<Object?> asked(String method, [String key = 'path']) =>
      [for (final c in calls) if (c.$1 == method) c.$2[key]];

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    calls.add((method, params));
    return switch (method) {
      'fileReach' => EngineReply(<String, dynamic>{'away': away, 'network': network}, null),
      'thumbnail' => EngineReply(<String, dynamic>{
          'width': 3, 'height': 2, //
          'payloads': {'thumbnail': [0, 24]},
          if (away) 'away': true,
        }, Uint8List(24)),
      'importPath' => EngineReply(<String, dynamic>{
          'handle': 7, 'identity': 'id', 'negative': <String, dynamic>{'reading': 2}, //
        }, null),
      'fileIdentities' => EngineReply(<String, dynamic>{
          'identities': ['id'],
        }, null),
      _ => EngineReply(<String, dynamic>{}, null),
    };
  }

  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) => call(method, params);
  @override
  Map<String, dynamic> get capabilities => const {};
  @override
  int? get address => null;
  @override
  bool get picturesAreDisplayP3 => true;
  @override
  bool get opensPaths => true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async => catalogue = await Catalogue.load());

  EditorModel editing(_Engine engine) => EditorModel(catalogue)
    ..engine = engine
    ..settings.set('library.folders', [
      {'id': 'f', 'path': '/cloud', 'name': 'cloud', 'added': 1},
    ]);

  test('a scan that is not downloaded is read for an export and not to browse', () async {
    final engine = _Engine(away: true);
    final frames = editing(engine).strip.frames;
    expect(await frames.read('/cloud/1.tif', wanted: () => true), isNull);
    expect(engine.asked('importPath'), isEmpty);

    // An export that asks while somebody browses gets it, and so do they.
    final browsed = frames.read('/cloud/1.tif', wanted: () => true);
    final exported = frames.read('/cloud/1.tif');
    expect((await exported)?.handle, 7);
    expect(await browsed, isNotNull);

    // Once it is here, browsing reads it too.
    engine.away = false;
    expect(await frames.read('/cloud/2.tif', wanted: () => true), isNotNull);
  });

  test('a photo that would come over the network is not read to mark it edited', () async {
    for (final engine in [_Engine(away: true), _Engine(network: true)]) {
      final editor = editing(engine), frames = editor.strip.frames;
      editor.library.noteEdited('/cloud/edited.jpg', edited: true);
      await frames.identify('/cloud/edited.jpg');
      await frames.identify('/cloud/new.jpg');
      expect(engine.asked('fileIdentities', 'paths'), isEmpty);
      expect(frames.editedAt('/cloud/edited.jpg'), isTrue);
      expect(frames.editedAt('/cloud/new.jpg'), isFalse);
    }
    final near = _Engine();
    await editing(near).strip.frames.identify('/cloud/1.jpg');
    expect(near.asked('fileIdentities', 'paths'), hasLength(1));
  });

  testWidgets('a picture drawn without the file is drawn again once it is here', (tester) async {
    await tester.runAsync(() async {
      final engine = _Engine(away: true);
      final thumbnails = HostThumbnails(() => engine);
      await thumbnails.request('/cloud/1.jpg', maxEdge: 256);
      engine.away = false;
      await thumbnails.request('/disk/1.jpg', maxEdge: 256);
      thumbnails
        ..arrived('/cloud/1.jpg')
        ..arrived('/disk/1.jpg');
      expect(thumbnails.peek('/cloud/1.jpg', 256), isNull);
      expect(thumbnails.peek('/disk/1.jpg', 256), isNotNull);
      await thumbnails.request('/cloud/1.jpg', maxEdge: 256);
      thumbnails.arrived('/cloud/1.jpg');
      expect(thumbnails.peek('/cloud/1.jpg', 256), isNotNull);
    });
  });

  testWidgets("the strip asks for a camera's small picture before a larger one", (tester) async {
    final engine = _Engine();
    final editor = editing(engine);
    // This engine opens none of them, so both wait.
    await editor.strip.openRoll([
      PhotoFile('1.nef', path: '/cloud/1.nef'),
      PhotoFile('2.tif', path: '/cloud/2.tif'),
    ], shown: '/cloud/1.nef');
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(
        data: const MediaQueryData(size: Size(800, 200)),
        child: PaletteScope(palette: Palette.darkPalette, child: PhotoStrip(editor: editor)),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pump();
    List<Object?> edges(String path) =>
        [for (final c in engine.calls) if (c.$1 == 'thumbnail' && c.$2['path'] == path) c.$2['maxEdge']];
    expect(edges('/cloud/1.nef'), [HostThumbnails.smallEdge, 256]);
    expect(edges('/cloud/2.tif'), [256]);
  });
}
