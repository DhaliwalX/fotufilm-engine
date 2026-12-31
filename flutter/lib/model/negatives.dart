// Scanned negatives in the editor: importing scans and trichromatic exposures, a negative's
// reading, clear-film sampling, its roll and View › Show Negative. The rules are in
// negative_document.dart; the host's side is Sources/FotufilmHost/HostService+NegativeScan.swift.
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' show Offset, Rect;

import 'package:flutter/foundation.dart' show kIsWeb;

import '../engine/engine.dart';
import 'crop_geometry.dart';
import 'editor.dart';
import 'edit.dart';
import 'file_types.dart';
import 'film_lens.dart';
import 'negative_document.dart';

export 'negative_document.dart';

/// Scans of negatives: unadjusted TIFFs and camera RAW, and the common still formats
/// (media-types.js `NEGATIVE_ACCEPT`).
const negativeExtensions = [
  'tif', 'tiff', 'png', 'jpg', 'jpeg', 'heic', //
  'dng', 'cr2', 'cr3', 'crw', 'nef', 'nrw', 'arw', 'srf', 'sr2', 'raf', 'orf', 'ori', 'rw2',
  'raw', 'rwl', 'pef', 'ptx', 'srw', '3fr', 'fff', 'iiq', 'kdc', 'dcr', 'mrw', 'mos', 'erf',
  'mef', 'mdc', 'x3f',
];

/// How far through Measure Roll is.
class RollProgress {
  const RollProgress(this.done, this.total);
  final int done, total;
}

class NegativeScans {
  NegativeScans(this.editor) {
    editor.renderOptionSources.add(_viewOptions);
    editor.renderOptionSources.add(_areaOptions);
    editor.addListener(_settlePanel);
    editor.editListeners.add(_noteLead);
  }

  final EditorModel editor;

  EngineConnection? get _engine => editor.engine;
  PhotoDocument? get _doc => editor.active;
  Json? get negative => editor.active == null ? null : editor.edit['negative'] as Json?;

  // ── Panels (negative-document.js documentPanels) ────────────────────────────────────────

  /// The inspector's tabs for the shown photograph, from the editor's.
  List<Panel> tabs(List<Panel> tabs) => [
        for (final id in documentPanelIds(_doc?.edit, [for (final p in tabs) p.id]))
          ?Panel.byId(id),
      ];

  /// A panel the shown photograph does not offer gives way to the stage it would open on.
  void _settlePanel() {
    // The picture area is picked on the shown negative, outside the crop tool.
    if (selectingArea && (negative == null || editor.crop.showing || editor.active != _areaDoc)) {
      selectingArea = false;
      _areaDoc = null;
    }
    final panel = editor.panel;
    if (offersPanel(_doc?.edit, panel.id)) return;
    editor.panel = editor.startingPanel;
    if (panel.isTool) editor.renderer?.schedule();
    editor.notify();
  }

  // ── Importing ───────────────────────────────────────────────────────────────────────────

  /// Whether the engine reads scans (and trichromatic exposures, which it finds by path).
  bool get canImport => editor.ready && !editor.exporting;
  bool get canMerge => canImport && _engine?.opensPaths == true;

  /// Import Scanned Negative…: scans chosen in the open panel, each opened as a negative.
  Future<void> chooseNegatives() async {
    if (!canImport) return;
    final chosen = await chooseFiles([fileType('Scanned negatives', negativeExtensions)],
        android: const ['image/*']);
    await openNegatives([
      for (final f in chosen)
        PhotoFile(f.name, path: kIsWeb ? null : f.path, read: f.readAsBytes),
    ]);
  }

  Future<void> openNegatives(List<PhotoFile> scans, {String? scanLight}) async {
    if (scans.isEmpty) return;
    editor.library.setOpen(false);
    final known = {for (final d in editor.documents) d.path};
    await editor.openFiles(scans, negative: true, scanLight: scanLight);
    // A frame new to the editor takes what its roll measured before it came.
    await _measureOpenedRoll(
        came: rollFrames.any((d) => !known.contains(d.path) && !editor.keptEdits.openedSaved(d)));
  }

  /// Scans opened together are a roll: where the shown frame's roll has frames not yet measured
  /// with it (`came`: new frames among them), the roll is measured as they open, so each is
  /// balanced on what the roll's frames share and not on its own picture. A roll with a frame
  /// saved with an earlier reading is left to Measure Roll, which would change how that frame
  /// prints.
  Future<void> _measureOpenedRoll({bool came = false}) async {
    final edits = [for (final doc in rollFrames) doc.edit['negative'] as Json?];
    if (edits.length < 2 || measuring != null) return;
    if (edits.any((n) => !readsModel(n))) return;
    if (!came && edits.every((n) => n?['roll'] != null)) return;
    await measureRoll(quiet: true);
  }

  /// A new negative's edit: a new photograph's (`base`), on the film its base looks like, read
  /// against an estimated base with the reading its scan opens with. A frame that joins a roll
  /// starts as the roll reads, from the edit of the frame that leads it (`lead`): on that
  /// frame's film, with its Scan Setup and what the roll measured.
  Json startingEdit(Json base, Json? scan, String? scanLight, {Json? lead}) {
    final from = lead?['negative'] as Json?;
    final reading = (scan?['reading'] as num?)?.toInt() ?? 1;
    final shares = from != null && readsModel(from) == (reading >= 2);
    final stock = from != null
        ? lead!['stock'] as String?
        : negativeStartingStock(scan, editor.stocks, base['stock'] as String?);
    final light = scanLight ?? (shares ? from['scanLight'] as String? : null) ?? 'white';
    final vogel = editor.isVogelEngine;
    var negative = newNegative(light, reading, measuredCamera(scan), vogel);
    if (shares) {
      negative = {...(withScanSetup(negative, {...from, 'scanLight': light}) ?? negative), 'roll': from['roll']};
    }
    return {
      ...base,
      'stock': stock,
      'medium': (vogel && stock != null)
          ? 'screen'
          : mediumOnFilm(base, editor.stockById(stock)),
      if (vogel && stock != null) 'mediumFollowsFilm': false,
      'negative': negative,
    };
  }

  /// What the last frame edited on each roll is kept under, in the app's settings: the frame
  /// that leads the roll while none of it is open, so that the library shows, and a frame
  /// opens, as the roll was left.
  static const _leadKey = 'rollLead:';

  void _noteLead(EditChange change) {
    final doc = change.doc, roll = rollOf(doc.path), identity = doc.identity;
    if (roll == null || identity == null || doc.edit['negative'] == null) return;
    if (editor.settings.get<String>('$_leadKey$roll') == identity) return;
    editor.settings.set('$_leadKey$roll', identity);
  }

  /// A frame that is not open was read at `path` while nothing led its roll (`led`): it leads
  /// from here on, kept as it reads, so that the frames read after it, now or another day,
  /// start as it did and the roll shows on one film.
  void leadUnopened(String path, String? identity, Json edit) {
    final roll = rollOf(path);
    if (roll == null || identity == null || edit['negative'] == null) return;
    editor.keptEdits.keepEdit(identity, edit);
    editor.settings.set('$_leadKey$roll', identity);
  }

  /// Whether a frame leads the roll of the frame at `path`.
  bool led(String path) => _leadOf(path) != null;

  /// The edit of the frame a frame at `path` joins on its roll: the shown one's, else the first
  /// open one's, else the one kept for the frame last edited there.
  Json? _leadOf(String path) {
    final roll = rollOf(path);
    if (roll == null) return null;
    bool onRoll(PhotoDocument d) =>
        d.path != path && d.edit['negative'] != null && rollOf(d.path) == roll;
    final shown = editor.active;
    if (shown != null && onRoll(shown)) return shown.edit;
    final open = editor.documents.where(onRoll).firstOrNull;
    if (open != null) return open.edit;
    final identity = editor.settings.get<String>('$_leadKey$roll');
    if (identity == null) return null;
    final kept = editor.keptEdits.startingEdit(identity, null, quiet: true);
    return kept.saved && kept.edit['negative'] != null ? kept.edit : null;
  }

  /// The edit a scan at `path` opens with: the one kept for it (`start.saved`), else a new
  /// negative's on its roll, and then whatever was changed on its whole roll before it came.
  /// With `look` the frame is only shown as it would open: it is not opening, and takes its
  /// roll's changes again when it does.
  Json openingEdit(String path, ({Json edit, bool saved}) start, Json? scan,
      {String? scanLight, bool look = false}) {
    var edit = start.saved
        ? start.edit
        : startingEdit(start.edit, scan, scanLight, lead: _leadOf(path));
    // An edit kept without a reading (a scan once opened as a photograph, or reset before a
    // reset kept the reading) would develop the scan as a picture: it is read as a new frame.
    if (edit['negative'] == null) {
      final read = startingEdit(edit, scan, scanLight, lead: _leadOf(path));
      edit = {...edit, 'negative': read['negative']};
      if (edit['stock'] == null) {
        edit
          ..['stock'] = read['stock']
          ..['medium'] = read['medium'];
      }
    }
    final changes = _rollChanges[rollOf(path)] ?? const [];
    for (final change in changes.skip(_taken[path] ?? 0)) {
      if (edit['negative'] != null) edit = change(edit) ?? edit;
    }
    if (!look) _taken[path] = changes.length;
    return edit;
  }

  // ── What a whole roll shares ────────────────────────────────────────────────────────────

  /// The changes made on a whole roll since the editor opened, by roll and in order, and how
  /// many of them each frame has taken, by path: a frame that had not come when one was made
  /// takes it as it comes (`openingEdit`).
  final Map<String, List<Json? Function(Json edit)>> _rollChanges = {};
  final Map<String, int> _taken = {};

  /// Clears roll leadership and pending roll-wide edits for `dirRoot` and every roll below it.
  void resetRollsUnder(String dirRoot) {
    final prefix = '$dirRoot/';
    bool matchesRoll(String roll) => roll == dirRoot || roll.startsWith(prefix);
    _rollChanges.removeWhere((roll, _) => matchesRoll(roll));
    _taken.removeWhere((path, _) => path.startsWith(prefix));
    for (final key in editor.settings.keysWithPrefix(_leadKey).toList()) {
      final roll = key.substring(_leadKey.length);
      if (matchesRoll(roll)) editor.settings.set(key, null);
    }
  }

  /// Makes `change` on every negative of `roll`: open frames in their histories (the shown one
  /// only with `shown`, as an undoable step), frames read while they wait, in the strip or the
  /// library, in the edits they open with, and frames yet to come as they come. `change` answers a frame's whole edit, or
  /// null for one it leaves as it is.
  void _changeRoll(String? roll, Json? Function(Json edit) change, {bool shown = false}) {
    if (roll == null) return;
    final changes = _rollChanges.putIfAbsent(roll, () => [])..add(change);
    for (final doc in [...editor.documents]) {
      if (rollOf(doc.path) != roll || doc.edit['negative'] == null) continue;
      _taken[doc.path] = changes.length;
      if (doc == editor.active && !shown) continue;
      final after = change(doc.edit);
      if (after == null) continue;
      if (doc == editor.active) {
        editor.change(after);
        continue;
      }
      final h = doc.history;
      h.past.add(h.present);
      h.future.clear();
      h.present = after;
      h.group = null;
      editor.keptEdits.keep(doc);
    }
    for (final frame in editor.strip.frames.onRoll(roll)) {
      _taken[frame.path] = changes.length;
      final after = change(frame.edit);
      if (after != null) editor.strip.frames.setEdit(frame, after);
    }
    editor.notify();
  }

  /// Import Trichromatic Scan…: each frame's exposures under red, green and blue light, merged
  /// into scans beside the red ones.
  Future<void> chooseExposures() async {
    if (!canMerge) return;
    final chosen = await chooseFiles([fileType('Exposures', negativeExtensions)],
        confirmButtonText: 'Merge', android: const ['image/*']);
    if (chosen.isNotEmpty) await mergeExposures([for (final f in chosen) f.path]);
  }

  /// Merges exposures (`mergeTrichromatic`), opens the scans as negatives read with the LEDs'
  /// narrow channels, and says what was left out.
  Future<void> mergeExposures(List<String> paths) async {
    final engine = _engine;
    if (engine == null || paths.isEmpty) return;
    editor
      ..status = 'Merging exposures'
      ..notify();
    Json merged;
    try {
      merged = (await engine.call('mergeTrichromatic', {'paths': paths})).json;
    } catch (e) {
      editor
        ..status = null
        ..error = e is FotufilmCancelled ? null : 'The exposures could not be merged. $e'
        ..notify();
      return;
    }
    editor.status = null;
    final scans = ((merged['scans'] as List?) ?? const []).cast<Map>();
    if (scans.isNotEmpty) {
      await openNegatives([
        for (final s in scans) PhotoFile(s['name'] as String, path: s['path'] as String),
      ], scanLight: 'rgb');
    }
    final left = trichromaticNotes(merged);
    if (left.isNotEmpty) editor.error = left;
    editor.notify();
  }

  // ── The reading ─────────────────────────────────────────────────────────────────────────

  /// Changes how the scan is read, as one step.
  void read(Json change) {
    final current = negative;
    if (current == null) return;
    editor.change({'negative': {...current, ...change}});
  }

  /// Colour Separation (an earlier reading's Crosstalk Correction) while its slider moves.
  void setCrosstalk(double value) {
    final current = negative;
    if (current == null) return;
    editor.patch({'negative': {...current, 'crosstalk': value}}, group: 'negative-crosstalk');
  }

  /// Flare while its slider moves: the scan's stray light as a share of the frame's light.
  void setFlare(double value) {
    final current = negative;
    if (current == null) return;
    editor.patch({'negative': {...current, 'flare': value, 'flareRGB': null}}, group: 'negative-flare');
  }

  /// Per-channel stray light share (`channel`: 0=R, 1=G, 2=B) while its slider moves.
  void setFlareChannel(int channel, double value) {
    final current = negative;
    if (current == null || channel < 0 || channel > 2) return;
    final existing = current['flareRGB'] as List?;
    final fallback = (current['flare'] as num?)?.toDouble() ?? 0.0;
    final rgb = existing != null && existing.length == 3
        ? [for (final v in existing) (v as num).toDouble()]
        : [fallback, fallback, fallback];
    rgb[channel] = value.clamp(0.0, 0.02);
    editor.patch({'negative': {...current, 'flare': null, 'flareRGB': rgb}},
        group: 'negative-flare-rgb-$channel');
  }

  /// Balance Strength (`0..1`) while its slider moves. `1.0` (full balance) is stored as null.
  void setBalanceStrength(double value) {
    final current = negative;
    if (current == null) return;
    final clamped = value.clamp(0.0, 1.0);
    editor.patch(
      {'negative': {...current, 'balanceStrength': (clamped - 1.0).abs() < 0.001 ? null : clamped}},
      group: 'negative-balance-strength',
    );
  }

  /// Manual Red density slope multiplier relative to green (`0.7..1.3`). `1.0` stored as null.
  void setRedSlope(double value) {
    final current = negative;
    if (current == null) return;
    final clamped = value.clamp(0.7, 1.3);
    editor.patch(
      {'negative': {...current, 'redSlope': (clamped - 1.0).abs() < 0.001 ? null : clamped}},
      group: 'negative-red-slope',
    );
  }

  /// Manual Blue density slope multiplier relative to green (`0.7..1.3`). `1.0` stored as null.
  void setBlueSlope(double value) {
    final current = negative;
    if (current == null) return;
    final clamped = value.clamp(0.7, 1.3);
    editor.patch(
      {'negative': {...current, 'blueSlope': (clamped - 1.0).abs() < 0.001 ? null : clamped}},
      group: 'negative-blue-slope',
    );
  }

  /// Resets both manual red and blue crossover slope trims to 100%.
  void resetSlopes() => read({'redSlope': null, 'blueSlope': null});

  /// Auto-measured 1st-percentile luminance net density (`D`) from live diagnostics, if available.
  double? get measuredDMin {
    final v = diagnostics?['measuredDMin'];
    return (v is num && v.isFinite) ? v.toDouble().clamp(dMinMin, dMinMax) : null;
  }

  /// Auto-measured 99th-percentile luminance net density (`D`) from live diagnostics, or the
  /// stock's target white net density (`~1.30 D`) when not yet measured.
  double get measuredDMax {
    final m = diagnostics?['measuredDMax'];
    if (m is num && m.isFinite) return m.toDouble().clamp(dMaxMin, dMaxMax);
    final t = diagnostics?['targetWhiteDensity'];
    if (t is num && t.isFinite) return t.toDouble().clamp(dMaxMin, dMaxMax);
    return 1.30;
  }

  /// Auto-solved `Dmin` (`D`) reproducing the active automatic range timing, bounded at `>= 0.0`
  /// (`max(auto_range_Dmin, 0)`) so clear film base stays anchored at print black while switching
  /// from Auto to Manual starts seamlessly with zero jump.
  double get autoDMin {
    final doc = _doc;
    final diag = diagnostics;
    if (!hasDensityWindow(negative)) {
      final a = diag?['autoDMin'];
      if (a is num && a.isFinite) return a.toDouble().clamp(0.0, dMinMax);
    } else if (doc != null) {
      final a = diag?['autoDMin'];
      if (a is num && a.isFinite) return a.toDouble().clamp(0.0, dMinMax);
      final cached = _lastAutoDensityWindow[doc.handle];
      if (cached != null) return cached.dMin.clamp(0.0, dMinMax);
    }
    return 0.0;
  }

  /// Auto-solved `Dmax` (`D`) reproducing the active automatic print-tone timing.
  double get autoDMax {
    final doc = _doc;
    final diag = diagnostics;
    final lo = autoDMin;
    final minHi = math.max(dMaxMin, lo + densityWindowMinSpan);
    if (!hasDensityWindow(negative)) {
      final a = diag?['autoDMax'];
      if (a is num && a.isFinite) return a.toDouble().clamp(minHi, dMaxMax);
    } else if (doc != null) {
      final a = diag?['autoDMax'];
      if (a is num && a.isFinite) return a.toDouble().clamp(minHi, dMaxMax);
      final cached = _lastAutoDensityWindow[doc.handle];
      if (cached != null) return cached.dMax.clamp(minHi, dMaxMax);
    }
    return measuredDMax.clamp(minHi, dMaxMax);
  }

  /// Active `Dmin` shown in the slider and density histogram (auto-solved `autoDMin` when unset).
  double get effectiveDMin => dMinOf(negative) ?? autoDMin;

  /// Active `Dmax` shown in the slider and density histogram (auto-solved `autoDMax` when unset).
  double get effectiveDMax {
    final explicit = dMaxOf(negative);
    if (explicit != null) return explicit;
    return autoDMax.clamp(math.max(dMaxMin, effectiveDMin + densityWindowMinSpan), dMaxMax);
  }

  /// Active midtone gamma shown in the slider and density histogram (`1.0` when unset).
  double get effectiveDGamma => dGammaOf(negative);

  /// Sets the linked luminance `Dmin` floor (`-1.25…2.5 D`) while dragging its slider or handle.
  /// Seeds `Dmax` from Auto on first manual edit so the image never jumps, and enforces a `0.15 D`
  /// minimum span below `Dmax`.
  void setDMin(double value) {
    final current = negative;
    if (current == null || !value.isFinite) return;
    final lo = value.clamp(dMinMin, dMinMax);
    final hi = (dMaxOf(current) ?? autoDMax)
        .clamp(math.max(dMaxMin, lo + densityWindowMinSpan), dMaxMax);
    final next = <String, Object?>{...current, 'dMin': lo, 'dMax': hi};
    editor.patch({'negative': next}, group: 'negative-dmin');
  }

  /// Sets the linked luminance `Dmax` ceiling (`0.05…3.5 D`) while dragging its slider or handle.
  /// Seeds `Dmin` from Auto on first manual edit so the image never jumps, and enforces a `0.15 D`
  /// minimum span above `Dmin`.
  void setDMax(double value) {
    final current = negative;
    if (current == null || !value.isFinite) return;
    final hi = value.clamp(dMaxMin, dMaxMax);
    final lo = (dMinOf(current) ?? autoDMin)
        .clamp(dMinMin, math.min(dMinMax, hi - densityWindowMinSpan));
    final next = <String, Object?>{...current, 'dMin': lo, 'dMax': hi};
    editor.patch({'negative': next}, group: 'negative-dmax');
  }

  /// Sets the linked luminance midtone gamma (`0.4…2.5`, default `1.0`) inside `[Dmin, Dmax]`.
  /// Seeds `Dmin` and `Dmax` from Auto on first manual edit so exposure never jumps when moving
  /// from Auto to Manual.
  void setDGamma(double value) {
    final current = negative;
    if (current == null || !value.isFinite) return;
    final clamped = value.clamp(dGammaMin, dGammaMax);
    final isDefault = (clamped - dGammaDefault).abs() < 0.005;
    final next = <String, Object?>{...current, 'dGamma': isDefault ? null : clamped};
    if (!isDefault && (dMinOf(current) == null || dMaxOf(current) == null)) {
      final lo = (dMinOf(current) ?? autoDMin).clamp(dMinMin, dMinMax);
      final hi = (dMaxOf(current) ?? autoDMax)
          .clamp(math.max(dMaxMin, lo + densityWindowMinSpan), dMaxMax);
      next['dMin'] = lo;
      next['dMax'] = hi;
    }
    editor.patch({'negative': next}, group: 'negative-dgamma');
  }

  /// Active tone curve control points for `channel` (`'rgb'`, `'r'`, `'g'`, `'b'`).
  List<List<double>> curvePoints([String channel = 'rgb']) =>
      curvePointsOf(negative, channel) ?? [for (final p in linearCurvePoints) [...p]];

  /// Whether `channel` has non-identity tone curve edits.
  bool curveModified(String channel) => curvePointsOf(negative, channel) != null;

  /// Whether any tone curve channel (`rgb`, `r`, `g`, `b`) has non-identity edits.
  bool get anyCurveModified => hasDensityCurve(negative);

  /// Updates control points for `channel` (`'rgb'`, `'r'`, `'g'`, `'b'`). Seeds Auto `Dmin`/`Dmax`
  /// on first manual curve edit so exposure never jumps when moving from Auto to Manual.
  void setCurvePoints(String channel, List<List<double>> points, {bool commit = false}) {
    final current = negative;
    final key = curveChannelKeys[channel];
    if (current == null || key == null) return;
    final sanitized = sanitizeCurvePoints(points);
    final rounded = [
      for (final p in sanitized)
        [(p[0] * 10000).round() / 10000.0, (p[1] * 10000).round() / 10000.0],
    ];
    final identity = isIdentityCurve(rounded);
    final next = <String, Object?>{
      ...current,
      key: identity ? null : rounded,
      if (channel == 'rgb') 'dGamma': null,
    };
    if (!identity && (dMinOf(current) == null || dMaxOf(current) == null)) {
      final lo = (dMinOf(current) ?? autoDMin).clamp(dMinMin, dMinMax);
      final hi = (dMaxOf(current) ?? autoDMax)
          .clamp(math.max(dMaxMin, lo + densityWindowMinSpan), dMaxMax);
      next['dMin'] = lo;
      next['dMax'] = hi;
    }
    if (commit) {
      editor.change({'negative': next});
    } else {
      editor.patch({'negative': next}, group: 'negative-curve-$channel');
    }
  }

  /// Resets a single curve channel (`'rgb'`, `'r'`, `'g'`, `'b'`) or all channels when `null`.
  void resetCurve([String? channel]) {
    if (channel != null) {
      final key = curveChannelKeys[channel];
      if (key == null) return;
      read({key: null, if (channel == 'rgb') 'dGamma': null});
    } else {
      read({
        'dGamma': null,
        'dCurve': null,
        'dRedCurve': null,
        'dGreenCurve': null,
        'dBlueCurve': null,
      });
    }
  }

  /// Clears manual `Dmin`, `Dmax`, `Gamma`, and all tone curves back to automatic exposure timing.
  void resetDensityWindow() {
    if (!hasDensityWindow(negative)) return;
    read({
      'dMin': null,
      'dMax': null,
      'dGamma': null,
      'dCurve': null,
      'dRedCurve': null,
      'dGreenCurve': null,
      'dBlueCurve': null,
    });
  }

  /// Last auto-measured RGB flare shares cached before turning Measure Flare off, so enabling
  /// Per-Channel RGB Flare seeds real measured values rather than zeros.
  final Map<int, List<double>> _lastAutoFlareRGB = {};

  /// Last auto-solved `(autoDMin, autoDMax)` density window cached while in Auto mode so
  /// switching from Auto to Manual (or double-clicking a slider) stays seamless with zero jump.
  final Map<int, ({double dMin, double dMax})> _lastAutoDensityWindow = {};

  /// Live diagnostic snapshot from the most recent render of the active negative, if available.
  Map? get diagnostics {
    final diag = ((_doc?.shownAnswer?['negativeMeasure'] as Map?)?['diagnostics']) as Map?;
    final doc = _doc;
    if (doc != null && diag != null && negative?['flare'] == null && negative?['flareRGB'] == null) {
      final shares = diag['flareSharesRGB'] as List?;
      if (shares != null && shares.length == 3) {
        _lastAutoFlareRGB[doc.handle] = [
          for (final v in shares) ((v as num?)?.toDouble() ?? 0.0).clamp(0.0, 0.02),
        ];
      }
    }
    if (doc != null && diag != null && !hasDensityWindow(negative)) {
      final aMin = diag['autoDMin'];
      final aMax = diag['autoDMax'];
      if (aMin is num && aMin.isFinite && aMax is num && aMax.isFinite) {
        _lastAutoDensityWindow[doc.handle] = (
          dMin: aMin.toDouble().clamp(0.0, dMinMax),
          dMax: aMax.toDouble().clamp(dMaxMin, dMaxMax),
        );
      }
    }
    return diag;
  }

  /// Switches anchor mode (`'filmBase'` vs `'backlight'`) and clears any previously sampled
  /// `border` so a film rebate is never double-masked as bare lamp light (or vice versa).
  void setBorderAnchor(String anchor) {
    final current = negative;
    if (current == null || borderAnchorOf(current) == anchor) return;
    read({'borderAnchor': anchor == 'filmBase' ? null : anchor, 'border': null});
  }

  /// Whether quad-based HDR clamping is enabled for the outer frame of the active scanned negative.
  bool get clampOuterFrameHDR => clampOuterFrameHDROf(negative);

  /// Toggles quad-based outer-frame SDR clamping for the active scanned negative (default off).
  void setClampOuterFrameHDR(bool enabled) {
    final current = negative;
    if (current == null || clampOuterFrameHDROf(current) == enabled) return;
    read({'clampOuterFrameHDR': enabled ? true : null});
  }

  /// Toggles automatic holder flare measurement; caches last auto-measured RGB shares before
  /// switching to manual so Per-Channel RGB Flare can seed from them.
  void setMeasureFlare(bool measured) {
    if (!measured) {
      // Trigger cache capture from current diagnostics before clearing auto mode.
      final d = diagnostics;
      final doc = _doc;
      final shares = d?['flareSharesRGB'] as List?;
      if (doc != null && shares != null && shares.length == 3) {
        _lastAutoFlareRGB[doc.handle] = [
          for (final v in shares) ((v as num?)?.toDouble() ?? 0.0).clamp(0.0, 0.02),
        ];
      }
      final seed = _lastAutoFlareRGB[_doc?.handle];
      final scalar = seed != null ? (seed[0] + seed[1] + seed[2]) / 3.0 : 0.0;
      read({'flare': scalar.clamp(0.0, 0.02), 'flareRGB': null});
    } else {
      read({'flare': null, 'flareRGB': null});
    }
  }

  /// Toggles Per-Channel RGB Flare, seeding from cached auto-measured RGB shares when available.
  void setPerChannelFlare(bool rgbOn) {
    final current = negative;
    if (current == null) return;
    if (rgbOn) {
      final base = (current['flare'] as num?)?.toDouble().clamp(0.0, 0.02) ?? 0.0;
      final cached = _lastAutoFlareRGB[_doc?.handle];
      final start = (cached != null && cached.any((v) => v > 1e-5)) ? List<double>.from(cached) : [base, base, base];
      read({'flare': null, 'flareRGB': start});
    } else {
      final rgb = current['flareRGB'] as List?;
      final avg = (rgb != null && rgb.length == 3)
          ? (((rgb[0] as num).toDouble() + (rgb[1] as num).toDouble() + (rgb[2] as num).toDouble()) / 3.0)
          : 0.0;
      read({'flare': avg.clamp(0.0, 0.02), 'flareRGB': null});
    }
  }

  /// Density Strength while its slider moves: what every density over the clear film is
  /// multiplied by before the film is read. One, the scan as it measures, is kept as none.
  void setDensity(double value) {
    final current = negative;
    if (current == null) return;
    editor.patch({'negative': {...current, 'density': value == 1 ? null : value}},
        group: 'negative-density');
  }

  /// Color Noise reduction (`0..1`) while its slider moves.
  void setChromaDenoise(double value) {
    final current = negative;
    if (current == null) return;
    final clamped = value.clamp(0.0, 1.0);
    editor.patch(
      {'negative': {...current, 'chromaDenoise': clamped <= 0.001 ? 0.0 : clamped}},
      group: 'negative-chroma-denoise',
    );
  }

  /// Grain Smoothing (`0..1`) while its slider moves. `0` (off) is stored as null.
  void setLumaDenoise(double value) {
    final current = negative;
    if (current == null) return;
    final clamped = value.clamp(0.0, 1.0);
    editor.patch(
      {'negative': {...current, 'lumaDenoise': clamped <= 0.001 ? null : clamped}},
      group: 'negative-luma-denoise',
    );
  }

  /// Detail Preservation (`0..1`, default `0.5`) while its slider moves. `0.5` is stored as null.
  void setDenoiseDetail(double value) {
    final current = negative;
    if (current == null) return;
    final clamped = value.clamp(0.0, 1.0);
    editor.patch(
      {'negative': {...current, 'denoiseDetail': (clamped - 0.5).abs() < 0.001 ? null : clamped}},
      group: 'negative-denoise-detail',
    );
  }

  /// Noise Size (`0..1`, default `0.5`) while its slider moves. `0.5` is stored as null.
  void setDenoiseSize(double value) {
    final current = negative;
    if (current == null) return;
    final clamped = value.clamp(0.0, 1.0);
    editor.patch(
      {'negative': {...current, 'denoiseSize': (clamped - 0.5).abs() < 0.001 ? null : clamped}},
      group: 'negative-denoise-size',
    );
  }

  /// Whether the shown negative is read through its scan's light and camera (`readsModel`).
  bool get readsCurrent => readsModel(negative);

  /// The reading a negative opened now is made with, as the shown scan's descriptor says it.
  int? get currentReading => (_doc?.negativeScan?['reading'] as num?)?.toInt();

  /// Whether Update Reading has anything to do: the edit was saved with an earlier reading than
  /// the engine's.
  bool get canUpdateReading {
    final current = currentReading;
    return negative != null && current != null && ((negative!['reading'] as num?) ?? 1) < current;
  }

  /// Update Reading: the edit moved to the engine's current reading, as one step.
  void updateReading() {
    final current = negative, reading = currentReading;
    if (current == null || reading == null || !canUpdateReading) return;
    editor.change({
      'negative': updatedReading(current, reading, separates: measuredCamera(_doc?.negativeScan)),
    });
  }

  /// The camera the scan is read as taken with while the edit leaves that to its file: its
  /// name, null for the generic camera.
  String? get scannedWithName => (_doc?.negativeScan?['camera'] as Map?)?['name'] as String?;

  /// Whether the active negative came from an untagged integer file (no ICC profile or PNG colour
  /// chunks, non-RAW, non-float) whose transfer encoding may be linear (γ1.0) or sRGB (γ2.2).
  bool get isUntaggedScan => _doc?.negativeScan?['untagged'] == true;

  /// The transfer encoding automatically detected for an untagged scan (`'srgb'` or `'linear'`),
  /// or `null` when the file stated its colour encoding.
  String? get detectedScanEncoding {
    final raw = _doc?.negativeScan?['detectedEncoding'];
    return (raw == 'linear' || raw == 'srgb') ? raw as String : null;
  }

  /// Sets how untagged integer scans are decoded (`null` = Auto, `'linear'`, or `'srgb'`),
  /// clearing sampled clear-film/neutral RGB anchors so they are never reused across transfer curves.
  void setScanEncoding(String? encoding) {
    final current = negative;
    if (current == null) return;
    final normalized = (encoding == 'linear' || encoding == 'srgb') ? encoding : null;
    if (scanEncodingOf(current) == normalized) return;
    readSetup({
      'scanEncoding': normalized,
      'border': null,
      'neutral': null,
      'shadowNeutral': null,
    });
  }

  // ── Clear film ──────────────────────────────────────────────────────────────────────────

  /// What the pointer picks on the photograph for the reading: with a click, the clear film it
  /// is measured against ('border') or something neutral its frame is balanced on ('neutral');
  /// with a rectangle drawn over some of it, the clearest film in the rectangle
  /// ('borderArea'); or nothing.
  String? picking;

  /// Whether a click on the photograph picks something for the reading.
  bool get sampling => picking != null;

  bool get _pickingBase => picking == 'border' || picking == 'borderArea';

  void setPicking(String? what) {
    if (picking == what) return;
    final wasBase = _pickingBase;
    // One tool has the photograph at a time.
    if (what != null) {
      if (editor.printTiming.activeTool) editor.printTiming.cancel();
      if (selectingArea) {
        selectingArea = false;
        _areaDoc = null;
        editor.renderer?.schedule();
      }
    }
    picking = what;
    // Picking Clear Film or Backlight reveals the uncropped negative scan so rebates, sprocket
    // holes, and empty carrier lamp light are visible and directly tappable.
    if (wasBase != _pickingBase) editor.renderer?.schedule();
    editor.notify();
  }

  /// Pick Clear Film.
  void setSampling(bool on) => setPicking(on ? 'border' : null);

  /// Whether the clear film is picked by drawing a rectangle over it (Pick Clear Film Area).
  bool get pickingArea => picking == 'borderArea';

  /// Samples the scan where `point` (0–1 across the shown picture) falls, and keeps it with the
  /// reading as what is being picked: the clear film, or the frame's neutral.
  Future<void> sample(Offset point) async {
    if (pickingArea) return;
    if (point.dx < 0 || point.dx > 1 || point.dy < 0 || point.dy > 1) return;
    await _sample({'point': [point.dx, point.dy]});
  }

  /// Pick Clear Film Area: the clearest film in `area`, a rectangle drawn on the shown picture
  /// (0–1 across it), kept as the clear film the scan is measured against. A rectangle over a
  /// rebate or the gap between frames need not keep the picture, edge print or dust out; a
  /// sprocket hole or the bare light past the film is clearer than film and must stay outside.
  Future<void> sampleArea(Rect area) async {
    if (!pickingArea || area.width <= 0 || area.height <= 0) return;
    final within = area.intersect(const Rect.fromLTWH(0, 0, 1, 1));
    if (within.width <= 0 || within.height <= 0) return;
    await _sample({'area': [within.left, within.top, within.right, within.bottom]});
  }

  Future<void> _sample(Json where) async {
    final doc = _doc, engine = _engine, what = picking;
    if (doc == null || engine == null || what == null) return;
    final edit = doc.edit;
    final preview = doc.preview;
    final edge = preview != null
        ? (preview.width > preview.height ? preview.width : preview.height)
        : (doc.previewEdge > 0 ? doc.previewEdge : 1600);
    // The shown develop's request, as the scene it samples.
    final request = {
      ...renderRequest(
        catalogue: editor.catalogue,
        handle: doc.handle,
        edit: edit,
        stock: editor.stockById(edit['stock'] as String?),
        maxEdge: edge,
      ),
      ...editor.renderOptions(doc),
      'original': true,
    };
    try {
      final isDensityPick = what == 'dMin' || what == 'dMax';
      if (isDensityPick) {
        final answer = await engine.call('negativeSampleDensity', {'render': request, ...where});
        final rawDensity = answer.json['density'];
        if (rawDensity is! num || !rawDensity.isFinite) {
          throw StateError('Could not read negative density at that point.');
        }
        final density = rawDensity.toDouble();
        if (picking != what || editor.active != doc || !identical(doc.edit, edit)) return;
        picking = null;
        if (what == 'dMin') {
          final lo = density.clamp(dMinMin, dMinMax);
          final hi = (dMaxOf(negative) ?? autoDMax)
              .clamp(math.max(dMaxMin, lo + densityWindowMinSpan), dMaxMax);
          read({'dMin': lo, 'dMax': hi});
        } else {
          final hi = density.clamp(dMaxMin, dMaxMax);
          final lo = (dMinOf(negative) ?? autoDMin)
              .clamp(dMinMin, math.min(dMinMax, hi - densityWindowMinSpan));
          read({'dMin': lo, 'dMax': hi});
        }
        return;
      }
      final isNeutralPick = what == 'neutral' || what == 'shadowNeutral';
      final answer = await engine.call(
          isNeutralPick ? 'negativeSampleNeutral' : 'negativeSampleFilmBase',
          {'render': request, ...where});
      final sampled = [for (final v in answer.value as List) (v as num).toDouble()];
      // The photograph or its edit moved on while the engine looked.
      if (picking != what || editor.active != doc || !identical(doc.edit, edit)) return;
      if (what == 'border' &&
          borderAnchorOf(negative) == 'backlight' &&
          sampled.length == 3 &&
          sampled.every((v) => v >= 0.995)) {
        editor
          ..error = 'Backlight sample is sensor-clipped in all channels. Pick a non-saturated lamp area or switch to Clear Film.'
          ..notify();
        return;
      }
      final wasBase = _pickingBase;
      picking = null;
      // A neutral picked on a frame is the frame's own: a frame balanced on its roll is
      // balanced on itself from here, still with its roll's contrast.
      read({
        what == 'borderArea' ? 'border' : what: sampled,
        if (isNeutralPick && balanceOf(negative) == 'roll') 'balance': 'frame',
      });
      if (wasBase) editor.renderer?.schedule();
    } catch (e) {
      if (editor.active == doc) {
        editor
          ..error = '$e'
          ..notify();
      }
    }
  }

  // ── Picture area ────────────────────────────────────────────────────────────────────────

  /// Whether the picture area is being picked: the viewer shows the whole frame with the
  /// area's four corners over it, each dragged on its own, as the crop tool shows a crop.
  bool selectingArea = false;
  PhotoDocument? _areaDoc;

  /// The picture area picked on the shown negative, where it is one its frame can be read on
  /// (`WebNativeEdit.Negative.pictureArea`): four corners of the oriented frame, top left
  /// first, turning the same way round.
  List<Offset>? get pickedArea {
    final area = negative?['area'];
    if (area is! List || area.length != 4) return null;
    final points = cropPoints(area);
    return validCrop(points) ? points : null;
  }

  /// The area's corners as the overlay shows them: the picked ones, else where picking starts,
  /// the crop where the frame is cropped and the frame less a tenth at each edge where it is
  /// not, which is what a frame without an area measures.
  List<Offset> get areaPoints {
    final picked = pickedArea;
    if (picked != null) return picked;
    final crop = cropPoints(editor.edit['crop']);
    return isFullCrop(crop) || !validCrop(crop) ? rectangleCrop(.1, .1, .9, .9) : crop;
  }

  /// Select Picture Area, and Done: leaving keeps the corners as they stand.
  void toggleArea() {
    if (negative == null) return;
    if (selectingArea) return finishArea();
    if (editor.crop.showing) editor.crop.leave();
    if (editor.printTiming.activeTool) editor.printTiming.cancel();
    picking = null;
    selectingArea = true;
    _areaDoc = editor.active;
    if (editor.view.zoom != null) editor.setZoom(null);
    editor.notify();
    editor.renderer?.schedule();
  }

  /// Done, and Return: the corners on show are the picture area.
  void finishArea() {
    if (!selectingArea) return;
    if (negative != null && pickedArea == null) setArea(areaPoints);
    leaveArea();
  }

  /// Escape: the tool closes with the area as it was last set.
  void leaveArea() {
    if (!selectingArea) return;
    selectingArea = false;
    _areaDoc = null;
    editor.notify();
    editor.renderer?.schedule();
  }

  /// The corners the overlay was let go at, as one step.
  void setArea(List<Offset> corners) {
    if (validCrop(corners)) read({'area': cropJson(corners)});
  }

  /// Clear Picture Area: the frame measures the middle of its crop again.
  void clearArea() {
    if (negative?['area'] != null) read({'area': null});
  }

  /// Use on Every Frame of the Roll: the shown frame's picture area on each frame of its roll
  /// that is turned as it is, a holder showing every frame of a roll in one place. The shown
  /// frame is left as it is; the others take it in their histories (and closed phone-gallery roll
  /// frames keep it in their saved edits).
  void areaOnRoll() {
    final area = pickedArea, shown = editor.active;
    if (area == null || shown == null) return;
    final areaValue = cropJson(area);
    bool turnedAlike(Json a, Json b) =>
        ((a['rotation'] as num?) ?? 0) == ((b['rotation'] as num?) ?? 0) &&
        (a['flip'] == true) == (b['flip'] == true);
    for (final doc in rollFrames) {
      final before = doc.edit['negative'] as Json?;
      if (doc == shown || before == null || !turnedAlike(doc.edit, shown.edit)) continue;
      final h = doc.history;
      h.past.add(h.present);
      h.future.clear();
      h.present = copyEdit(h.present)..['negative'] = {...before, 'area': areaValue};
      h.group = null;
      editor.keptEdits.keep(doc);
    }
    final shownReading = ((shown.edit['negative'] as Map?)?['reading'] as num?)?.toInt() ?? 2;
    for (final entry in _closedGalleryRollEntries) {
      final identity = entry.identity;
      if (identity == null) continue;
      final start = editor.keptEdits.startingEdit(identity, entry.stock ?? shown.edit['stock'] as String?);
      final edit = start.saved
          ? copyEdit(start.edit)
          : startingEdit(start.edit, {'reading': shownReading}, null);
      final before = edit['negative'] as Json?;
      if (before == null || !turnedAlike(edit, shown.edit)) continue;
      edit['negative'] = {...before, 'area': areaValue};
      editor.keptEdits.keepEdit(identity, edit);
      editor.gallery.markEntryEdited(entry, edit);
    }
    editor.notify();
  }

  /// Sets `change` on the film camera's lens (`filmLensOf`), as one step while a slider named by
  /// `group` moves.
  void setFilmLens(Json change, {String? group}) {
    final current = negative;
    if (current == null) return;
    final next = {
      'negative': {
        ...current,
        'filmLens': {...filmLensOf(current), ...change},
      },
    };
    group == null
        ? editor.change(next)
        : editor.patch(next, group: 'negative-filmLens-$group');
  }

  /// Use on Whole Roll: the shown frame's film camera lens on each other frame of its roll.
  void filmLensOnRoll() {
    final lens = negative?['filmLens'];
    if (lens == null) return;
    final wanted = jsonEncode(lens);
    _changeRoll(rollOf(editor.active?.path), (edit) {
      final before = edit['negative'] as Json;
      if (jsonEncode(before['filmLens']) == wanted) return null;
      return copyEdit(edit)..['negative'] = {...before, 'filmLens': jsonDecode(wanted)};
    });
  }

  /// Whether the Negative panel's film is the whole roll's or the shown frame's alone: a way
  /// of working, kept while the editor is open.
  bool filmOnWholeRoll = false;

  /// This Frame or Whole Roll, in the Negative panel. Whole Roll puts the shown frame's film on
  /// each other frame of its roll, and so does every film chosen after it.
  void setFilmOnWholeRoll(bool whole) {
    filmOnWholeRoll = whole;
    if (whole) filmOnRoll();
    editor.notify();
  }

  /// The shown frame's film on each other frame of its roll that is read as another.
  void filmOnRoll() {
    if (negative == null) return;
    final stock = editor.edit['stock'] as String?, film = editor.stockById(stock);
    _changeRoll(rollOf(editor.active?.path), (edit) {
      if (edit['stock'] == stock) return null;
      return copyEdit(edit)
        ..['stock'] = stock
        ..['medium'] = mediumOnFilm(edit, film);
    });
  }

  /// Whether Scan Setup is the whole roll's or the shown frame's alone.
  bool setupOnWholeRoll = false;

  /// This Frame or Whole Roll, in Scan Setup. Whole Roll puts what took the shown frame's scan,
  /// the light behind it and its light frame on each other frame of its roll read the same way,
  /// and so does every change to them after it.
  void setSetupOnWholeRoll(bool whole) {
    setupOnWholeRoll = whole;
    if (whole) setupOnRoll();
    editor.notify();
  }

  void setupOnRoll() {
    final current = negative;
    if (current == null) return;
    final from = Json.of(current);
    _changeRoll(rollOf(editor.active?.path), (edit) {
      final after = withScanSetup(edit['negative'] as Json, from);
      return after == null ? null : (copyEdit(edit)..['negative'] = after);
    });
  }

  /// A change to Scan Setup: the shown frame's, and the roll's while it is the whole roll's.
  void readSetup(Json change) {
    read(change);
    if (setupOnWholeRoll) setupOnRoll();
  }

  /// The develops of the shown picture while its area is picked: the whole frame, cropless, as
  /// the crop tool shows it, so the corners lie where the scan shows them.
  Json _areaOptions(PhotoDocument doc) {
    final uncroppedBase = _pickingBase && doc == _doc;
    if ((!selectingArea || doc != _areaDoc) && !uncroppedBase) {
      return const <String, dynamic>{};
    }
    return {
      'cropMode': true,
      if (uncroppedBase) 'original': true,
      'edit': copyEdit(doc.edit)
        ..['crop'] = fullCrop()
        ..['ratio'] = 'free',
    };
  }

  // ── Light frames ────────────────────────────────────────────────────────────────────────

  List<Json>? _lightFrames;
  bool _loadingLights = false;

  /// Whether the host keeps light frames: one with a file system does, a browser does not.
  bool get keepsLightFrames => _engine?.opensPaths == true;

  /// The light frames the host keeps: as the scan opened with them, then as they change.
  List<Json> get lightFrames {
    if (_lightFrames == null && !_loadingLights) _loadLightFrames();
    return _lightFrames ??
        ((_doc?.negativeScan?['lightFrames'] as List?) ?? const []).cast<Json>();
  }

  Future<void> _loadLightFrames() async {
    final engine = _engine;
    if (engine == null || !keepsLightFrames) return;
    _loadingLights = true;
    try {
      final answer = await engine.call('negativeLightFrames');
      _lightFrames = [for (final f in (answer.value as List?) ?? const []) (f as Map).cast()];
      editor.notify();
    } catch (_) {
      // The list the scan opened with stands.
    } finally {
      _loadingLights = false;
    }
  }

  /// Add Light Frame…: a photograph of the bare light source, which evens out this scan's light.
  Future<void> chooseLightFrame() async {
    final all = await chooseFiles([fileType('Light frames', negativeExtensions)],
        android: const ['image/*']);
    if (all.isEmpty) return;
    final chosen = all.first;
    await addLightFrame(PhotoFile(chosen.name,
        path: kIsWeb ? null : chosen.path, read: chosen.readAsBytes));
  }

  Future<void> addLightFrame(PhotoFile file) async {
    final engine = _engine;
    if (engine == null || negative == null) return;
    try {
      final answer = engine.opensPaths && file.path != null
          ? await engine.call('negativeAddLightFrame', {'path': file.path})
          : await engine.call(
              'negativeAddLightFrame', {'name': file.name}, await file.read!());
      await _loadLightFrames();
      readSetup({'lightFrame': answer.json['id']});
    } catch (e) {
      editor
        ..error = '$e'
        ..notify();
    }
  }

  Future<void> removeLightFrame() async {
    final engine = _engine, id = negative?['lightFrame'];
    if (engine == null || id == null) return;
    await engine.call('negativeRemoveLightFrame', {'id': id});
    await _loadLightFrames();
    readSetup({'lightFrame': null});
  }

  // ── The roll ────────────────────────────────────────────────────────────────────────────

  /// The strip's negatives on the shown frame's roll (its folder), the shown one among them.
  List<PhotoDocument> get rollFrames {
    final docs = editor.documents;
    if (negative == null) return const [];
    return [
      for (final i in rollIndices([for (final d in docs) d.path],
          [for (final d in docs) d.negativeScan != null], editor.activeIndex))
        docs[i],
    ];
  }

  /// The frames of the shown frame's roll that wait in the strip to be opened.
  List<StripItem> get _waitingRollFrames =>
      negative == null ? const [] : [for (final i in editor.strip.items) if (i.waiting && i.negative) i];

  /// How many frames the shown frame's roll has in the strip, open or waiting to be opened.
  int get rollSize => rollFrames.length + _waitingRollFrames.length;

  /// Closed phone-gallery frames on the shown frame's roll (not currently open in the strip).
  List<GalleryEntry> get _closedGalleryRollEntries {
    if (negative == null) return const [];
    final entries = editor.gallery.rollEntriesOf(editor.active);
    if (entries.isEmpty) return const [];
    final open = rollFrames;
    return [
      for (final e in entries)
        if (!open.any((d) => editor.gallery.entryOf(d) == e || d.path == editor.gallery.pathOf(e)))
          e,
    ];
  }

  /// Total frames on the shown frame's roll, including closed frames in the phone gallery.
  int get rollFrameCount => negative == null ? 0 : rollSize + _closedGalleryRollEntries.length;

  /// Measure Roll's progress, null while it is not measuring.
  RollProgress? measuring;
  bool _cancelMeasure = false;

  /// The edge each frame develops at to be measured.
  static const _measureEdge = 480;

  /// Develops each frame small for what it measures, and keeps what the roll's frames share
  /// with every frame's edit: the shown one as an undoable change, the others in their
  /// histories, and frames waiting in the strip or closed in the phone gallery in their kept
  /// edits. `quiet` measures the open frames only, and says nothing of a roll that could not be
  /// measured, which leaves each frame on its own.
  Future<void> measureRoll({bool quiet = false}) async {
    final docs = rollFrames;
    final waiting = quiet ? const <StripItem>[] : _waitingRollFrames;
    final closed = _closedGalleryRollEntries;
    final total = docs.length + waiting.length + closed.length;
    if (total < 2 || measuring != null) return;
    _cancelMeasure = false;
    measuring = RollProgress(0, total);
    editor.notify();
    try {
      final measures = <Map?>[];
      final resolvedClosed = <({GalleryEntry entry, String? identity, Json? edit})>[];
      String? failure;
      var done = 0;
      for (final doc in docs) {
        if (_cancelMeasure) return;
        if (doc.edit['negative'] != null) {
          try {
            measures.add(await _measure(doc));
          } catch (e) {
            failure ??= '${doc.name}: $e';
            measures.add(null);
          }
        }
        done++;
        measuring = RollProgress(done, total);
        editor.notify();
      }
      for (final item in waiting) {
        if (_cancelMeasure) return;
        try {
          final frame = await editor.strip.frames.read(item.path);
          final handle = frame?.handle;
          measures.add(handle == null ? null : await _measureHandle(handle, frame!.edit));
        } catch (e) {
          failure ??= '${item.name}: $e';
          measures.add(null);
        }
        done++;
        measuring = RollProgress(done, total);
        editor.notify();
      }
      for (final entry in closed) {
        if (_cancelMeasure) return;
        try {
          final measured = await _measureGalleryEntry(entry);
          measures.add(measured.measure);
          resolvedClosed.add((entry: entry, identity: measured.identity, edit: measured.edit));
        } catch (e) {
          failure ??= '${entry.name}: $e';
          measures.add(null);
          resolvedClosed.add((entry: entry, identity: entry.identity, edit: null));
        }
        done++;
        measuring = RollProgress(done, total);
        editor.notify();
      }
      if (_cancelMeasure) return;
      final roll = rollBalance(measures);
      if (roll == null) {
        if (quiet) return;
        // A frame that could not be developed says why; otherwise the frames were too thin.
        editor.error = failure != null
            ? 'The roll could not be measured. $failure'
            : 'Fewer than two frames of this roll show highlights to balance on. Crop away the '
                'holder, or measure a roll with more frames.';
        return;
      }
      _applyRoll(rollOf(docs.isNotEmpty ? docs.first.path : editor.active?.path), roll);
      _applyRollToGallery(resolvedClosed, roll);
    } finally {
      measuring = null;
      editor.notify();
    }
  }

  void cancelMeasure() => _cancelMeasure = true;

  /// What a frame measures for its roll, from a small develop of it (`negativeMeasure`): its
  /// densest end, its average, its clear film and the rises across its tonal steps.
  Future<Map?> _measure(PhotoDocument doc) => _measureHandle(doc.handle, doc.edit);

  Future<Map?> _measureHandle(int handle, Json edit) async {
    final request = {
      ...renderRequest(
        catalogue: editor.catalogue,
        handle: handle,
        edit: thumbnailEdit(edit, edit['stock'] as String?),
        stock: editor.stockById(edit['stock'] as String?),
        maxEdge: _measureEdge,
      ),
      'original': false,
    };
    // The renderer cancels the develop in progress for a newer edit; that is not this frame's.
    for (var attempt = 0;; attempt++) {
      try {
        final answer = await _engine!.call('render', request);
        return answer.json['negativeMeasure'] as Map?;
      } on FotufilmCancelled {
        if (attempt >= 4 || _cancelMeasure) rethrow;
      }
    }
  }

  /// Temporarily imports a closed gallery roll frame to measure it, then releases its engine handle.
  Future<({Map? measure, String? identity, Json? edit})> _measureGalleryEntry(GalleryEntry entry) async {
    final engine = _engine;
    if (engine == null || !engine.opensPaths || !editor.gallery.hasFile(entry)) {
      return (measure: null, identity: entry.identity, edit: null);
    }
    final path = editor.gallery.pathOf(entry);
    final imported = (await engine.call('importPath', {'path': path, 'negative': true})).json;
    final handle = (imported['handle'] as num).toInt();
    try {
      final identity = entry.identity ?? imported['identity'] as String?;
      final start = editor.keptEdits.startingEdit(identity, entry.stock ?? editor.edit['stock'] as String?);
      final edit = start.saved
          ? start.edit
          : startingEdit(start.edit, imported['negative'] as Json?, null);
      if (edit['negative'] == null) {
        return (measure: null, identity: identity, edit: edit);
      }
      final measure = await _measureHandle(handle, edit);
      return (measure: measure, identity: identity, edit: edit);
    } finally {
      await engine.call('release', {'handle': handle});
    }
  }

  /// Sets what the roll measured, or nothing, on every frame of `roll`.
  void _applyRoll(String? roll, Json? measured) => _changeRoll(roll, (edit) {
        final before = edit['negative'] as Json;
        if (jsonEncode(before['roll']) == jsonEncode(measured)) return null;
        return copyEdit(edit)..['negative'] = {...before, 'roll': measured};
      }, shown: true);

  /// Sets `roll` (or null) on closed phone-gallery frames via their kept edits.
  void _applyRollToGallery(
      List<({GalleryEntry entry, String? identity, Json? edit})> entries, Json? roll) {
    for (final item in entries) {
      final identity = item.identity ?? item.entry.identity;
      if (identity == null) continue;
      Json? base = item.edit;
      if (base == null) {
        final start = editor.keptEdits.startingEdit(
            identity, item.entry.stock ?? editor.edit['stock'] as String?);
        if (!start.saved) continue;
        base = start.edit;
      }
      final before = base['negative'] as Json?;
      if (before == null) continue;
      final updated = copyEdit(base)..['negative'] = {...before, 'roll': roll};
      editor.keptEdits.keepEdit(identity, updated);
      editor.gallery.markEntryEdited(item.entry, updated);
    }
  }

  /// Balance Every Frame Alone: every frame of the roll back on its own balance.
  void clearRoll() {
    if (rollFrames.isNotEmpty) _applyRoll(rollOf(editor.active?.path), null);
    final closed = _closedGalleryRollEntries;
    if (closed.isNotEmpty) {
      _applyRollToGallery(
        [for (final e in closed) (entry: e, identity: e.identity, edit: null)],
        null,
      );
    }
  }

  /// Clear Picked Neutral(s): the frame back on what it is balanced on without them, its roll once
  /// measured.
  void clearNeutral() => read({'neutral': null, 'shadowNeutral': null, 'balance': null});

  /// Clears only the shadow neutral while keeping the primary neutral.
  void clearShadowNeutral() => read({'shadowNeutral': null});

  /// Balance This Frame Alone.
  void unrollFrame() {
    if (negative?['roll'] != null) read({'roll': null});
  }

  // ── Show Negative ───────────────────────────────────────────────────────────────────────

  /// Whether the canvas develops the film's negative in place of the edit's output: a way of
  /// looking, not part of the edit.
  bool showNegative = false;

  bool get canShowNegativeNow =>
      _doc != null && canShowNegative(editor.edit, editor.selectedStock);

  void toggleShowNegative() {
    showNegative = !showNegative;
    editor.notify();
    editor.renderer?.schedule();
  }

  /// The shown picture's edit, on the negative medium while the negative is shown.
  Json _viewOptions(PhotoDocument doc) {
    if (!showNegative) return const {};
    final stock = editor.stockById(doc.edit['stock'] as String?);
    if (!canShowNegative(doc.edit, stock)) return const {};
    final viewed = negativeViewEdit(doc.edit, stock, true);
    final request = renderRequest(
        catalogue: editor.catalogue, handle: doc.handle, edit: viewed, stock: stock, maxEdge: null);
    return {'edit': viewed, 'profileRequest': request['profileRequest']};
  }
}
