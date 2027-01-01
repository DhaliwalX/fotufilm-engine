// App-wide preferences kept on this device, and the editor's other remembered things (presets, band
// sets, kept edits, panel widths) under their own keys. Values are JSON; each setting has its
// default here and the stored value wins when there is one.
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AppSettings extends ChangeNotifier {
  AppSettings._(SharedPreferencesWithCache this._prefs)
      : keptBefore = _prefs.keys.any((key) => key.startsWith(prefix));

  /// Settings that are not kept, for tests and for a host without storage.
  AppSettings.memory({this.keptBefore = false}) : _prefs = null;

  /// Whether this device kept anything of Fotufilm's when it opened: someone who has used it
  /// here before.
  final bool keptBefore;

  static Future<AppSettings> load() async {
    try {
      return AppSettings._(await SharedPreferencesWithCache.create(
          cacheOptions: const SharedPreferencesWithCacheOptions()));
    } catch (_) {
      return AppSettings.memory();
    }
  }

  final SharedPreferencesWithCache? _prefs;
  final Map<String, Object?> _memory = {};

  /// Keys given a value by [set], for [isStored] without storage (`_memory` also caches defaults).
  final Set<String> _setKeys = {};
  final List<Future<void>> _pendingWrites = [];

  void _track(Future<void> write) {
    _pendingWrites.add(write);
    write.whenComplete(() => _pendingWrites.remove(write));
  }

  /// Waits for every queued preference write to reach disk (important before `exit(0)`).
  /// Never throws so shutdown paths always complete.
  Future<void> flush() async {
    while (_pendingWrites.isNotEmpty) {
      final batch = [..._pendingWrites];
      for (final write in batch) {
        try {
          await write;
        } catch (_) {}
      }
    }
  }

  static const prefix = 'fotufilm.setting.';

  static const defaults = <String, Object?>{
    'autoFilm': false,
    'startingFilm': null,
    'startingFormat': null,
    'startingHDR': 'off',
    // Vogel wherever the host offers it; a host with one engine runs that one.
    'renderEngine': 'vogel',
    'grainModel': 'clump',
    'halationModel': 'legacy',
    'estimatedHalation': false,
    'couplerReach': 1,
    'couplerRedGreen': null,
    'couplerGreenBlue': null,
    'couplerSelf': 1,
    'receiverBands': null,
    'photoHDR': false,
    'photoHDRTransfer': 'pq',
    'exrDepth': 16,
    'hdrGamut': 'rec2020',
    'videoHDR': false,
    'videoHDRTransfer': 'pq',
    'histogramDocked': true,
    'histogramCollapsed': false,
    'showToneCurve': false,
    // The strip of photos under the picture.
    'photoStrip': true,
    // Which inspector sections were opened or folded by hand (section_folds.dart).
    'inspectorSections': null,
    'videoBitrate': 'automatic',
    'videoProcessing': 'full',
    'videoPlaybackQuality': 'fine',
    'photoQuality': 'accurate',
    'lastPhotoExport': null,
    'lastVideoExport': null,
    'updateChecksAutomatically': true,
    'updatePrereleases': false,
    'updateLastCheck': null,
    'updateSkipped': null,
    'pluginOfferDeclined': null,
  };

  /// A value: the stored one, else the default. One of another type reads as the default.
  T? get<T>(String key) {
    if (!_memory.containsKey(key)) _memory[key] = _stored(key);
    return switch (_memory[key]) {
      final T value => value,
      _ => defaults[key] is T ? defaults[key] as T : null,
    };
  }

  /// What is kept under `key`: JSON text, as [set] writes it. The browser editor before this one
  /// kept the same keys in localStorage as plain JSON, which the web store hands back decoded: a
  /// map, a number, or a string that is not JSON.
  Object? _stored(String key) {
    final stored = _prefs?.get('$prefix$key');
    if (stored is! String) return stored ?? defaults[key];
    try {
      return jsonDecode(stored);
    } on FormatException {
      return stored;
    }
  }

  /// Whether `key` holds a value of its own rather than its default.
  bool isStored(String key) =>
      _prefs?.containsKey('$prefix$key') ?? (_setKeys.contains(key) && _memory[key] != null);

  /// Stored keys starting with `keyPrefix` (without [prefix]).
  Iterable<String> keysWithPrefix(String keyPrefix) {
    final full = '$prefix$keyPrefix';
    final out = <String>{
      for (final MapEntry(:key, :value) in _memory.entries)
        if (key.startsWith(keyPrefix) && value != null) key,
    };
    final prefs = _prefs;
    if (prefs != null) {
      for (final key in prefs.keys) {
        if (!key.startsWith(full)) continue;
        final stripped = key.substring(prefix.length);
        if (!_memory.containsKey(stripped) || _memory[stripped] != null) out.add(stripped);
      }
    }
    return out;
  }

  void set(String key, Object? value) {
    _memory[key] = value;
    _setKeys.add(key);
    final prefs = _prefs;
    if (prefs != null) {
      if (value == null && !defaults.containsKey(key)) {
        _track(prefs.remove('$prefix$key'));
      } else {
        _track(prefs.setString('$prefix$key', jsonEncode(value)));
      }
    }
    notifyListeners();
  }

  /// Every setting back to its default (Settings › Reset All Settings); other kept things stay.
  void resetAll() {
    for (final key in defaults.keys) {
      _memory.remove(key);
      _setKeys.remove(key);
      final prefs = _prefs;
      if (prefs != null) _track(prefs.remove('$prefix$key'));
    }
    notifyListeners();
  }
}
