// The shapes of the library's photos, width over height, learnt from their pictures and kept on
// this device, so the desk lays its prints out before their files are read again.
import 'dart:async';

import 'package:flutter/foundation.dart';

import 'settings.dart';

class PhotoShapes extends ChangeNotifier {
  PhotoShapes(this._settings);
  final AppSettings _settings;
  static const _key = 'library.shapes';

  /// Thousandths, by photoKey.
  late final Map<String, int> _shapes = {
    for (final MapEntry(:key, :value) in (_settings.get<Map>(_key) ?? const {}).entries)
      if (key is String && value is num) key: value.toInt(),
  };
  bool _unkept = false;
  Timer? _keeping;

  double? of(String key) {
    final shape = _shapes[key];
    return shape == null ? null : shape / 1000;
  }

  /// Notes a photo's shape. A picture's size is whole pixels, so one read at another size may
  /// differ a little, which is no news.
  void learn(String key, int width, int height) {
    if (width <= 0 || height <= 0) return;
    final shape = (width * 1000 / height).round(), known = _shapes[key];
    if (known != null && (shape - known).abs() <= known * .012) return;
    _shapes[key] = shape;
    _unkept = true;
    // Kept once no more come, so that they are there next time however the app is left.
    _keeping?.cancel();
    _keeping = Timer(const Duration(seconds: 3), keep);
    notifyListeners();
  }

  void forgetFolder(String id) {
    _shapes.removeWhere((key, _) => key.startsWith('$id/'));
    _unkept = true;
    keep();
  }

  /// Writes what was learnt since the last time.
  void keep() {
    _keeping?.cancel();
    if (!_unkept) return;
    _unkept = false;
    _settings.set(_key, _shapes);
  }
}
