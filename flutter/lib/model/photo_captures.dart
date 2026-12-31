// How the library's photos were taken, for its filters: the camera, lens and exposure each file says
// of itself. A library's worth takes a while to read, so it is read when the filters are first
// asked for, a few files at a time, and kept on this device until a file changes.
import 'dart:async';

import 'package:flutter/foundation.dart';

import 'capture.dart';
import 'library_model.dart';
import 'photo_info.dart';
import 'settings.dart';

/// What a photo can be chosen by.
enum CaptureFacet {
  camera('Camera'),
  lens('Lens'),
  iso('ISO'),
  focalLength('Focal Length'),
  aperture('Aperture'),
  shutter('Shutter Speed');

  const CaptureFacet(this.label);
  final String label;

  /// Its ranges, lowest first; none for a camera or lens, which go by their names.
  List<String> get ranges => switch (this) {
        camera || lens => const [],
        iso => const ['ISO 100 or lower', 'ISO 101–400', 'ISO 401–1600', 'ISO 1601–6400', 'Over ISO 6400'],
        focalLength => const ['Under 24 mm', '24–35 mm', '36–70 mm', '71–135 mm', 'Over 135 mm'],
        aperture => const ['Wider than ƒ/2', 'ƒ/2–ƒ/2.8', 'ƒ/3–ƒ/5.6', 'ƒ/6–ƒ/11', 'Narrower than ƒ/11'],
        shutter => const ['1 s or longer', '1/2–1/30 s', '1/40–1/250 s', '1/320–1/1000 s', 'Faster than 1/1000 s'],
      };
}

/// What a photo reads where its file does not say.
const notRecorded = 'Not Recorded';

/// The value of each facet a photo is chosen by: a name, one of the facet's ranges, or
/// [notRecorded].
typedef CaptureValues = List<String>;

CaptureValues captureValues(CaptureInfo? capture) {
  String among(CaptureFacet facet, double? value, List<double> ends) {
    if (value == null || !(value > 0)) return notRecorded;
    final i = ends.indexWhere((end) => value < end);
    return facet.ranges[i < 0 ? ends.length : i];
  }

  String named(String? name) => name == null || name.trim().isEmpty ? notRecorded : name.trim();
  return [
    named(capture?.camera),
    named(capture?.lens),
    among(CaptureFacet.iso, capture?.iso, const [100.5, 400.5, 1600.5, 6400.5]),
    among(CaptureFacet.focalLength, capture?.focalLength35 ?? capture?.focalLength,
        const [23.5, 35.5, 70.5, 135.5]),
    // Between the steps a camera sets: ƒ/2.8 before ƒ/3.2, and 1/250 s before 1/320.
    among(CaptureFacet.aperture, capture?.fNumber, const [1.95, 2.95, 5.95, 11.5]),
    switch (capture?.exposureTime) {
      final t? when t > 0 => CaptureFacet.shutter.ranges[
          [.95, 1 / 35, 1 / 280, 1 / 1100].indexWhere((end) => t >= end) % 5],
      _ => notRecorded,
    },
  ];
}

/// The values chosen of each facet: a photo is shown with any of a facet's, in every facet some
/// are chosen of.
typedef CaptureChoice = Map<CaptureFacet, Set<String>>;

class PhotoCaptures extends ChangeNotifier {
  PhotoCaptures(this._settings, this._read);
  final AppSettings _settings;

  /// What a photo's file says of itself; null where it could not be read.
  final Future<PhotoInfo?> Function(LibraryPhoto photo) _read;
  static const _key = 'library.captures', _together = 4;

  /// By photoKey: the size and date of the file that was read, and what it said.
  late final Map<String, (int, int, CaptureValues)> _known = _kept();

  /// The photos asked for, and those whose files could not be read, which are tried again the next
  /// time the app is open.
  final _asked = <(String, int, int)>{}, _failed = <(String, int, int)>{};
  var _waiting = <LibraryPhoto>[];
  int _reading = 0;
  bool _unkept = false, _gone = false;
  Timer? _telling;

  static (String, int, int) _file(LibraryPhoto photo) => (photo.key, photo.size, photo.modified);

  /// Null until the photo's file was read. A movie does not say.
  CaptureValues? of(LibraryPhoto photo) {
    if (photo.kind == 'video') return _unsaid;
    if (_known[photo.key] case (final size, final modified, final values)
        when size == photo.size && modified == photo.modified) {
      return values;
    }
    return _failed.contains(_file(photo)) ? _unsaid : null;
  }

  static final _unsaid = captureValues(null);

  /// Whether a photo is one of those chosen; one not read yet is not.
  bool chosen(LibraryPhoto photo, CaptureChoice choice) {
    final values = of(photo);
    return values != null &&
        choice.entries.every((e) => e.value.isEmpty || e.value.contains(values[e.key.index]));
  }

  /// Reads the photos not read yet.
  void want(Iterable<LibraryPhoto> photos) {
    final more = [
      for (final photo in photos)
        if (of(photo) == null && _asked.add(_file(photo))) photo,
    ];
    if (more.isEmpty) return;
    // They are taken from the end.
    _waiting = [...more.reversed, ..._waiting];
    while (_reading < _together && _waiting.isNotEmpty) {
      _reading++;
      _work();
    }
  }

  Future<void> _work() async {
    while (_waiting.isNotEmpty && !_gone) {
      final photo = _waiting.removeLast();
      final info = await _read(photo);
      if (_gone) return;
      if (info == null) {
        _failed.add(_file(photo));
      } else {
        _known[photo.key] = (photo.size, photo.modified, captureValues(info.capture));
        _unkept = true;
      }
      _telling ??= Timer(const Duration(milliseconds: 250), _tell);
    }
    if (--_reading == 0) {
      keep();
      _tell();
    }
  }

  void _tell() {
    _telling?.cancel();
    _telling = null;
    if (!_gone) notifyListeners();
  }

  /// How many of a facet's values `photos` have: the names by how many there are, the ranges in
  /// their order, then those that do not say. Chosen ones none of them has are among them.
  List<(String, int)> counts(CaptureFacet facet, Iterable<LibraryPhoto> photos,
      [Set<String> chosen = const {}]) {
    final counts = {for (final value in chosen) value: 0};
    for (final photo in photos) {
      final value = of(photo)?[facet.index];
      if (value != null) counts[value] = (counts[value] ?? 0) + 1;
    }
    final ranges = facet.ranges;
    int place(String value) =>
        value == notRecorded ? ranges.length + 1 : (ranges.isEmpty ? 0 : ranges.indexOf(value));
    return [for (final e in counts.entries) (e.key, e.value)]
      ..sort((a, b) {
        final by = place(a.$1).compareTo(place(b.$1));
        if (by != 0) return by;
        return a.$2 != b.$2 ? b.$2.compareTo(a.$2) : naturalKey(a.$1).compareTo(naturalKey(b.$1));
      });
  }

  void forgetFolder(String id) {
    _known.removeWhere((key, _) => key.startsWith('$id/'));
    _asked.removeWhere((file) => file.$1.startsWith('$id/'));
    _waiting.removeWhere((photo) => photo.folderId == id);
    _unkept = true;
    keep();
  }

  // Each value once, and by each photo where among them its own stand.
  Map<String, (int, int, CaptureValues)> _kept() {
    final kept = _settings.get<Map>(_key);
    try {
      final values = (kept?['values'] as List? ?? const []).cast<String>();
      return {
        for (final MapEntry(:key, :value) in (kept?['photos'] as Map? ?? const {}).entries)
          key as String: (
            (value as List)[0] as int,
            value[1] as int,
            [for (final i in value.skip(2)) values[i as int]],
          ),
      };
    } catch (_) {
      return {};
    }
  }

  /// Writes what was read since the last time.
  void keep() {
    if (!_unkept) return;
    _unkept = false;
    final values = <String, int>{};
    final photos = {
      for (final MapEntry(:key, value: (size, modified, own)) in _known.entries)
        key: [
          size, modified, //
          for (final value in own) values.putIfAbsent(value, () => values.length),
        ],
    };
    _settings.set(_key, {'values': values.keys.toList(), 'photos': photos});
  }

  @override
  void dispose() {
    _gone = true;
    _telling?.cancel();
    super.dispose();
  }
}
