// The film camera's lens on a scanned negative (`WebNativeEdit.Negative.FilmLens`), kept in its
// reading: off until someone turns it on, and nothing in the scan's file says which lens it was.
import 'catalogue.dart';
import 'lens.dart';

const Json defaultFilmLens = {
  'enabled': false,
  'amount': 1,
  'profileID': null,
  'focalLength': null,
  'aperture': null,
  'distortion': 0,
  'vignetting': 0,
  'redCyan': 0,
  'blueYellow': 0,
};

/// The sliders, as the scanning lens has them.
const filmLensSliders = lensFields;

Json filmLensOf(Json? negative) =>
    {...defaultFilmLens, ...((negative?['filmLens'] as Map?) ?? const {})};

/// Whether anything but its switch is set, so Reset has work to do.
bool hasFilmLensAdjustments(Json lens) =>
    defaultFilmLens.entries.any((e) => e.key != 'enabled' && (lens[e.key] ?? e.value) != e.value);

/// Whether a profile was measured to the corners of a 35 mm frame: one measured on a smaller
/// sensor says nothing of them, and its radii are a smaller picture's.
bool coversFilmFrame(Json profile) => ((profile['cropFactor'] as num?) ?? 1) <= 1.05;

List<Map> _calibrations(Json profile) =>
    ((profile['calibrations'] as List?) ?? const []).cast<Map>();

List<double> _focals(Json profile) => [
      for (final c in _calibrations(profile))
        if (c['focalLength'] is num) (c['focalLength'] as num).toDouble(),
    ]..sort();

/// The shortest and longest focal lengths a profile was measured at.
(double, double)? focalRange(Json profile) {
  final focals = _focals(profile);
  return focals.isEmpty ? null : (focals.first, focals.last);
}

/// The focal length a profile is read at until one is set (`LensProfile.correction`).
double middleFocal(Json profile) {
  final focals = _focals(profile);
  return focals[focals.length ~/ 2];
}

/// The apertures a profile's vignetting was measured at, widest first.
List<double> aperturesOf(Json profile) => {
      for (final c in _calibrations(profile))
        if (c['aperture'] is num) (c['aperture'] as num).toDouble(),
    }.toList()
      ..sort();

String apertureText(double f) => f == f.roundToDouble() ? f.toStringAsFixed(0) : f.toStringAsFixed(1);
