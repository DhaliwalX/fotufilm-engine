// Native platform presenter implementation: macOS's Metal layers, and Android's hardware buffers
// drawn by the window (EnginePresenter in each).
import 'dart:io' show Platform;

import 'package:flutter/services.dart';

import 'presenter.dart';

class NativePlatformPresenter implements PresenterBackend {
  NativePlatformPresenter(this.layers);

  static const _channel = MethodChannel('fotufilm/presenter');

  @override
  final Set<String> layers;

  @override
  double get displayHeadroom => 1.0;

  @override
  double get displayHeadroomStops => 0.0;

  @override
  bool get displayHeadroomExact => true;

  @override
  void Function()? onHeadroomChange;

  static Future<PresenterBackend?> attach(int engineAddress) async {
    try {
      // Android's layers are views in the window, which Flutter places from Android 14 with
      // Vulkan; elsewhere the photograph is a picture of Flutter's own.
      if (Platform.isAndroid && !await HybridAndroidViewController.checkIfSupported()) return null;
      final answer = await _channel.invokeMapMethod<String, Object?>(
          'attach', {'engine': engineAddress});
      if (answer == null) return null;
      final backend = NativePlatformPresenter({...(answer['layers'] as List).cast<String>()});
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'headroomChanged') backend.onHeadroomChange?.call();
      });
      return backend;
    } on MissingPluginException {
      return null;
    }
  }

  static Future<PresenterBackend?> attachWeb() async => null;

  @override
  Future<bool> show(int frame, {int original = 0}) async =>
      await _channel.invokeMethod<Object?>('show', {
        'frame': frame,
        if (original != 0) 'original': original,
      }) !=
      null;

  @override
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

  @override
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

  @override
  Future<void> clear(String layer) => _channel.invokeMethod('clear', {'layer': layer});
}

Future<PresenterBackend?> attachPlatform(int engineAddress) =>
    NativePlatformPresenter.attach(engineAddress);

Future<PresenterBackend?> attachWebPlatform() => NativePlatformPresenter.attachWeb();
