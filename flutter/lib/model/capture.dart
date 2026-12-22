// How a photograph was taken, as the engine reads it from the file (`image.capture`): the camera,
// the lens and the exposure. A file that does not say leaves its field out.
import 'dart:math' as math;

import 'editor.dart';

class CaptureInfo {
  const CaptureInfo(
      {this.make,
      this.model,
      this.lens,
      this.focalLength,
      this.focalLength35,
      this.fNumber,
      this.exposureTime,
      this.iso});

  static CaptureInfo? of(Json? descriptor) {
    final capture = descriptor?['capture'];
    if (capture is! Map) return null;
    double? number(String key) => (capture[key] as num?)?.toDouble();
    return CaptureInfo(
      make: capture['make'] as String?,
      model: capture['model'] as String?,
      lens: capture['lens'] as String?,
      focalLength: number('focalLength'),
      focalLength35: number('focalLength35'),
      fNumber: number('fNumber'),
      exposureTime: number('exposureTime'),
      iso: number('iso'),
    );
  }

  final String? make, model, lens;

  /// In mm; the second is its 35 mm equivalent.
  final double? focalLength, focalLength35;
  final double? fNumber;

  /// In seconds.
  final double? exposureTime;
  final double? iso;

  /// The exposure a value at a time: "ISO 400", "35 mm", "ƒ/2.8", "1/250 s".
  List<String> get exposure => [
        if (iso case final iso?) 'ISO ${iso.round()}',
        if (focalLength case final mm?) '${_short(mm)} mm',
        if (fNumber case final f?) 'ƒ/${_short(f)}',
        if (exposureTime case final t?) shutterLabel(t),
      ];

  /// The camera, its maker said once: "NIKON Z5_2" names itself, "ILCE-7CM2" does not.
  String? get camera {
    final model = this.model, make = this.make;
    if (model == null) return make;
    if (make == null) return model;
    final maker = make.split(RegExp(r'[\s,]')).first;
    return model.toLowerCase().contains(maker.toLowerCase()) ? model : '${_name(maker)} $model';
  }

  /// "SONY" as "Sony"; a short or mixed-case name as it is.
  static String _name(String maker) => maker.length > 3 && maker == maker.toUpperCase()
      ? maker[0] + maker.substring(1).toLowerCase()
      : maker;

  /// Every field in full, for the tooltip.
  String get details => [
        ?camera,
        ?lens,
        if (exposure.isNotEmpty) exposure.join('  ·  '),
        if (focalLength35 case final mm? when mm.round() != focalLength?.round())
          '${_short(mm)} mm in 35 mm format',
      ].join('\n');

  /// One decimal, dropped where it says nothing: 2.8, 8, 5.7.
  static String _short(double value) {
    final tenths = (value * 10).round() / 10;
    return tenths == tenths.roundToDouble() ? '${tenths.round()}' : tenths.toStringAsFixed(1);
  }
}

/// A shutter time as cameras write it: "1/250 s", "0.4 s", "2.5 s".
String shutterLabel(double seconds) {
  if (seconds >= .3) return '${CaptureInfo._short(seconds)} s';
  return '1/${math.max(1, (1 / seconds).round())} s';
}
