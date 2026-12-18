// The native image layer: the platform's presenter, lent to the engine so a develop is written
// straight into memory the compositor draws (fotufilm_engine_set_presenter on macOS, or WebGPU
// OffscreenCanvas / canvas swapchains on Web). Nothing is encoded and only frame ids cross to
// Dart. Each layer is drawn in Display P3 and with EDR/extended tone mapping where the display
// supports it.
import 'package:flutter/services.dart';

import 'presenter_web.dart' if (dart.library.io) 'presenter_io.dart' as platform;

/// Platform implementation backing [NativePresenter] on macOS (`MethodChannel`) or Web
/// (`globalThis.fotufilmEngine` WebGPU presenter).
abstract interface class PresenterBackend {
  Set<String> get layers;
  double get displayHeadroom;
  double get displayHeadroomStops;
  bool get displayHeadroomExact;
  void Function()? get onHeadroomChange;
  set onHeadroomChange(void Function()? cb);

  Future<bool> show(int frame, {int original = 0});
  Future<bool> stage(int frame, {int original = 0});
  Future<void> commitStaged({
    required String layer,
    required int frame,
    required double width,
    required double height,
    required double m11,
    required double m12,
    required double m21,
    required double m22,
  });
  Future<void> setComparing(bool comparing, {Duration duration = Duration.zero});
  Future<void> clear(String layer);
}

class NativePresenter {
  NativePresenter._(this._backend);

  final PresenterBackend _backend;

  /// The platform view that draws a layer.
  static const viewType = 'fotufilm/photo-layer';

  /// `preview`, `preview.original`, `detail` and `detail.original`.
  Set<String> get layers => _backend.layers;

  /// Live display headroom ratio reported by the presenter (1.0 on SDR displays).
  double get displayHeadroom => _backend.displayHeadroom;

  /// Live display headroom in stops above SDR white (`log2(displayHeadroom)`).
  double get displayHeadroomStops => _backend.displayHeadroomStops;

  /// Whether [displayHeadroom] is an exact numeric display ratio (macOS/Android) rather than
  /// a browser capability flag (`dynamic-range: high` + WebGPU extended tone mapping).
  bool get displayHeadroomExact => _backend.displayHeadroomExact;

  /// Hears the screen's headroom change, so the shown photograph develops for it again.
  void Function()? get onHeadroomChange => _backend.onHeadroomChange;
  set onHeadroomChange(void Function()? cb) => _backend.onHeadroomChange = cb;

  /// Lends the native platform's presenter to the engine; null where the host has none.
  static Future<NativePresenter?> attach(int engineAddress) async {
    final backend = await platform.attachPlatform(engineAddress);
    return backend != null ? NativePresenter._(backend) : null;
  }

  /// Attaches the browser's WebGPU HDR/EDR presenter when running on Web; null on native hosts.
  static Future<NativePresenter?> attachWeb() async {
    final backend = await platform.attachWebPlatform();
    return backend != null ? NativePresenter._(backend) : null;
  }

  /// Puts a presented frame (and optionally its matching original) on its layer once its geometry
  /// is known; false if it is gone. Passing [original] updates both atomically before redrawing so
  /// comparing never flashes a stale frame.
  Future<bool> show(int frame, {int original = 0}) =>
      _backend.show(frame, original: original);

  /// Stages a presented frame without drawing into its swapchain yet so [commitStaged] can
  /// swap the drawable in lockstep with Flutter's layout (zero rotation/flip settle flash).
  /// Falls back to [show] on presenters that do not support staged commits.
  Future<bool> stage(int frame, {int original = 0}) =>
      _backend.stage(frame, original: original);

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
  }) =>
      _backend.commitStaged(
        layer: layer,
        frame: frame,
        width: width,
        height: height,
        m11: m11,
        m12: m12,
        m21: m21,
        m22: m22,
      );

  /// Smoothly transitions presented layers between developed (`comparing == false`) and original
  /// (`comparing == true`) over [duration] on the platform compositor without recreating views.
  Future<void> setComparing(bool comparing, {Duration duration = Duration.zero}) =>
      _backend.setComparing(comparing, duration: duration);

  Future<void> clear(String layer) => _backend.clear(layer);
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
