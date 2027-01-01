import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/app/commands.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/recent_exports.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/export_button.dart';
import 'package:fotufilm_flutter/ui/workspace/recent_exports.dart';
import 'package:fotufilm_flutter/ui/workspace/toolbar.dart';

/// An engine that answers every export as written.
class _Engine implements EngineConnection {
  @override
  Future<EngineReply> call(String method,
          [Map<String, dynamic> params = const {}, Uint8List? payload]) async =>
      EngineReply(<String, dynamic>{
        if (method == 'exportBatch')
          'written': [
            {'path': '/out/a.png'},
            {'path': '/out/b.png'},
          ],
      }, null);

  @override
  Future<EngineReply> callWithProgress(String method, Map<String, dynamic> params,
          void Function(Map<String, dynamic> progress) onProgress) =>
      call(method, params);

  @override
  Future<EngineReply> callInBackground(String method, Map<String, dynamic> params,
          [void Function(Map<String, dynamic> progress)? onProgress]) =>
      call(method, params);

  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) =>
      call(method, params);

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

  group('what is kept', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.macOS);
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    Future<EditorModel> editing() async {
      final editor = EditorModel(await Catalogue.load())..engine = _Engine();
      for (final (i, name) in ['a', 'b'].indexed) {
        editor.documents.add(PhotoDocument(
          path: '/roll/$name.png',
          handle: i + 1,
          width: 600,
          height: 400,
          history: History(defaultEdit(editor.catalogue)),
        ));
      }
      editor.activeIndex = 0;
      return editor;
    }

    test('a photo and a batch join the list, the newest first', () async {
      final editor = await editing();
      await editor.exporter.exportPhoto(path: '/out/one.png');
      await editor.exporter.exportAll(directory: '/out');
      final [batch, one] = editor.exporter.recent.list;
      expect((batch.path, batch.count), ('/out/a.png', 2));
      expect((one.path, one.count), ('/out/one.png', null));
    });

    test('what goes back to another app is left out', () async {
      final editor = await editing();
      final saved = await editor.exporter.exportTo(editor.active!, '/tmp/back.tif',
          type: 'image/tiff', metadata: 'preserve', title: 'Export');
      expect(saved, isNotNull);
      expect(editor.exporter.recent.list, isEmpty);
    });

    test('the last ten are kept for the next launch, a replaced file once', () {
      final settings = AppSettings.memory();
      final recent = RecentExports(settings);
      for (var i = 0; i < 12; i++) {
        recent.add('/out/$i.png');
      }
      recent.add('/out/5.png');
      final next = RecentExports(settings).list;
      expect(next.map((e) => e.filename),
          [for (final i in [5, 11, 10, 9, 8, 7, 6, 4, 3, 2]) '$i.png']);
    });

    test('nothing is kept where files cannot be shown', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final recent = RecentExports(AppSettings.memory())..add('/cache/a.png');
      expect(recent.list, isEmpty);
    });
  });

  test('a batch whose first file went is found by its folder', () async {
    final folder = Directory.systemTemp.createTempSync('exports');
    addTearDown(() => folder.deleteSync(recursive: true));
    final at = DateTime(2027);
    final path = '${folder.path}/a.png';
    expect(await RecentExport(path: path, at: at, count: 3).find(), folder.path);
    expect(await RecentExport(path: path, at: at).find(), isNull);
    File(path).createSync();
    expect(await RecentExport(path: path, at: at).find(), path);
  });

  test('when an export was made', () {
    final now = DateTime(2027, 1, 1, 12);
    expect(exportAge(now, now), 'Just now');
    expect(exportAge(DateTime(2027, 1, 1, 11, 48), now), '12 min ago');
    expect(exportAge(DateTime(2027, 1, 1, 9, 5), now), 'January 1, 2027 at 9:05 AM');
  });

  testWidgets('the arrow lists them, opens one and shows it in the Finder', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final calls = <(String, Object?)>[];
    const window = MethodChannel('fotufilm/window');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(window, (call) async {
      calls.add((call.method, call.arguments));
      return true;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(window, null));

    final folder = Directory.systemTemp.createTempSync('exports');
    addTearDown(() => folder.deleteSync(recursive: true));
    final here = '${folder.path}/harbour.png';
    File(here).createSync();
    late final EditorModel editor;
    await tester.runAsync(() async {
      await IconLibrary.load();
      editor = EditorModel(await Catalogue.load());
    });
    editor.exporter.recent
      ..add('${folder.path}/pier.png')
      ..add(here);

    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(
        data: const MediaQueryData(size: Size(800, 600)),
        child: Overlay(initialEntries: [
          OverlayEntry(
              builder: (_) => Align(
                  alignment: Alignment.topRight, child: ExportButton(editor: editor, tooltip: 'Export', onPressed: () {}))),
        ]),
      ),
    ));
    Future<void> open() async {
      await tester.tap(find.bySemanticsLabel('Recent exports'));
      await tester.pump();
      // The files are looked for on the disk.
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pumpAndSettle();
    }

    await open();
    expect(find.text('Moved or deleted'), findsOneWidget);
    expect(find.text('Just now'), findsOneWidget);
    await tester.tap(find.text('pier.png'));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);

    await tester.tap(find.text('harbour.png'));
    await tester.pumpAndSettle();
    expect(calls.single, ('openFile', here));
    expect(find.text('Recent Exports'), findsNothing);

    calls.clear();
    await open();
    await tester.tap(find.bySemanticsLabel('Show in Finder').first);
    await tester.pumpAndSettle();
    expect(calls.single.$1, 'reveal');
    expect(calls.single.$2, [here]);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('the arrow stands beside Export once something was exported', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1;
    late final EditorModel editor;
    await tester.runAsync(() async {
      await IconLibrary.load();
      editor = EditorModel(await Catalogue.load());
    });
    void nothing() {}
    final commands = EditorCommands(
        editor,
        CommandActions(
            open: nothing,
            export: nothing,
            copySettings: nothing,
            savePreset: nothing,
            managePresets: nothing,
            importLooks: nothing));
    for (final width in const [1200.0, 840.0, 500.0]) {
      tester.view.physicalSize = Size(width, 600);
      editor.layout
        ..window = width
        ..compact = width <= 833;
      editor.exporter.recent.list = [];
      Widget bar() => Directionality(
            textDirection: TextDirection.ltr,
            child: PaletteScope(
              palette: Palette.light,
              child: Overlay(key: ValueKey(width), initialEntries: [
                OverlayEntry(
                    builder: (_) => Align(
                        alignment: Alignment.topCenter,
                        child: ListenableBuilder(
                            listenable: editor,
                            builder: (_, _) => EditorToolbar(commands: commands)))),
              ]),
            ),
          );
      await tester.pumpWidget(bar());
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Recent exports'), findsNothing);
      editor.exporter.recent.add('/out/a.png');
      editor.notify();
      await tester.pumpAndSettle();
      final arrow = tester.getRect(find.bySemanticsLabel('Recent exports'));
      expect(arrow.width, greaterThan(0));
      // Joined to Export, which is named where there is room.
      expect(arrow.left, tester.getRect(find.bySemanticsLabel(RegExp(r'^Export($| \()'))).right + 1);
      expect(find.text('Export'), width == 1200 ? findsOneWidget : findsNothing);
      expect(tester.takeException(), isNull, reason: '$width');
    }
    debugDefaultTargetPlatformOverride = null;
  });
}
