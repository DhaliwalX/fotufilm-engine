// Vogel is the render engine a session starts on wherever the host offers it; an engine picked in
// Settings is kept, and a host without Vogel runs its own engine without complaint. Someone who
// used an earlier version is asked once whether to use Vogel or keep Halide.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/app_dialogs.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/startup.dart';

class _Host implements EngineConnection {
  _Host(this.engines, {this.vogelFails = false});
  final List<String> engines;
  final bool vogelFails;
  final switches = <String>[];

  @override
  Future<EngineReply> call(
    String method, [
    Map<String, dynamic> params = const {},
    Uint8List? payload,
  ]) async {
    if (method == 'setRenderEngine') {
      final id = params['engine'] as String;
      if (id == 'vogel' && vogelFails) throw Exception('Vogel could not start');
      switches.add(id);
      return EngineReply({'renderEngine': id, 'backendName': id}, null);
    }
    return EngineReply(<String, dynamic>{}, null);
  }

  @override
  Future<EngineReply> callWithProgress(
    String method,
    Map<String, dynamic> params,
    void Function(Map<String, dynamic> progress) onProgress,
  ) => call(method, params);

  @override
  Future<EngineReply> callInBackground(
    String method,
    Map<String, dynamic> params, [
    void Function(Map<String, dynamic> progress)? onProgress,
  ]) => call(method, params);

  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) => call(method, params);

  @override
  void cancel() {}
  @override
  void cancelBackground() {}
  @override
  bool get exportsInBackground => false;
  @override
  Map<String, dynamic> get capabilities => {
    'renderEngines': [
      for (final id in engines) {'id': id, 'label': id},
    ],
  };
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
  setUpAll(() async => catalogue = await Catalogue.load());

  test('a host with Vogel starts on Vogel when nothing was chosen', () async {
    final editor = EditorModel(catalogue, settings: AppSettings.memory());
    final host = _Host(['halide', 'vogel']);
    await editor.adoptRenderEngine(host);
    expect(host.switches, ['vogel']);
    expect(editor.isVogelEngine, isTrue);
    expect(editor.error, isNull);
  });

  test('Halide chosen in Settings is kept', () async {
    final settings = AppSettings.memory()..set('renderEngine', 'halide');
    final editor = EditorModel(catalogue, settings: settings);
    final host = _Host(['halide', 'vogel']);
    await editor.adoptRenderEngine(host);
    expect(host.switches, isEmpty);
    expect(editor.isVogelEngine, isFalse);
  });

  test('a host without Vogel runs its own engine without an error', () async {
    final editor = EditorModel(catalogue, settings: AppSettings.memory());
    await editor.adoptRenderEngine(_Host(['halide']));
    expect(editor.isVogelEngine, isFalse);
    expect(editor.error, isNull);
  });

  test('the default stays on Halide when Vogel cannot start; a chosen Vogel says why', () async {
    final editor = EditorModel(catalogue, settings: AppSettings.memory());
    await editor.adoptRenderEngine(_Host(['halide', 'vogel'], vogelFails: true));
    expect(editor.isVogelEngine, isFalse);
    expect(editor.error, isNull);

    final settings = AppSettings.memory()..set('renderEngine', 'vogel');
    final chosen = EditorModel(catalogue, settings: settings);
    await chosen.adoptRenderEngine(_Host(['halide', 'vogel'], vogelFails: true));
    expect(chosen.error, contains('Vogel could not start'));
  });

  group('the 2.0 question about Vogel', () {
    Future<(EditorModel, _Host)> launched(
      AppSettings settings, {
      List<String> engines = const ['halide', 'vogel'],
      bool vogelFails = false,
    }) async {
      final editor = EditorModel(catalogue, settings: settings);
      final host = _Host(engines, vogelFails: vogelFails);
      await editor.adoptRenderEngine(host);
      editor.engine = host;
      return (editor, host);
    }

    test('is asked of a returning user, and the other offers wait for the answer', () async {
      final (editor, host) = await launched(AppSettings.memory(keptBefore: true));
      var resumed = 0;
      editor.vogelIntro.launch(then: () => resumed++);
      expect(editor.dialogs.requested, AppDialog.vogelIntro);
      expect(resumed, 0);

      await editor.vogelIntro.choose('halide');
      expect(resumed, 1);
      expect(editor.isVogelEngine, isFalse);
      expect(host.switches.last, 'halide');
      expect(editor.settings.get<String>('renderEngine'), 'halide');
      expect(editor.settings.isStored('renderEngine'), isTrue);

      // Asked once: not on the next launch, nor after Reset All Settings.
      editor.settings.resetAll();
      final again = EditorModel(catalogue, settings: editor.settings);
      again.engine = host;
      again.dialogs.requested = null;
      again.vogelIntro.launch(then: () => resumed++);
      expect(again.dialogs.requested, isNull);
      expect(resumed, 2);
    });

    test('Use Vogel keeps Vogel as the Settings choice', () async {
      final (editor, host) = await launched(AppSettings.memory(keptBefore: true));
      editor.vogelIntro.launch();
      await editor.vogelIntro.choose('vogel');
      expect(editor.isVogelEngine, isTrue);
      expect(host.switches, ['vogel']);
      expect(editor.settings.isStored('renderEngine'), isTrue);
      expect(editor.settings.get<bool>('vogelIntroSeen'), isTrue);
    });

    test('a returning user who chose Halide is asked; one who chose Vogel is not', () async {
      final (halide, _) = await launched(
        AppSettings.memory(keptBefore: true)..set('renderEngine', 'halide'),
      );
      halide.vogelIntro.launch();
      expect(halide.dialogs.requested, AppDialog.vogelIntro);

      final (vogel, _) = await launched(
        AppSettings.memory(keptBefore: true)..set('renderEngine', 'vogel'),
      );
      vogel.vogelIntro.launch();
      expect(vogel.dialogs.requested, isNull);
      expect(vogel.settings.get<bool>('vogelIntroSeen'), isTrue);
    });

    test('someone new to Fotufilm is not asked, then or later', () async {
      final (editor, _) = await launched(AppSettings.memory());
      var resumed = 0;
      editor.vogelIntro.launch(then: () => resumed++);
      expect(editor.dialogs.requested, isNull);
      expect(resumed, 1);
      expect(editor.settings.get<bool>('vogelIntroSeen'), isTrue);
    });

    test('is not asked where the host has one engine, or Vogel could not start', () async {
      final (single, _) = await launched(
        AppSettings.memory(keptBefore: true),
        engines: const ['vogel'],
      );
      single.vogelIntro.launch();
      expect(single.dialogs.requested, isNull);

      final (failed, _) = await launched(AppSettings.memory(keptBefore: true), vogelFails: true);
      failed.vogelIntro.launch();
      expect(failed.dialogs.requested, isNull);
      // Left to ask on a launch where Vogel starts.
      expect(failed.settings.isStored('vogelIntroSeen'), isFalse);
    });

    test('closed without an answer, the offers go on and it is asked next time', () async {
      final (editor, _) = await launched(AppSettings.memory(keptBefore: true));
      var resumed = 0;
      editor.vogelIntro.launch(then: () => resumed++);
      editor.vogelIntro.dialogClosed();
      expect(resumed, 1);
      expect(editor.settings.isStored('vogelIntroSeen'), isFalse);
    });
  });

  test('the launch card names the engine the session starts on, never the other', () async {
    final editor = EditorModel(catalogue);
    final labels = <String>[editor.startup.value.label];
    editor.startup.addListener(() => labels.add(editor.startup.value.label));
    await editor.adoptRenderEngine(_Host(['halide', 'vogel']));
    expect(labels.last, 'Preparing vogel');
    labels.addAll([StartupState.connecting.label, StartupState.loadingFilms.label]);
    expect(labels.join().toLowerCase(), isNot(contains('halide')));
  });
}
