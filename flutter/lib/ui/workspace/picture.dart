// Drawing the engine's pictures. The presenter's layers are the platform's own, in Display P3
// (macOS `CAMetalLayer` via AppKitView, or browser WebGPU HDR `<canvas>` via HtmlElementView).
// A decoded picture is Display P3 and the window is sRGB, so it passes through an exact
// conversion on the GPU (shaders/display_p3_to_srgb.frag).
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import 'picture_web.dart' if (dart.library.io) 'picture_native.dart' as platform;

abstract final class ColourConversion {
  static ui.FragmentProgram? _program;

  /// Off where the engine already delivers sRGB (a browser).
  static bool enabled = true;

  static Future<void> load() async {
    try {
      _program = await ui.FragmentProgram.fromAsset('shaders/display_p3_to_srgb.frag');
    } catch (_) {
      _program = null;
    }
  }

  /// `child` drawn in sRGB.
  static Widget apply(Widget child) {
    final program = _program;
    if (!enabled || program == null || !ui.ImageFilter.isShaderFilterSupported) return child;
    // Its only uniform is the size, which the filter sets.
    return ImageFiltered(imageFilter: ui.ImageFilter.shader(program.fragmentShader()), child: child);
  }
}

/// A decoded picture from the engine (a PNG answer), fitted to its box.
class EnginePicture extends StatelessWidget {
  const EnginePicture(this.image, {super.key, this.fit = BoxFit.fill});
  final ui.Image image;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) => ColourConversion.apply(
      RawImage(image: image, fit: fit, filterQuality: FilterQuality.medium));
}

/// A layer of the native/web presenter, which the platform draws in Display P3, with EDR/extended
/// range where the display supports it; the gestures over it stay the editor's. Comparing blends
/// with the matching `.original` frame inside the same platform view so no view is torn down.
class PresentedLayer extends StatelessWidget {
  const PresentedLayer(this.layer, {super.key});

  final String layer;

  @override
  Widget build(BuildContext context) => platform.buildPresentedLayer(layer);
}
