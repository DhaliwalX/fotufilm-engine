// A scanned negative opened as a document (web/src/negative-document.js): its edit is any
// photograph's with `negative` set, read as the edit's film and printed through the edit's own
// print by the host (Sources/FotufilmHost/HostService+NegativeScan.swift). With no film (Normal)
// the scan reads as a plain positive. These are the rules, without state.
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kDebugMode;

import 'catalogue.dart';

/// How the scan is read (`WebNativeEdit.Negative`): the clear film it is measured against (null
/// to estimate it), the light frame that evens its light, what its roll measured, how far the
/// crosstalk between the scan's channels and the film's dyes is undone, and the light it was
/// scanned under ("white" for a white LED panel, "screen", "halogen", or "rgb" for red, green and
/// blue LED exposures merged into one scan). `reading` is the reading its scan opens with (the
/// descriptor's `negative.reading`): from the second on the film is read through the scan's light
/// and camera, and the edit may also keep what took the scan
/// (`camera`: "generic" or "scanner", absent for the camera its file names), the scan's stray
/// light (`flare`, a share of the frame's light, absent to measure it), what the frame is
/// balanced on (`balance`: "frame", "roll" or "none", absent for its roll once one is measured
/// and the frame until then, `balanceOf`) and a neutral picked on it (`neutral`, scan RGB like
/// `border`).
///
/// Every new negative starts with Colour Separation (`crosstalk`) at 0, whatever took the scan;
/// the scan's colours are separated only as far as someone raises it. `separates` (a camera
/// whose channels are measured) no longer changes where it starts.
/// Default Color Noise reduction (`0..1`) for newly imported scanned negatives.
const defaultChromaDenoise = 0.5;

/// Default balance strength (`0..1`) for newly imported scanned negatives (preserves natural
/// scene lighting while neutralizing scanner/mask cast).
const defaultBalanceStrength = 0.68;

Json newNegative(
        [String scanLight = 'white', int reading = 1, bool separates = false, bool vogel = false]) =>
    {
      'border': null,
      'lightFrame': null,
      'roll': null,
      'crosstalk': 0,
      'scanLight': scanLight,
      if (reading >= 2) 'reading': reading,
      if (reading >= 2 && vogel) 'balanceStrength': defaultBalanceStrength,
      if (reading >= 2) 'chromaDenoise': defaultChromaDenoise,
    };

/// Whether a scan's descriptor names a camera whose colour channels are measured
/// (`negative.camera`), which a reading takes over the generic one.
bool measuredCamera(Json? scan) {
  final id = (scan?['camera'] as Map?)?['id'];
  return id is String && id != 'generic' && id != 'scanner';
}

/// Whether a negative is read through its scan's light and camera and balanced as it says, or
/// with the first reading, which an edit saved with it keeps (`readsModel`).
bool readsModel(Json? negative) => ((negative?['reading'] as num?) ?? 1) >= 2;

/// What Scan Setup says of a negative: what took the scan, the light behind the film, the
/// light frame that evens it out, and how untagged scans are decoded.
const scanSetupKeys = ['camera', 'scanLight', 'lightFrame', 'scanEncoding'];

/// `negative` with `from`'s Scan Setup, or null where it has it already or is read with another
/// reading than `from`, whose lights differ.
Json? withScanSetup(Json negative, Json from) {
  if (readsModel(negative) != readsModel(from)) return null;
  if (scanSetupKeys.every((k) => negative[k] == from[k])) return null;
  final encodingChanged = negative['scanEncoding'] != from['scanEncoding'];
  final out = <String, dynamic>{
    ...negative,
    for (final k in scanSetupKeys)
      if (k != 'scanEncoding' || from[k] != null) k: from[k],
    if (encodingChanged) ...const {'border': null, 'neutral': null, 'shadowNeutral': null},
  };
  if (from['scanEncoding'] == null) out.remove('scanEncoding');
  return out;
}

/// How untagged integer scans are decoded: `'linear'`, `'srgb'`, or `null` (Auto).
String? scanEncodingOf(Json? negative) {
  final raw = negative?['scanEncoding'];
  return (raw == 'linear' || raw == 'srgb') ? raw as String : null;
}

/// What a frame is balanced on (`ApproximateNegativeScan.BalanceMode`): as its edit says, else
/// its roll once one is measured with the average its frames come to, else its own tones
/// (`WebNativeEdit.Negative.balanceMode`).
String balanceOf(Json? negative) =>
    negative?['balance'] as String? ??
    ((negative?['roll'] as Map?)?['average'] != null ? 'roll' : 'frame');

/// What `border` represents: `'filmBase'` (clear unexposed film, default) or `'backlight'`.
String borderAnchorOf(Json? negative) => negative?['borderAnchor'] as String? ?? 'filmBase';

/// Whether quad-based HDR clamping is enabled for the outer frame (holder, bevel, rebate, edge
/// lettering) of a scanned negative. Defaults to `false` (off).
bool clampOuterFrameHDROf(Json? negative) => negative?['clampOuterFrameHDR'] == true;

/// Auto-timing metering mode: `'standard'` (default), `'highlights'`, `'night'`, or `'fixed'`.
String timingOf(Json? negative) => negative?['timing'] as String? ?? 'standard';

/// Linked luminance density window (`Dmin` / `Dmax`) bounds in net optical density (`D`) above
/// clear film base. Mirrors `ApproximateNegativeScan.DensityWindow`. Negative `Dmin` lifts clear
/// film shadows above print black (matching positive auto-exposure lift on thin scans).
const dMinMin = -1.25;
const dMinMax = 2.5;
const dMaxMin = 0.05;
const dMaxMax = 3.5;
const densityWindowMinSpan = 0.15;
const dGammaMin = 0.4;
const dGammaMax = 2.5;
const dGammaDefault = 1.0;

/// User-selected minimum linked luminance net density (`-1.25…2.5 D`), or `null` when auto.
double? dMinOf(Json? negative) {
  final raw = negative?['dMin'];
  if (raw is! num || !raw.isFinite) return null;
  return raw.toDouble().clamp(dMinMin, dMinMax);
}

/// User-selected maximum linked luminance net density (`0.05…3.5 D`), or `null` when auto.
double? dMaxOf(Json? negative) {
  final raw = negative?['dMax'];
  if (raw is! num || !raw.isFinite) return null;
  return raw.toDouble().clamp(dMaxMin, dMaxMax);
}

/// User-selected linked luminance midtone gamma (`0.4…2.5`, default `1.0`). Values `> 1.0` lift
/// midtones brighter; values `< 1.0` deepen midtones darker while holding `Dmin` and `Dmax` fixed.
double dGammaOf(Json? negative) {
  final raw = negative?['dGamma'];
  if (raw is! num || !raw.isFinite) return dGammaDefault;
  return raw.toDouble().clamp(dGammaMin, dGammaMax);
}

/// JSON keys for the Lightroom-style tone curve channels inside `edit['negative']`.
const curveChannelKeys = <String, String>{
  'rgb': 'dCurve',
  'r': 'dRedCurve',
  'g': 'dGreenCurve',
  'b': 'dBlueCurve',
};

const maxCurvePoints = 16;
const minCurvePointSeparation = 0.015;
const linearCurvePoints = <List<double>>[
  [0.0, 0.0],
  [1.0, 1.0],
];

/// Returns true when `points` is absent or describes the linear identity `(0,0) -> (1,1)`.
bool isIdentityCurve(List<List<double>>? points) {
  if (points == null || points.length < 2) return true;
  final first = points.first, last = points.last;
  if (first[0].abs() > 1e-4 ||
      first[1].abs() > 1e-4 ||
      (last[0] - 1.0).abs() > 1e-4 ||
      (last[1] - 1.0).abs() > 1e-4) {
    return false;
  }
  return points.every((p) => (p[1] - p[0]).abs() < 1e-4);
}

/// Sanitizes, sorts, clamps to `[0, 1]`, and deduplicates tone curve control points.
List<List<double>> sanitizeCurvePoints(List<List<double>> raw) {
  final clamped = <List<double>>[];
  for (final p in raw) {
    if (p.length < 2 || !p[0].isFinite || !p[1].isFinite) continue;
    clamped.add([p[0].clamp(0.0, 1.0), p[1].clamp(0.0, 1.0)]);
  }
  clamped.sort((a, b) => a[0].compareTo(b[0]));
  if (clamped.length < 2) return [for (final p in linearCurvePoints) [...p]];
  final out = <List<double>>[];
  for (final p in clamped) {
    if (out.isNotEmpty && p[0] - out.last[0] < minCurvePointSeparation) {
      out[out.length - 1] = [out.last[0], p[1]];
    } else {
      out.add(p);
    }
    if (out.length >= maxCurvePoints) break;
  }
  if (out.length < 2 || out.last[0] - out.first[0] < minCurvePointSeparation) {
    return [for (final p in linearCurvePoints) [...p]];
  }
  return out;
}

/// Validated non-identity control points for `channel` (`'rgb'`, `'r'`, `'g'`, `'b'`), or `null`.
List<List<double>>? curvePointsOf(Json? negative, [String channel = 'rgb']) {
  final key = curveChannelKeys[channel];
  if (key == null) return null;
  final raw = negative?[key];
  if (raw is! List || raw.length < 2 || raw.length > maxCurvePoints) return null;
  final parsed = <List<double>>[];
  for (final item in raw) {
    if (item is! List || item.length != 2) return null;
    final x = item[0], y = item[1];
    if (x is! num || y is! num || !x.isFinite || !y.isFinite) return null;
    parsed.add([x.toDouble().clamp(0.0, 1.0), y.toDouble().clamp(0.0, 1.0)]);
  }
  final sanitized = sanitizeCurvePoints(parsed);
  return isIdentityCurve(sanitized) ? null : sanitized;
}

/// Whether any tone curve channel (`rgb`, `r`, `g`, `b`) has a non-identity edit.
bool hasDensityCurve(Json? negative) =>
    curveChannelKeys.keys.any((ch) => curvePointsOf(negative, ch) != null);

/// Computes Fritsch–Carlson monotone cubic Hermite tangents matching
/// `ApproximateNegativeScan.DensityWindow.ToneCurve` in Swift Core.
List<double> toneCurveSlopes(List<List<double>> pts) {
  final n = pts.length;
  if (n < 2) return const [1.0];
  final h = List<double>.filled(n - 1, 0.0);
  final delta = List<double>.filled(n - 1, 0.0);
  for (var i = 0; i < n - 1; i++) {
    h[i] = math.max(pts[i + 1][0] - pts[i][0], 1e-6);
    delta[i] = (pts[i + 1][1] - pts[i][1]) / h[i];
  }
  if (n == 2) return [delta[0], delta[0]];
  final m = List<double>.filled(n, 0.0);
  var d0 = ((2 * h[0] + h[1]) * delta[0] - h[0] * delta[1]) / (h[0] + h[1]);
  if (d0 * delta[0] <= 0) {
    d0 = 0;
  } else if (d0.abs() > (3 * delta[0]).abs()) {
    d0 = 3 * delta[0];
  }
  m[0] = d0;
  var dn = ((2 * h[n - 2] + h[n - 3]) * delta[n - 2] - h[n - 2] * delta[n - 3]) /
      (h[n - 2] + h[n - 3]);
  if (dn * delta[n - 2] <= 0) {
    dn = 0;
  } else if (dn.abs() > (3 * delta[n - 2]).abs()) {
    dn = 3 * delta[n - 2];
  }
  m[n - 1] = dn;
  for (var i = 1; i < n - 1; i++) {
    if (delta[i - 1] * delta[i] <= 0) {
      m[i] = 0;
    } else {
      final w1 = 2 * h[i] + h[i - 1];
      final w2 = h[i] + 2 * h[i - 1];
      m[i] = (w1 + w2) / (w1 / delta[i - 1] + w2 / delta[i]);
    }
  }
  for (var i = 0; i < n - 1; i++) {
    if (delta[i].abs() < 1e-6) {
      m[i] = 0;
      m[i + 1] = 0;
    } else {
      final a = m[i] / delta[i];
      final b = m[i + 1] / delta[i];
      final r2 = a * a + b * b;
      if (r2 > 9) {
        final tau = 3.0 / math.sqrt(r2);
        m[i] = tau * a * delta[i];
        m[i + 1] = tau * b * delta[i];
      }
    }
  }
  return m;
}

/// Evaluates a Fritsch–Carlson monotone cubic tone curve on `[0, 1] -> [0, 1]`.
double evaluateToneCurve(List<List<double>> pts, List<double> slopes, double u) {
  if (pts.length < 2) return u.clamp(0.0, 1.0);
  final n = pts.length;
  if (u <= pts.first[0]) return pts.first[1].clamp(0.0, 1.0);
  if (u >= pts.last[0]) return pts.last[1].clamp(0.0, 1.0);
  var seg = 0;
  while (seg + 1 < n - 1 && u > pts[seg + 1][0]) {
    seg++;
  }
  final p0 = pts[seg], p1 = pts[seg + 1];
  final hi = math.max(p1[0] - p0[0], 1e-6);
  final t = (u - p0[0]) / hi;
  final t2 = t * t;
  final t3 = t2 * t;
  final y = p0[1] * (2 * t3 - 3 * t2 + 1) +
      slopes[seg] * hi * (t3 - 2 * t2 + t) +
      p1[1] * (-2 * t3 + 3 * t2) +
      slopes[seg + 1] * hi * (t3 - t2);
  return y.clamp(0.0, 1.0);
}

/// Whether the user has set an explicit `Dmin`, `Dmax`, non-unit `Gamma`, or tone curve.
bool hasDensityWindow(Json? negative) =>
    dMinOf(negative) != null ||
    dMaxOf(negative) != null ||
    (dGammaOf(negative) - dGammaDefault).abs() > 1e-4 ||
    hasDensityCurve(negative);

/// Balance strength in `0..1` (default `1`).
double balanceStrengthOf(Json? negative) =>
    ((negative?['balanceStrength'] as num?)?.toDouble() ?? 1.0).clamp(0.0, 1.0);

/// Manual red density slope multiplier relative to green (`0.7..1.3`, default `1`).
double redSlopeOf(Json? negative) =>
    ((negative?['redSlope'] as num?)?.toDouble() ?? 1.0).clamp(0.7, 1.3);

/// Manual blue density slope multiplier relative to green (`0.7..1.3`, default `1`).
double blueSlopeOf(Json? negative) =>
    ((negative?['blueSlope'] as num?)?.toDouble() ?? 1.0).clamp(0.7, 1.3);

/// Density-space opponent-chroma noise reduction (`0..1`, default `0`).
double chromaDenoiseOf(Json? negative) =>
    ((negative?['chromaDenoise'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 1.0);

/// Density-space edge-preserving luminance grain smoothing (`0..1`, default `0`).
double lumaDenoiseOf(Json? negative) =>
    ((negative?['lumaDenoise'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 1.0);

/// Noise detail preservation (`0..1`, default `0.5`). Higher values tighten edge protection.
double denoiseDetailOf(Json? negative) =>
    ((negative?['denoiseDetail'] as num?)?.toDouble() ?? 0.5).clamp(0.0, 1.0);

/// Noise spatial scale (`0..1`, default `0.5`). Scales physical octave reach from fine to coarse.
double denoiseSizeOf(Json? negative) =>
    ((negative?['denoiseSize'] as num?)?.toDouble() ?? 0.5).clamp(0.0, 1.0);

/// Built-in stock-agnostic generic negative ids.
const genericColorNegativeId = 'generic-c41';
const genericBwNegativeId = 'generic-bw';

bool isGenericNegativeId(String? id) =>
    id == genericColorNegativeId || id == genericBwNegativeId;

/// An edit saved with an earlier reading moved to `reading`, with the Colour Separation it had
/// (`newNegative`), and a frame that was balanced on its roll still on it.
Json updatedReading(Json negative, int reading, {bool separates = false}) => {
      ...negative,
      'reading': reading,
      // Unset reads as none on the first reading and as all the way on the current one.
      'crosstalk': negative['crosstalk'] ?? 0,
      if (negative['roll'] != null) 'balance': 'roll',
    };

/// The inspector panels a negative read as a film offers (`NEGATIVE_PANELS`).
const negativePanelIds = ['film', 'light', 'print', 'roll', 'crop'];

bool isNegative(Json? edit) => edit?['negative'] != null;

/// Whether an edit is a scanned negative read as a film, printed from its densities.
bool printsNegative(Json? edit) => isNegative(edit) && edit!['stock'] != null;

/// Whether an edit offers the panel `id`: a printed negative offers its reading, light, print,
/// roll and framing; any other photograph offers every panel but the roll.
bool offersPanel(Json? edit, String id) {
  if (id == 'roll') return isNegative(edit);
  if (id == 'frameDebug') return kDebugMode && isNegative(edit);
  return !printsNegative(edit) || negativePanelIds.contains(id);
}

/// The inspector's tabs for an edit, from the editor's (`documentPanels`). A negative's reading
/// comes first, before the light that acts on its print, and it adds the Roll; one read as a film
/// keeps only what it offers. Ids, in order.
List<String> documentPanelIds(Json? edit, List<String> tabs) {
  final ordered = isNegative(edit)
      ? [...tabs.where((id) => id == 'film'), ...tabs.where((id) => id != 'film'), 'roll']
      : tabs;
  return [
    for (final id in ordered)
      if (offersPanel(edit, id)) id,
  ];
}

/// Whether a film has a negative to read a scan as: slides and papers do not.
bool readsNegative(Json? stock) => stock?['readsNegative'] == true;

/// What of a negative's reading does not make its frame an edited one: what its roll shares (its
/// Scan Setup, what the roll measured), the reading it is read with, and where on the scan its
/// clear film and its picture are.
const _sharedReading = {...scanSetupKeys, 'roll', 'reading', 'border', 'area'};

/// A negative's edit with its edits taken back: `blank`, a new photograph's on its film, still
/// read as a negative, as a new reading of its scan starts (`newNegative`, `separates` as
/// there) with what `_sharedReading` names kept, so the frame stays on its roll's Scan Setup
/// and measurement. A photograph that is not a negative takes `blank` as it is.
Json resetPhotoEdit(Json blank, Json edit, {bool separates = false, bool vogel = false}) {
  final negative = edit['negative'] as Json?;
  if (negative == null) return blank;
  final start = newNegative(negative['scanLight'] as String? ?? 'white',
      (negative['reading'] as num?)?.toInt() ?? 1, separates, vogel);
  return {
    ...blank,
    if (vogel && blank['stock'] != null) ...const {
      'medium': 'screen',
      'mediumFollowsFilm': false,
    },
    'meterRegion': null,
    'negative': {
      ...start,
      for (final key in _sharedReading)
        if (negative.containsKey(key)) key: negative[key],
    },
  };
}

/// Whether `edit` says more than `fresh`, a new photograph's edit on the same film: any
/// difference but in how a negative is read, and there any but what its roll shares
/// (`_sharedReading`). `separates` is whether a new reading of its scan starts with the dyes
/// separated (`newNegative`).
bool editedEdit(Json edit, Json fresh, {bool separates = false, bool vogel = false}) {
  for (final key in {...edit.keys, ...fresh.keys}) {
    if (key != 'negative' && !_sameValue(edit[key], fresh[key])) return true;
  }
  final negative = edit['negative'] as Json?;
  if (negative == null) return false;
  final start = newNegative(negative['scanLight'] as String? ?? 'white',
      (negative['reading'] as num?)?.toInt() ?? 1, separates, vogel);
  for (final key in {...negative.keys, ...start.keys}) {
    if (!_sharedReading.contains(key) && !_sameValue(negative[key], start[key])) return true;
  }
  return false;
}

// Equal as the engine reads them: 1 is 1.0, and a key left out is one set to nothing.
bool _sameValue(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return {...a.keys, ...b.keys}.every((key) => _sameValue(a[key], b[key]));
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_sameValue(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

/// The film a negative with nothing else to go on opens on.
const negativeFallbackStock = 'portra400';

/// The film a new negative opens on: a black-and-white scan on the first black-and-white film its
/// base looks like; else the film already chosen, else Portra 400 (`negativeFallbackStock`), else
/// the first film that reads negatives. A colour film's base only suggests one.
String? negativeStartingStock(Json? scan, List<Json> stocks, String? current) {
  final ids = [for (final s in stocks) if (readsNegative(s)) s['id'] as String];
  final mono = {for (final s in stocks) if (readsNegative(s) && s['monochrome'] == true) s['id']};
  final suggestions = ((scan?['suggestions'] as List?) ?? const []).cast<Map>();
  for (final suggestion in suggestions) {
    for (final film in ((suggestion['films'] as List?) ?? const []).cast<Map>()) {
      if (mono.contains(film['id'])) return film['id'] as String;
    }
  }
  if (ids.contains(current)) return current;
  if (ids.contains(negativeFallbackStock)) return negativeFallbackStock;
  return ids.firstOrNull;
}

/// "Gold 200", "Vision3 500T or CineStill 800T", "Tri-X 400 and 7 similar films".
String suggestionName(Map suggestion) {
  final films = ((suggestion['films'] as List?) ?? const []).cast<Map>();
  return films.length > 2
      ? '${films.first['name']} and ${films.length - 1} similar films'
      : films.map((f) => f['name']).join(' or ');
}

// ── Rolls ───────────────────────────────────────────────────────────────────────────────────

/// The roll a photograph at `path` belongs to: its directory, or null for one known by name only.
String? rollOf(String? path) {
  final slash = path?.lastIndexOf('/') ?? -1;
  return slash < 0 ? null : path!.substring(0, slash);
}

/// The indices of `paths` on the roll of `active`, `active` among them, in order: the others must
/// be negatives (`negative[i]`).
List<int> rollIndices(List<String> paths, List<bool> negative, int active) {
  if (active < 0 || active >= paths.length) return const [];
  final roll = rollOf(paths[active]);
  if (roll == null) return const [];
  return [
    for (var i = 0; i < paths.length; i++)
      if (rollOf(paths[i]) == roll && (i == active || negative[i])) i,
  ];
}

// Densest ends too thin to tell a colour from, as ApproximateNegativeScan.balance holds them.
const _readable = 0.05;

bool _readableEnd(List? dense) =>
    dense != null &&
    dense.length == 3 &&
    dense.every((v) => v is num && v.isFinite && v > _readable);

// How many frames' tonal steps a roll's contrast takes (RollBalance.contrastFrames).
const _contrastFrames = 6;

// How far a frame's own clear film may be off its roll's colour, in density, and still take it
// (RollBalance.clearReach).
const _clearReach = 0.15;

double _log10(double v) => math.log(v) / math.ln10;

List<double>? _light(Object? values) =>
    values is List && values.length == 3 && values.every((v) => v is num && v.isFinite && v > 0)
        ? [for (final v in values) (v as num).toDouble()]
        : null;

/// A frame's clear film on its roll (RollBalance.clearFilm): `own`, linear scan RGB as estimated
/// from its scan, at its own green with red and blue in the roll's proportion to it (`clear`).
/// `own` as it is for a roll without the colour, or one further from it than `_clearReach`.
List<double> rollClearFilm(List<double> own, List<double>? clear) {
  if (clear == null ||
      (_log10(own[0] / own[1] / clear[0])).abs() > _clearReach ||
      (_log10(own[2] / own[1] / clear[1])).abs() > _clearReach) {
    return own;
  }
  return [clear[0] * own[1], own[1], clear[1] * own[1]];
}

/// What a roll's frames share (ApproximateNegativeScan.RollBalance(measures:)), from what each
/// frame measures (a develop's `negativeMeasure`): its densest end (`denseEnd`), the rises
/// across its tonal steps (`slopes`), its average (`average`), its own clear film (`clear`) and
/// the clear film those are over (`border`). Over the frames whose densest ends can be read,
/// `colour` is the median of each end's red and blue density per unit of its green and `level`
/// the median green; `slopes` is the median rise over the frames that have one, left out with
/// fewer than six. `clear` is the clear film's red and blue over its green, the median over the
/// frames' own, and `average` the roll's neutral: the median green of the frames' averages,
/// each taken over the clear film the roll gives its frame, with red and blue as far from it as
/// the medians of theirs; both left out with fewer than two frames. Null when fewer than two
/// frames' densest ends can be read.
Json? rollBalance(List<Map?> measures) {
  final frames = [
    for (final m in measures)
      if (_readableEnd(m?['denseEnd'] as List?))
        [for (final v in m!['denseEnd'] as List) (v as num).toDouble()],
  ];
  if (frames.length < 2) return null;
  double median(List<double> values) {
    values.sort();
    final middle = values.length >> 1;
    return values.length.isOdd ? values[middle] : (values[middle - 1] + values[middle]) / 2;
  }

  final stepped = [
    for (final m in measures)
      if (m?['slopes'] case final List slopes
          when slopes.length == 2 && slopes.every((v) => v is num && v.isFinite && v > 0))
        [for (final v in slopes) (v as num).toDouble()],
  ];
  final films = [for (final m in measures) ?_light(m?['clear'])];
  final clear = films.length >= 2
      ? [
          for (final c in const [0, 2])
            math.pow(10, median([for (final f in films) _log10(f[c] / f[1])])).toDouble(),
        ]
      : null;
  final averages = <List<double>>[];
  for (final m in measures) {
    final tone = m?['average'];
    if (tone is! List || tone.length != 3 || !tone.every((v) => v is num && v.isFinite)) continue;
    final average = [for (final v in tone) (v as num).toDouble()];
    if (!(average[1] > _readable)) continue;
    final own = _light(m!['clear']), over = _light(m['border']) ?? own;
    if (own != null && over != null) {
      final film = rollClearFilm(own, clear);
      for (var c = 0; c < 3; c++) {
        average[c] += _log10(film[c] / over[c]);
      }
    }
    averages.add(average);
  }
  final green = averages.length >= 2 ? median([for (final a in averages) a[1]]) : null;
  final slopes = stepped.length >= _contrastFrames
      ? [for (final c in const [0, 1]) median([for (final s in stepped) s[c]])]
      : null;
  final sR = slopes != null ? slopes[0].clamp(0.5, 1.8) : 1.0;
  final sB = slopes != null ? slopes[1].clamp(0.5, 1.8) : 1.0;
  return {
    'colour': [
      for (final c in const [0, 2]) median([for (final d in frames) d[c] / d[1]]),
    ],
    'frames': frames.length,
    'level': median([for (final d in frames) d[1]]),
    'slopes': ?slopes,
    if (green != null)
      'average': [
        median([for (final a in averages) a[0] + sR * (green - a[1])]),
        green,
        median([for (final a in averages) a[2] + sB * (green - a[1])]),
      ],
    'clear': ?clear,
  };
}

// ── Show Negative ───────────────────────────────────────────────────────────────────────────

const negativeMedium = 'negative';

/// Whether the film has a negative to show instead of the edit's output: a reversal film has
/// none, no film has none, and a negative already chosen as the medium needs no switch.
bool canShowNegative(Json edit, Json? stock) {
  final media = ((stock?['media'] as List?) ?? const []).cast<Map>();
  if (edit['stock'] == null || !media.any((m) => m['id'] == negativeMedium)) return false;
  return (edit['medium'] ?? stock!['defaultMedium']) != negativeMedium;
}

/// The edit the canvas develops while the negative is shown.
Json negativeViewEdit(Json edit, Json? stock, bool shown) =>
    shown && canShowNegative(edit, stock) ? {...edit, 'medium': negativeMedium} : edit;

// ── Trichromatic merges ─────────────────────────────────────────────────────────────────────

/// What a trichromatic merge left out, a sentence each: frames it could not merge, blank
/// exposures, exposures under white light, repeats and loosely lined-up frames.
String trichromaticNotes(Json merged) {
  List<String> names(String key) => ((merged[key] as List?) ?? const []).cast<String>();
  String list(List<String> n) => n.join(', ');
  final blanks = names('blanks'), others = names('others');
  final repeats = names('repeats'), loose = names('loose');
  return [
    for (final failure in ((merged['failures'] as List?) ?? const []).cast<Map>())
      '${list(((failure['sources'] as List?) ?? const []).cast<String>())}: ${failure['reason']}',
    if (blanks.isNotEmpty) 'Left out as blank: ${list(blanks)}.',
    if (others.isNotEmpty) 'Left out, not under one light: ${list(others)}.',
    if (repeats.isNotEmpty) 'Left out, repeated by a later exposure: ${list(repeats)}.',
    if (loose.isNotEmpty) 'Lined up loosely, so colours may fringe: ${list(loose)}.',
  ].join(' ');
}
