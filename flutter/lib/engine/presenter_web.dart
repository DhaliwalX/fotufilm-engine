// Browser WebGPU HDR/EDR presenter implementation (`web/src/flutter-bridge.js` ->
// `web/src/vogel-webgpu-presenter.js`). Draws GPU-resident Display P3 & extended-range HDR
// frames directly onto per-layer WebGPU `<canvas>` platform views with zero pixel readback.
import 'dart:js_interop';

import 'presenter.dart';

@JS('fotufilmEngine')
external _WebPresenterBridge? get _bridge;

extension type _WebPresenterBridge(JSObject _) implements JSObject {
  external JSPromise<_WebAttachAnswer?> presenterAttach();
  external JSPromise<JSObject?> presenterShow(JSNumber frame, JSNumber original);
  external JSPromise<JSObject?> presenterStage(JSNumber frame, JSNumber original);
  external JSPromise<JSBoolean> presenterCommitStaged(JSString layer, JSNumber frame);
  external JSPromise<JSAny?> presenterSetComparing(JSBoolean comparing, JSNumber durationMs);
  external JSPromise<JSAny?> presenterClear(JSString layer);
  external _WebDisplayHeadroom displayHeadroom();
  external JSFunction onHeadroomChange(JSFunction callback);
}

extension type _WebAttachAnswer(JSObject _) implements JSObject {
  external JSArray<JSString>? get layers;
  external _WebDisplayHeadroom? get display;
}

extension type _WebDisplayHeadroom(JSObject _) implements JSObject {
  external JSNumber? get headroom;
  external JSNumber? get stops;
  external JSBoolean? get exact;
}

class WebPlatformPresenter implements PresenterBackend {
  WebPlatformPresenter._(
    this._engine,
    this.layers, {
    required double headroom,
    required double stops,
    required bool exact,
  })  : _headroom = headroom,
        _stops = stops,
        _exact = exact {
    _engine.onHeadroomChange(
      ((_WebDisplayHeadroom info) {
        _applyDisplay(info);
        onHeadroomChange?.call();
      }).toJS,
    );
  }

  final _WebPresenterBridge _engine;

  @override
  final Set<String> layers;

  double _headroom;
  double _stops;
  bool _exact;

  @override
  double get displayHeadroom => _headroom;

  @override
  double get displayHeadroomStops => _stops;

  @override
  bool get displayHeadroomExact => _exact;

  @override
  void Function()? onHeadroomChange;

  void _applyDisplay(_WebDisplayHeadroom? info) {
    if (info == null) return;
    _headroom = (info.headroom?.toDartDouble ?? 1.0).clamp(1.0, 64.0);
    _stops = (info.stops?.toDartDouble ?? 0.0).clamp(0.0, 6.0);
    _exact = info.exact?.toDart ?? true;
  }

  static Future<PresenterBackend?> attachWeb() async {
    final engine = _bridge;
    if (engine == null) return null;
    try {
      final answer = await engine.presenterAttach().toDart;
      if (answer == null) return null;
      final jsLayers = answer.layers?.toDart;
      final layerSet = jsLayers != null
          ? {for (final l in jsLayers) l.toDart}
          : const {'preview', 'preview.original', 'detail', 'detail.original'};
      final disp = answer.display;
      return WebPlatformPresenter._(
        engine,
        layerSet,
        headroom: (disp?.headroom?.toDartDouble ?? 1.0).clamp(1.0, 64.0),
        stops: (disp?.stops?.toDartDouble ?? 0.0).clamp(0.0, 6.0),
        exact: disp?.exact?.toDart ?? true,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> show(int frame, {int original = 0}) async {
    final res = await _engine.presenterShow(frame.toJS, original.toJS).toDart;
    return res != null;
  }

  @override
  Future<bool> stage(int frame, {int original = 0}) async {
    final res = await _engine.presenterStage(frame.toJS, original.toJS).toDart;
    return res != null;
  }

  @override
  Future<void> commitStaged({
    required String layer,
    required int frame,
    required double width,
    required double height,
    required double m11,
    required double m12,
    required double m21,
    required double m22,
  }) async {
    await _engine.presenterCommitStaged(layer.toJS, frame.toJS).toDart;
  }

  @override
  Future<void> setComparing(bool comparing, {Duration duration = Duration.zero}) async {
    await _engine.presenterSetComparing(comparing.toJS, duration.inMilliseconds.toJS).toDart;
  }

  @override
  Future<void> clear(String layer) async {
    await _engine.presenterClear(layer.toJS).toDart;
  }
}

Future<PresenterBackend?> attachPlatform(int engineAddress) async => null;

Future<PresenterBackend?> attachWebPlatform() => WebPlatformPresenter.attachWeb();
