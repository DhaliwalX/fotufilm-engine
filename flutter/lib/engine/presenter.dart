// The native image layer: the platform's presenter, lent to the engine so a develop is written
// straight into memory the compositor draws (fotufilm_engine_set_presenter). Nothing is encoded
// and only frame ids cross to Dart. The platform answers this channel:
//
//   attach {engine: address} → {layers: [name]}
//   show {frame, original?} → {width, height}   places a presented frame (and its original)
//   compare {comparing, durationMs}             smoothly blends each layer with its original
//   clear {layer}
//   headroomChanged (from the platform)   the screen can show more or less light above white
//
// and draws each layer in a platform view, "fotufilm/photo-layer" {layer}, in the engine's
// Display P3 and with EDR where the screen has it. macOS lends IOSurface-backed pixel buffers
// (macos/Runner/EnginePresenter.swift, PhotoLayer.swift).
import 'package:flutter/services.dart';

class NativePresenter {
  NativePresenter._(this.layers);

  static const _channel = MethodChannel('fotufilm/presenter');

  /// The platform view that draws a layer.
  static const viewType = 'fotufilm/photo-layer';

  /// `preview`, `preview.original`, `detail` and `detail.original`.
  final Set<String> layers;

  /// Hears the screen's headroom change, so the shown photograph develops for it again.
  void Function()? onHeadroomChange;

  /// Lends the platform's presenter to the engine; null where the host has none.
  static Future<NativePresenter?> attach(int engineAddress) async {
    try {
      final answer = await _channel.invokeMapMethod<String, Object?>(
          'attach', {'engine': engineAddress});
      if (answer == null) return null;
      final presenter = NativePresenter._({...(answer['layers'] as List).cast<String>()});
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'headroomChanged') presenter.onHeadroomChange?.call();
      });
      return presenter;
    } on MissingPluginException {
      return null;
    }
  }

  /// Puts a presented frame (and optionally its matching original) on its layer once its geometry
  /// is known; false if it is gone. Passing [original] updates both atomically before redrawing so
  /// comparing never flashes a stale frame.
  Future<bool> show(int frame, {int original = 0}) async =>
      await _channel.invokeMethod<Object?>('show', {
        'frame': frame,
        if (original != 0) 'original': original,
      }) !=
      null;

  /// Stages a presented frame without drawing into its `CAMetalLayer` yet so [commitStaged] can
  /// swap the drawable inside Flutter's exact `CATransaction` (zero rotation/flip settle flash).
  /// Falls back to [show] on presenters that do not support staged commits.
  Future<bool> stage(int frame, {int original = 0}) async {
    try {
      return await _channel.invokeMethod<Object?>('stage', {
            'frame': frame,
            if (original != 0) 'original': original,
          }) !=
          null;
    } on MissingPluginException {
      return show(frame, original: original);
    }
  }

  /// Arms a staged frame with the exact Flutter `(width, height, m11..m22)` being committed for
  /// this frame so the platform compositor swaps pixels and transform on the same vsync.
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
    try {
      await _channel.invokeMethod<void>('commitStaged', {
        'layer': layer,
        'frame': frame,
        'width': width,
        'height': height,
        'm11': m11,
        'm12': m12,
        'm21': m21,
        'm22': m22,
      });
    } on MissingPluginException {
      // Non-staging presenter already showed the frame.
    }
  }

  /// Smoothly transitions presented layers between developed (`comparing == false`) and original
  /// (`comparing == true`) over [duration] on the platform compositor without recreating views.
  Future<void> setComparing(bool comparing, {Duration duration = Duration.zero}) async {
    try {
      await _channel.invokeMethod<void>('compare', {
        'comparing': comparing,
        'durationMs': duration.inMilliseconds,
      });
    } on MissingPluginException {
      // Hosts without a presenter transition in Dart instead.
    }
  }

  Future<void> clear(String layer) => _channel.invokeMethod('clear', {'layer': layer});
}

/// Live platform HDR display headroom bridge (`fotufilm/display`) for hosts without a macOS
/// native Metal presenter (such as Android 14+ `Display.getHdrSdrRatio()`).
class DisplayHeadroomMonitor {
  static const _channel = MethodChannel('fotufilm/display');

  static Future<double> attach(void Function(double headroom) onChanged) async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'headroomChanged' && call.arguments is num) {
        onChanged((call.arguments as num).toDouble().clamp(1.0, 64.0));
      }
    });
    try {
      final raw = await _channel.invokeMethod<num>('headroom');
      return (raw?.toDouble() ?? 1.0).clamp(1.0, 64.0);
    } on MissingPluginException {
      return 1.0;
    } catch (_) {
      return 1.0;
    }
  }
}
