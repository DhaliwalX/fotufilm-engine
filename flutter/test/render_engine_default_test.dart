// Vogel is the render engine a session starts on wherever the host offers it; an engine picked in
// Settings is kept, and a host without Vogel runs its own engine without complaint.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/editor.dart';

class _Host implements EngineConnection {
  _Host(this.engines, {this.vogelFails = false});
  final List<String> engines;
  final bool vogelFails;
  final switches = <String>[];

  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    if (method == 'setRenderEngine') {
      final id = params['engine'] as String;
      if (id == 'vogel' && vogelFails) throw Exception('Vogel could not start');
      switches.add(id);
      return EngineReply({'renderEngine': id, 'backendName': id}, null);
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
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) =>
      call(method, params);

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
}
