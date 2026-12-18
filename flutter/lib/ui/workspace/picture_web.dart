// Browser WebGPU HDR/EDR photo presenter layer: mounts a dedicated `<canvas>` platform view
// via Flutter's `HtmlElementView.fromTagName` and hands it to `globalThis.fotufilmEngine`,
// bypassing Flutter Web's 8-bit sRGB Skwasm canvas so the viewfinder renders extended-range
// `rgba16float` Display P3 HDR directly onto EDR displays.
import 'dart:js_interop';

import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/widgets.dart';

@JS('fotufilmEngine')
external _WebLayerBridge? get _bridge;

extension type _WebLayerBridge(JSObject _) implements JSObject {
  external JSPromise<JSNumber> attachLayer(JSString layer, JSObject element);
  external JSPromise<JSAny?> detachLayer(JSString layer, JSNumber token);
}

extension type _HtmlCanvasElement(JSObject _) implements JSObject {
  external _CssStyleDeclaration get style;
  external void setAttribute(JSString name, JSString value);
}

extension type _CssStyleDeclaration(JSObject _) implements JSObject {
  external set width(JSString value);
  external set height(JSString value);
  external set display(JSString value);
  external set pointerEvents(JSString value);
}

Widget buildPresentedLayer(String layer) => _WebPresentedLayer(
      key: ValueKey(layer),
      layer: layer,
    );

class _WebPresentedLayer extends StatefulWidget {
  const _WebPresentedLayer({super.key, required this.layer});
  final String layer;

  @override
  State<_WebPresentedLayer> createState() => _WebPresentedLayerState();
}

class _WebPresentedLayerState extends State<_WebPresentedLayer> {
  int _token = 0;
  bool _disposed = false;

  void _onElementCreated(Object element) {
    final canvas = element as _HtmlCanvasElement;
    canvas.style
      ..width = '100%'.toJS
      ..height = '100%'.toJS
      ..display = 'block'.toJS
      ..pointerEvents = 'none'.toJS;
    canvas.setAttribute('data-fotu-layer'.toJS, widget.layer.toJS);

    final bridge = _bridge;
    if (bridge == null) return;
    final layerName = widget.layer;
    bridge.attachLayer(layerName.toJS, element as JSObject).toDart.then((jsToken) {
      final token = jsToken.toDartInt;
      if (_disposed) {
        if (token != 0) bridge.detachLayer(layerName.toJS, token.toJS);
      } else {
        _token = token;
      }
    }).catchError((_) {});
  }

  @override
  void dispose() {
    _disposed = true;
    final token = _token;
    _token = 0;
    if (token != 0) {
      _bridge?.detachLayer(widget.layer.toJS, token.toJS);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => HtmlElementView.fromTagName(
        key: ValueKey(widget.layer),
        tagName: 'canvas',
        hitTestBehavior: PlatformViewHitTestBehavior.transparent,
        onElementCreated: _onElementCreated,
      );
}
