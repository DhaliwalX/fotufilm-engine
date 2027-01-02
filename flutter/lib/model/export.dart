// Export and output on the desktop: one photograph to a file, every photograph into a folder
// (Export All), a camera RAW as itself (Export Original), the developed picture to the clipboard
// (Copy Photo), and a movie frame by frame (`exportVideo`). The engine develops, encodes and
// writes; the editor chooses where. On Android the system's save panel answers a document, not a
// path: the engine writes into the app's cache and the file is moved into the document.
//
// Where the engine runs exports beside its develops (the desktop), still exports wait in a
// queue and run one after another while the person keeps editing: each takes its photographs'
// edits as they were when it was asked for, and a photograph closed meanwhile stays loaded until
// its export is done. A movie, and every export in a browser, holds the editor until it is done.
import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show kIsWeb;

import '../app/environment.dart';
import '../engine/engine.dart';
import 'desk.dart' show photoCount;
import 'edit.dart';
import 'editor.dart';
import 'export_sizes.dart';
import 'file_types.dart';
import 'recent_exports.dart';

export 'export_sizes.dart';

/// The still formats the desktop engine may write, in the order the dialog lists them.
const exportTypeLabels = {
  'image/png': 'PNG',
  'image/tiff': 'TIFF · 16-bit',
  'image/jpeg': 'JPEG',
  'image/heic': 'HEIC',
  'image/avif': 'AVIF',
  'image/jxl': 'JPEG XL',
  exrType: 'OpenEXR · Linear HDR',
  'image/webp': 'WebP',
  dpxType: 'DPX · Cineon 10-bit',
};

/// OpenEXR extended-linear floating-point HDR master format.
const exrType = 'image/x-exr';

/// Still formats capable of full-headroom HDR output.
const hdrStillTypes = {
  'image/heic',
  'image/jpeg',
  'image/png',
  'image/avif',
  'image/jxl',
  exrType,
  'image/tiff',
};

/// Formats that carry an explicit PQ vs HLG HDR transfer function choice.
const hdrTransferStillTypes = {'image/png', 'image/avif', 'image/jxl'};

/// Formats that carry linear extended-range primaries (Rec.2020 vs Display P3).
const hdrLinearStillTypes = {exrType, 'image/tiff'};

/// A Cineon Log scan's format: 10-bit printing density for grading, offered only for an edit
/// whose output medium is Cineon Log (`ExportOptions.dpx`).
const dpxType = 'image/x-dpx';

/// Export Original's format: the camera RAW file itself.
const originalType = 'original';

/// The still formats written at 16 bits a channel.
const deepStillTypes = {'image/tiff', 'image/png'};

/// A colour space standard-range stills may be written in; `needs16Bits` keeps it to the formats
/// that hold it without banding.
typedef ExportColorSpace = ({String id, String label, bool needs16Bits});

/// The export sheet's names for each metadata policy.
const metadataLabels = {
  'preserve': 'Include Location',
  'preserveWithoutLocation': 'Capture Details',
  'strip': 'No Metadata',
};

const lossyTypes = {'image/jpeg', 'image/webp', 'image/heic', 'image/avif', 'image/jxl'};

/// A photograph's file name with no extension, safe for any file system (file-download.js).
String cleanName(String name) {
  final stem = name
      .replaceFirst(RegExp(r'\.[^.]+$'), '')
      .replaceAll(RegExp(r'[^\p{L}\p{N}_-]+', unicode: true), '-');
  final cut = stem.runes.length > 100 ? String.fromCharCodes(stem.runes.take(100)) : stem;
  return cut.isEmpty ? 'photo' : cut;
}

/// A still's file name: the photograph's, its film and its print medium.
String stillFilename(String name, Json edit, String type) {
  final stock = edit['stock'] as String?;
  final medium = edit['medium'] as String?;
  final ext = switch (type) {
    'image/jpeg' => 'jpg',
    exrType => 'exr',
    dpxType => 'dpx',
    _ => type.split('/').last,
  };
  return '${cleanName(name)}-${stock == null || stock.isEmpty ? 'normal' : stock}'
      '${medium == null || medium.isEmpty ? '' : '-$medium'}.$ext';
}

/// What the engine can write for this edit beyond the format list (`exportOptions`).
class ExportOptions {
  ExportOptions.fromJson(Json json)
      : metadata = (json['metadata'] as List?)?.cast<String>(),
        hdr = json['hdr'] == true,
        printHDREnabled = json['printHDREnabled'] == true,
        hdrFormats = ((json['hdrFormats'] as List?) ?? const []).cast<String>(),
        dpx = json['dpx'] == true,
        unavailable = ((json['unavailable'] as List?) ?? const []).cast<String>();

  /// The metadata policies; null hides the picker.
  final List<String>? metadata;

  /// Whether this edit can export full-headroom HDR.
  final bool hdr;

  /// Whether Print → HDR Output is enabled on this photo.
  final bool printHDREnabled;

  /// Still MIME types capable of HDR on this host.
  final List<String> hdrFormats;

  /// Whether the edit is a Cineon Log scan, which exports as DPX.
  final bool dpx;

  /// The size ids past the developer's memory limit at this photo quality.
  final List<String> unavailable;
}

/// A still export queued or running in the background.
class ExportJob {
  ExportJob._(this.title, this.handles, this._work);

  /// What it writes: a file's name, or how many photos.
  final String title;

  /// The photographs it develops, kept loaded until it is done.
  final List<int> handles;
  final Future<SavedExport?> Function(EngineConnection engine, ExportJob job) _work;
  final _done = Completer<SavedExport?>();

  bool running = false;

  /// What it is doing now, and how far it is (0 to 1; null while unknown).
  String? detail;
  double? progress;

  /// The step that is taking its time, where there is one to name.
  String? step;
}

/// What an export just saved, for the notice: one file, or `count` files in `directory`.
class SavedExport {
  const SavedExport(
      {required this.filename,
      required this.path,
      this.count,
      this.directory,
      this.to,
      this.sent = false});
  final String filename, path;
  final int? count;
  final String? directory;

  /// The app a photograph was saved back to (round_trip.dart), which the notice names.
  final String? to;

  /// Written for another app ([ExportTool.exportTo]), so not one of the recent exports.
  final bool sent;
}

class ExportTool {
  ExportTool(this.editor);
  final EditorModel editor;

  // The dialog's choices, kept while the editor is open.
  String type = 'image/png';
  String size = 'full';
  int quality = 95;
  String metadata = 'preserveWithoutLocation';

  /// A movie's format, one of [videoTypes].
  String videoFormat = 'mp4';

  /// The engine's answer for the shown photograph; null while unknown.
  ExportOptions? options;

  /// The last export saved, until it is dismissed.
  SavedExport? saved;

  /// The last exports, which the arrow beside Export lists.
  late final recent = RecentExports(editor.settings);

  /// The still exports in the background, the running one first.
  final List<ExportJob> jobs = [];

  /// Whether a background export is queued or running.
  bool get busy => jobs.isNotEmpty;

  /// How many queued or running exports need each photograph, by handle.
  final Map<int, int> _needed = {};

  /// Photographs closed while an export still needed them, let go when it is done.
  final Set<int> _closed = {};
  bool _pumping = false;

  /// A folder every export goes to without asking: for scripted checks.
  String? fixedDirectory = environment('FOTUFILM_EXPORT_DIR');

  EngineConnection? get _engine => editor.engine;
  Map<String, dynamic> get _capabilities => _engine?.capabilities ?? const {};
  AppSettings get _settings => editor.settings;

  // ── What may be offered ───────────────────────────────────────────────────────────────────

  /// The formats the engine's encoder writes, (id, label).
  List<(String, String)> get types {
    final offered = (_capabilities['imageExportTypes'] as List?)?.cast<String>() ?? const [];
    return [
      for (final MapEntry(:key, :value) in exportTypeLabels.entries)
        if ((offered.isEmpty || offered.contains(key)) && (key != dpxType || options?.dpx == true))
          (key, value),
    ];
  }

  /// How many photographs Export All would write; 0 where the engine has no Export All. Movies
  /// export one at a time, so it leaves them out.
  int get batchCount => _capabilities['batchExport'] == true ? _batch.length : 0;

  /// Whether Export All writes the photos chosen in the strip rather than all it shows.
  bool get batchChosen => editor.selection.chosenItems.length > 1;

  /// The photos Export All writes: those chosen in the strip, waiting ones among them where the
  /// engine reads them from their files, or every open one it shows.
  List<StripItem> get _batch {
    final chosen = batchChosen;
    bool written(StripItem item) => item.doc != null
        ? !item.doc!.isMovie
        : chosen && editor.strip.frames.exports(item);
    return (chosen ? editor.selection.chosenItems : editor.strip.items).where(written).toList();
  }

  /// What an export of `files` writes (the photos chosen in the library): each still, an open
  /// one as its photograph and any other from its file, where the engine has Export All and
  /// reads files by their paths.
  List<StripItem> _filesBatch(List<PhotoFile> files) {
    if (_capabilities['batchExport'] != true) return const [];
    final open = {for (final d in editor.documents) d.path: d};
    final batch = <StripItem>[];
    for (final file in files) {
      final path = file.path;
      if (path == null) continue;
      final item = StripItem(path, doc: open[path], negative: file.negative);
      if (item.doc != null ? !item.doc!.isMovie : editor.strip.frames.exports(item)) batch.add(item);
    }
    return batch;
  }

  /// How many of `files` an export of them would write.
  int filesCount(List<PhotoFile> files) => _filesBatch(files).length;

  /// Whether a HEIC across photographs may carry HDR, for those whose film delivers it.
  bool get batchHDR => _capabilities['hdrExport'] == true;

  /// A camera RAW opened from a file can be exported as itself.
  bool originalAvailable(PhotoDocument doc) => doc.raw && (_engine?.opensPaths ?? false);

  bool get canCopy =>
      _capabilities['copyImage'] == true && editor.active != null && !editor.active!.isMovie;

  /// HDR still export, kept as the app's Photo HDR setting; automatically enabled when Print HDR
  /// is active on the current photo unless overridden.
  bool? _photoHdrOverride;
  bool get hdr => _settings.get<bool>('photoHDR') == true;
  set hdr(bool value) {
    _photoHdrOverride = value;
    _settings.set('photoHDR', value);
    editor.notify();
  }

  /// Resolved HDR flag for the current still export dialog / action.
  bool effectivePhotoHDR({required bool batch}) {
    if (type == exrType) return true;
    if (!hdrStillTypes.contains(type)) return false;
    if (batch) return hdr;
    return _photoHdrOverride ?? (options?.printHDREnabled == true || editor.printHdrEnabled || hdr);
  }

  String get photoHDRTransfer => _settings.get<String>('photoHDRTransfer') ?? 'pq';
  set photoHDRTransfer(String value) {
    _settings.set('photoHDRTransfer', value);
    editor.notify();
  }

  int get exrDepth => _settings.get<int>('exrDepth') ?? 16;
  set exrDepth(int value) {
    _settings.set('exrDepth', value);
    editor.notify();
  }

  String get hdrGamut => _settings.get<String>('hdrGamut') ?? 'rec2020';
  set hdrGamut(String value) {
    _settings.set('hdrGamut', value);
    editor.notify();
  }

  /// The colour spaces the engine writes stills in; none where it only has its own (a browser).
  List<ExportColorSpace> get colorSpaces => [
        for (final s in ((_capabilities['exportColorSpaces'] as List?) ?? const []).cast<Map>())
          (
            id: s['id'] as String,
            label: s['label'] as String,
            needs16Bits: s['needs16Bits'] == true,
          ),
      ];

  /// Those a file of `type` can hold.
  List<ExportColorSpace> colorSpacesFor(String type) =>
      [for (final s in colorSpaces) if (!s.needs16Bits || deepStillTypes.contains(type)) s];

  /// Color Space, the app's setting: the Print panel's and the export dialog's one choice.
  String get colorSpace => _settings.get<String>('photoColorSpace') ?? _displayP3;
  set colorSpace(String value) {
    _settings.set('photoColorSpace', value);
    editor.notify();
  }

  static const _displayP3 = 'display-p3';

  /// The space a file of `type` is written in: the one chosen, or Display P3 where the file
  /// cannot hold it.
  String colorSpaceFor(String type) =>
      colorSpacesFor(type).any((s) => s.id == colorSpace) ? colorSpace : _displayP3;

  /// The name of the space a file of `type` is written in.
  String colorSpaceLabel(String type) =>
      colorSpaces.where((s) => s.id == colorSpaceFor(type)).firstOrNull?.label ?? 'Display P3';

  String get videoHDRTransfer => _settings.get<String>('videoHDRTransfer') ?? 'pq';
  set videoHDRTransfer(String value) {
    _settings.set('videoHDRTransfer', value);
    editor.notify();
  }

  /// Resolved HDR flag for video exports: follows Print HDR when active or the Video HDR toggle.
  bool get effectiveVideoHDR => _videoHdrOverride ?? (editor.printHdrEnabled || videoHDR);
  bool? _videoHdrOverride;

  String get photoQuality => _settings.get<String>('photoQuality') ?? 'accurate';

  /// The settings of the last photo, or movie, exported, offered back (Use Last Export
  /// Settings).
  Json? get last =>
      _settings.get<Map>(_movie ? 'lastVideoExport' : 'lastPhotoExport')?.cast<String, dynamic>();

  /// The settings the dialog shows now, as `last` keeps them.
  Json get current => _movie
      ? {
          'format': videoFormat,
          'quality': 'high',
          'bitrate': videoBitrate,
          'frameRate': videoFrameRate,
          if (videoProcessingOffered) 'processing': videoProcessing,
          'size': size,
        }
      : {'type': type, 'size': size, 'quality': quality, 'metadata': metadata};

  // ── Movies ────────────────────────────────────────────────────────────────────────────────

  bool get _movie => editor.active?.isMovie == true;

  /// The movie formats the engine's platform writes: `{id, label, extension, type, quality,
  /// bits, colorSpace, hdr}`.
  List<Json> get videoTypes => _capabilities['video'] == true
      ? ((_capabilities['videoExportTypes'] as List?) ?? const []).cast<Json>()
      : const [];

  /// The chosen format, or the first offered when the chosen one is not.
  Json? get videoType =>
      videoTypes.where((t) => t['id'] == videoFormat).firstOrNull ?? videoTypes.firstOrNull;

  /// Video File Size's choices, `{id, label}`, and the frame rates an export may retime to.
  List<Json> get videoBitrates =>
      ((_capabilities['videoBitrates'] as List?) ?? const []).cast<Json>();
  List<int> get videoFrameRates => [
        for (final rate in (_capabilities['videoFrameRates'] as List?) ?? const [])
          (rate as num).toInt(),
      ];

  /// Whether Video Quality (Full or Fast) is offered.
  bool get videoProcessingOffered => _capabilities['videoProcessing'] == true;

  /// HDR movies, Video File Size and Video Quality: the app's settings.
  bool get videoHDR => _settings.get<bool>('videoHDR') == true;
  set videoHDR(bool value) {
    _videoHdrOverride = value;
    _settings.set('videoHDR', value);
    editor.notify();
  }

  String get videoBitrate => _settings.get<String>('videoBitrate') ?? 'automatic';
  set videoBitrate(String value) {
    _settings.set('videoBitrate', value);
    editor.notify();
  }

  String get videoProcessing => _settings.get<String>('videoProcessing') ?? 'full';
  set videoProcessing(String value) {
    _settings.set('videoProcessing', value);
    editor.notify();
  }

  /// The clip's cadence, kept with its edit as the Mac app keeps it: choosing a rate here sets it.
  int? get videoFrameRate => (videoSettings(editor.edit)['frameRate'] as num?)?.toInt();
  set videoFrameRate(int? rate) =>
      editor.change({'video': {...videoSettings(editor.edit), 'frameRate': rate}});

  // ── Sizes ─────────────────────────────────────────────────────────────────────────────────

  /// The cropped picture of `doc`, upright, which export sizes are measured on.
  PixelSize cropSize(PhotoDocument doc) {
    final turned = ((doc.edit['rotation'] as num?) ?? 0).toInt().isOdd;
    final (w, h) = turned ? (doc.height, doc.width) : (doc.width, doc.height);
    final crop = doc.edit['crop'];
    return crop is List && crop.length == 4 ? outputSize(crop, w, h) : (width: w, height: h);
  }

  List<ExportSize> sizes({required bool batch}) {
    final doc = editor.active;
    return batch || doc == null
        ? batchExportSizeOptions()
        : exportSizeOptions(cropSize(doc), video: doc.isMovie);
  }

  /// The sizes past the memory limit; Export All reduces each photograph as it needs instead.
  List<String> unavailable({required bool batch}) =>
      batch || _movie ? const [] : options?.unavailable ?? const [];

  /// The size an export uses: the one chosen where it is offered, else the full picture, and
  /// the largest that fits in place of one that does not, as the Mac app selects.
  String sizeId({required bool batch}) {
    final offered = sizes(batch: batch);
    final blocked = unavailable(batch: batch);
    final chosen = offered.any((s) => s.id == size) ? size : 'full';
    if (!blocked.contains(chosen)) return chosen;
    return offered.where((s) => !blocked.contains(s.id)).firstOrNull?.id ?? chosen;
  }

  /// What the chosen size delivers of the shown photograph.
  PixelSize delivered(PhotoDocument doc) {
    final crop = cropSize(doc);
    final edge = exportMaxEdge(sizeId(batch: false), crop);
    final pixels = edge == null ? crop : exportPixels(edge, crop);
    // A movie in whole pairs of pixels.
    return doc.isMovie ? evenSize(pixels) : pixels;
  }

  // ── Requests ──────────────────────────────────────────────────────────────────────────────

  /// A photograph's render request as an export sends it: the finished picture, framed where its
  /// print frame says.
  Json _request(PhotoDocument doc, {int? maxEdge}) {
    // A movie is never framed.
    final frame = doc.isMovie ? null : editor.renderOptions(doc)['printFrame'];
    return {
      ...renderRequest(
        catalogue: editor.catalogue,
        handle: doc.handle,
        edit: doc.edit,
        stock: editor.stockById(doc.edit['stock'] as String?),
        maxEdge: maxEdge,
      ),
      'printFrame': ?frame,
    };
  }

  /// Asks what the engine can write for the shown photograph.
  Future<void> loadOptions() async {
    final doc = editor.active, engine = _engine;
    if (doc == null || engine == null || types.isEmpty || doc.isMovie) return;
    final edit = doc.edit;
    try {
      final answer = await engine.call('exportOptions', {
        ..._request(doc, maxEdge: 1024),
        'sizes': [
          for (final s in sizes(batch: false))
            if (s.pixels case final pixels?)
              {'id': s.id, 'width': pixels.width, 'height': pixels.height},
        ],
        'photoQuality': photoQuality,
      });
      if (editor.active != doc || !identical(doc.edit, edit)) return;
      options = ExportOptions.fromJson(answer.json);
      _photoHdrOverride = null;
      _videoHdrOverride = null;
    } catch (_) {
      options = null;
    }
    editor.notify();
  }

  // ── Exports ───────────────────────────────────────────────────────────────────────────────

  /// Runs an export: the editor waits and the renderer leaves the engine's work alone, so that
  /// a develop the view asks for does not cancel it. Cancelling is not a failure.
  Future<T?> _run<T>(String status, Future<T> Function() body) async {
    if (editor.exporting) return null;
    editor
      ..exporting = true
      ..error = null
      ..status = status;
    editor.renderer?.holdCancel = true;
    editor.notify();
    try {
      return await body();
    } on FotufilmCancelled {
      return null;
    } catch (e) {
      editor.error = '$e';
      return null;
    } finally {
      editor
        ..exporting = false
        ..status = null;
      editor.renderer?.holdCancel = false;
      editor.notify();
    }
  }

  static const _preparing = 'Reading the chosen photos';

  void _setStatus(String status) {
    editor.status = status;
    editor.notify();
  }

  /// Runs a still export: in the background where the engine allows it, `onStarted` hearing
  /// once it is queued; otherwise as [_run] does, the editor waiting.
  Future<SavedExport?> _queue(String title, List<int> handles,
      Future<SavedExport?> Function(EngineConnection engine, ExportJob job) work,
      {void Function()? onStarted}) async {
    final engine = _engine;
    if (engine == null) return null;
    // Another export's notice is not about this one.
    saved = null;
    final job = ExportJob._(title, handles, work);
    if (!engine.exportsInBackground) {
      return _run<SavedExport?>(title, () async {
        final saved = await work(engine, job);
        return saved == null ? null : _show(saved);
      });
    }
    for (final handle in handles) {
      _needed[handle] = (_needed[handle] ?? 0) + 1;
    }
    jobs.add(job);
    editor.notify();
    onStarted?.call();
    unawaited(_pump());
    return job._done.future;
  }

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    while (jobs.isNotEmpty) {
      final job = jobs.first..running = true;
      editor.notify();
      SavedExport? saved;
      try {
        saved = await job._work(_engine!, job);
        if (saved != null) _show(saved);
      } on FotufilmCancelled {
        // Stopped by Cancel; what Export All already wrote stays.
      } catch (e) {
        editor.showError('$e');
      }
      jobs.remove(job);
      _letGo(job);
      job._done.complete(saved);
      editor.notify();
    }
    _pumping = false;
  }

  /// What the engine says of a portrait's lens blur while an export renders it.
  static String? _lensBlurStep(Object? finish) => switch (finish) {
        'detail' => 'Rendering the lens blur in more detail than the preview',
        'smooth' => 'Rendering the lens blur more smoothly than the preview',
        'plain' => 'Rendering the lens blur',
        _ => null,
      };

  /// A queued or running export's progress, in the editor's status where it waits.
  void _report(ExportJob job, String detail, {double? progress, Object? lensBlur}) {
    job
      ..detail = detail
      ..progress = progress
      ..step = _lensBlurStep(lensBlur);
    if (!(_engine?.exportsInBackground ?? false)) editor.status = job.step ?? detail;
    editor.notify();
  }

  /// Stops a background export: the running one at its next develop, a waiting one before it
  /// starts.
  void cancelJob(ExportJob job) {
    if (job.running) {
      _engine?.cancelBackground();
    } else if (jobs.remove(job)) {
      _letGo(job);
      job._done.complete(null);
      editor.notify();
    }
  }

  /// Whether an export still needs the photograph of `handle`.
  bool needs(int handle) => _needed.containsKey(handle);

  /// A photograph closed while an export needs it: let go when that export is done.
  void releaseAfter(int handle) => _closed.add(handle);

  void _letGo(ExportJob job) {
    for (final handle in job.handles) {
      final left = (_needed[handle] ?? 1) - 1;
      if (left > 0) {
        _needed[handle] = left;
        continue;
      }
      _needed.remove(handle);
      if (_closed.remove(handle)) _engine?.call('release', {'handle': handle});
    }
  }

  void _remember({required bool batch}) => _settings.set('lastPhotoExport', {
        'type': type,
        'size': sizeId(batch: batch),
        'quality': quality,
        'metadata': metadata,
      });

  SavedExport _show(SavedExport export) {
    saved = export;
    if (!export.sent) recent.add(export.path, count: export.count);
    editor.notify();
    return export;
  }

  void dismissSaved() {
    saved = null;
    editor.notify();
  }

  /// The shown photograph, at the chosen size and format, where the save panel says (or to
  /// `path`). Answers what was saved, or null when nothing was.
  Future<SavedExport?> exportPhoto({String? path, void Function()? onStarted}) async {
    final doc = editor.active, engine = _engine;
    if (doc == null || engine == null || editor.exporting) return null;
    if (doc.isMovie) return exportMovie(path: path);
    if (type == originalType) return exportOriginal(path: path, onStarted: onStarted);
    final filename = stillFilename(doc.name, doc.edit, type);
    final destination = path == null ? await _chooseFile(filename, type) : SaveLocation(path);
    if (destination == null) return null;
    final request = {
      ..._request(doc, maxEdge: exportMaxEdge(sizeId(batch: false), cropSize(doc))),
      'type': type,
      'quality': quality / 100,
      'metadata': metadata,
      'hdr': effectivePhotoHDR(batch: false),
      'hdrTransfer': photoHDRTransfer,
      'exrDepth': exrDepth,
      'hdrGamut': hdrGamut,
      'colorSpace': colorSpaceFor(type),
      'photoQuality': photoQuality,
      'filename': filename,
      'path': destination.path,
    };
    _remember(batch: false);
    return _queue(filename, [doc.handle], (engine, job) async {
      _report(job, 'Exporting $filename');
      final (answer, name) =
          await _written(destination, () => engine.callInBackground('export', request,
              (progress) => _report(job, 'Exporting $filename', lensBlur: progress['lensBlur'])));
      editor.library.noteExported(doc.path);
      return SavedExport(
          filename: name ?? answer.json['filename'] as String? ?? filename,
          path: answer.json['path'] as String? ?? destination.path);
    }, onStarted: onStarted);
  }

  /// A photograph written to `path` with no panel, as it goes back to the app that sent it
  /// (round_trip.dart): at full size, or no longer than `maxEdge` for the picture that app's
  /// panel shows (panel_session.dart). `finish` runs once the engine has written the file and
  /// answers where it ended up; `discard` runs when it was not written. A panel's picture stays in
  /// Display P3, and a finished file takes the chosen `colorSpace`.
  Future<SavedExport?> exportTo(PhotoDocument doc, String path,
      {required String type,
      required String metadata,
      required String title,
      String? to,
      int? maxEdge,
      int? quality,
      String colorSpace = _displayP3,
      Future<String> Function()? finish,
      Future<void> Function()? discard}) async {
    if (_engine == null || doc.isMovie) {
      await discard?.call();
      return null;
    }
    final clampedQuality = (quality ?? this.quality).clamp(1, 100);
    final request = {
      ..._request(doc, maxEdge: maxEdge),
      'type': type,
      'quality': clampedQuality / 100,
      'metadata': metadata,
      'hdr': false,
      'colorSpace': colorSpace,
      'photoQuality': photoQuality,
      'filename': path.split('/').last,
      'path': path,
    };
    var finished = false;
    try {
      final saved = await _queue(title, [doc.handle], (engine, job) async {
        _report(job, title);
        await engine.callInBackground('export', request,
            (progress) => _report(job, title, lensBlur: progress['lensBlur']));
        final kept = await finish?.call() ?? path;
        finished = true;
        return SavedExport(filename: kept.split('/').last, path: kept, to: to, sent: true);
      });
      return saved;
    } finally {
      // Cancelled, failed, or never started because the editor was busy.
      if (!finished) await discard?.call();
    }
  }

  /// Export All: the photographs chosen in the strip, or all it shows, each with its own edit,
  /// into one folder the panel asks for (or `directory`). With `files`, those photos instead
  /// (the ones chosen in the library), open or not. The engine numbers names past files already
  /// there. `cancelled` is asked while photos that are not open are read for their edits, which
  /// can take a while: the export does not start once it says so.
  Future<SavedExport?> exportAll(
      {String? directory,
      void Function()? onStarted,
      List<PhotoFile>? files,
      bool Function()? cancelled}) async {
    final engine = _engine;
    final batch = files == null ? _batch : _filesBatch(files);
    if (engine == null || batch.isEmpty || editor.exporting) return null;
    final destination = directory == null ? await _chooseFolder() : SaveLocation(directory);
    if (destination == null) return null;
    // A photo that is not open is developed from its file, with the edit it would open with.
    final items = <Json>[];
    final docs = <PhotoDocument>[];
    // Each one's name and file, which a rename may change for an open one before it is written.
    final sources = <(String, String Function())>[];
    for (final item in batch) {
      final doc = item.doc;
      if (doc != null) {
        docs.add(doc);
        sources.add((doc.name, () => doc.path));
        items.add({
          ..._request(doc),
          'name': doc.name,
          'filename': stillFilename(doc.name, doc.edit, type),
        });
        continue;
      }
      if (editor.status == null) _setStatus(_preparing);
      final edit = await editor.strip.frames.exportEdit(item);
      if (cancelled?.call() == true) break;
      if (edit == null) continue;
      sources.add((item.name, () => item.path));
      items.add({
        ...renderRequest(
          catalogue: editor.catalogue,
          handle: 0,
          edit: edit,
          stock: editor.stockById(edit['stock'] as String?),
          maxEdge: null,
        )..remove('handle'),
        'printFrame': ?editor.printFrame.request(edit),
        'path': item.path,
        'name': item.name,
        'filename': stillFilename(item.name, edit, type),
      });
    }
    if (editor.status == _preparing) {
      editor
        ..status = null
        ..notify();
    }
    if (items.isEmpty || editor.exporting || cancelled?.call() == true) return null;
    final request = {
      'items': items,
      'size': sizeId(batch: true),
      'type': type,
      'quality': quality / 100,
      'metadata': metadata,
      'hdr': effectivePhotoHDR(batch: true),
      'hdrTransfer': photoHDRTransfer,
      'exrDepth': exrDepth,
      'hdrGamut': hdrGamut,
      'colorSpace': colorSpaceFor(type),
      'photoQuality': photoQuality,
      'directory': destination.path,
    };
    _remember(batch: true);
    return _queue(photoCount(items.length), [for (final d in docs) d.handle], (engine, job) async {
      _report(job, 'Preparing export', progress: 0);
      final (answer, folder) = await _written(destination, partial: true,
          () => engine.callInBackground('exportBatch', request, (progress) {
        final total = progress['total'], name = progress['name'], current = progress['current'];
        // The engine counts photos written; the one developing counts as half done.
        final written = (progress['progress'] as num?)?.toDouble() ?? 0;
        final developing = current is num && total is num && total > 0
            ? (current - .5) / total
            : 0.0;
        _report(
            job,
            name is String
                ? 'Exporting $name · $current of $total'
                : 'Exported ${progress['done']} of $total',
            progress: written > developing ? written : developing,
            lensBlur: progress['lensBlur']);
      }));
      final written = ((answer.json['written'] as List?) ?? const []).cast<Json>();
      final failed = ((answer.json['failed'] as List?) ?? const []).cast<Json>();
      final reduced = ((answer.json['reduced'] as List?) ?? const []).cast<String>();
      final problems = [
        for (final f in failed) '${f['name']}: ${f['error']}',
        if (reduced.isNotEmpty)
          'Exported smaller to stay within this device’s safe memory limit: '
              '${reduced.join(', ')}.',
      ];
      if (problems.isNotEmpty) editor.showError(problems.join(' '));
      if (written.isEmpty) return null;
      // The engine names those it could not write, not those it wrote.
      final unwritten = {for (final f in failed) f['name']};
      for (final (name, path) in sources) {
        if (!unwritten.contains(name)) editor.library.noteExported(path());
      }
      return SavedExport(
        filename: photoCount(written.length),
        path: written.first['path'] as String,
        count: written.length,
        directory: folder ?? answer.json['directory'] as String? ?? destination.path,
      );
    }, onStarted: onStarted);
  }

  /// The shown movie: every frame of its trim developed with its film, crop and adjustments,
  /// encoded where the save panel says (or to `path`), with its sound. Progress shows in the
  /// status; Cancel stops it and leaves no file.
  Future<SavedExport?> exportMovie({String? path}) async {
    final doc = editor.active, engine = _engine;
    final type = videoType;
    if (doc == null || !doc.isMovie || engine == null || type == null || editor.exporting) {
      return null;
    }
    videoFormat = type['id'] as String;
    // A native format names its container, which is not always its id (HEVC, ProRes).
    final stock = doc.edit['stock'] as String?;
    final filename = '${cleanName(doc.name)}-${stock == null || stock.isEmpty ? 'normal' : stock}'
        '.${type['extension'] ?? videoFormat}';
    final destination = path == null
        ? await _chooseFile(filename, type['type'] as String? ?? 'video/mp4')
        : SaveLocation(path);
    if (destination == null) return null;
    editor.video.pause();
    return _run('Preparing export', () async {
      final (answer, name) =
          await _written(destination, () => engine.callWithProgress('exportVideo', {
        ..._request(doc, maxEdge: exportMaxEdge(sizeId(batch: false), cropSize(doc))),
        'format': videoFormat,
        'bitrate': videoBitrate,
        'filename': filename,
        'videoProcessing': videoProcessing == 'fast' ? 'fast' : 'full',
        'type': type['type'] ?? 'video/mp4',
        'hdr': effectiveVideoHDR,
        'hdrTransfer': videoHDRTransfer,
        'path': destination.path,
      }, (progress) {
        _setStatus(progress['finalizing'] == true
            ? 'Finalizing video file'
            : 'Exporting video · ${(((progress['progress'] as num?) ?? 0) * 100).floor()}% · '
                '${progress['frames']} frames');
      }));
      _settings.set('lastVideoExport', current);
      editor.library.noteExported(doc.path);
      return _show(SavedExport(
          filename: name ?? answer.json['filename'] as String? ?? filename,
          path: answer.json['path'] as String? ?? destination.path));
    });
  }

  /// Export Original: the camera RAW file itself, no edit and no size.
  Future<SavedExport?> exportOriginal({String? path, void Function()? onStarted}) async {
    final doc = editor.active, engine = _engine;
    if (doc == null || engine == null || !originalAvailable(doc) || editor.exporting) return null;
    final destination = path == null ? await _chooseFile(doc.name, '') : SaveLocation(path);
    if (destination == null) return null;
    final name = doc.name, handle = doc.handle;
    return _queue(name, [handle], (engine, job) async {
      _report(job, 'Copying the original');
      final (answer, saved) = await _written(
          destination,
          () => engine.callInBackground('exportOriginal',
              {'handle': handle, 'filename': name, 'type': '', 'path': destination.path}));
      editor.library.noteExported(doc.path);
      return SavedExport(
          filename: saved ?? answer.json['filename'] as String? ?? name,
          path: answer.json['path'] as String? ?? destination.path);
    }, onStarted: onStarted);
  }

  /// Use Last Export Settings: the last photo export's settings, exported again.
  Future<SavedExport?> exportWithLast() {
    applyLast();
    return exportPhoto();
  }

  /// Puts the last photo export's settings back in the dialog.
  void applyLast() {
    final last = this.last;
    if (last == null) return;
    if (_movie) {
      if (last['format'] case final String value) videoFormat = value;
      if (last['bitrate'] case final String value) _settings.set('videoBitrate', value);
      if (last['processing'] case final String value) _settings.set('videoProcessing', value);
      if (last['size'] case final String value) size = value;
      videoFrameRate = (last['frameRate'] as num?)?.toInt();
      editor.notify();
      return;
    }
    if (last['type'] case final String value) type = value;
    if (last['size'] case final String value) size = value;
    if (last['quality'] case final num value) quality = value.round();
    if (last['metadata'] case final String value) metadata = value;
    editor.notify();
  }

  /// Stops an export in flight: the engine stops at its next develop, keeping what Export All
  /// already wrote.
  void cancel() {
    if (editor.exporting) _engine?.cancel();
  }

  /// Copy Photo: the developed picture, full size, on the clipboard, written by the engine.
  Future<void> copyPhoto() async {
    final doc = editor.active, engine = _engine;
    if (doc == null || engine == null || !canCopy || editor.exporting) return;
    editor
      ..error = null
      ..status = 'Copying the photo';
    editor.renderer?.holdCancel = true;
    editor.notify();
    try {
      await engine.call('copyImage', {..._request(doc), 'photoQuality': photoQuality});
    } on FotufilmCancelled {
      // A newer develop took the engine; nothing was copied.
    } catch (e) {
      editor.error = '$e';
    } finally {
      editor.status = null;
      editor.renderer?.holdCancel = false;
      editor.notify();
    }
  }

  // ── Destinations ──────────────────────────────────────────────────────────────────────────

  /// Where a file named `filename` goes; `type` is its media type, where it has one.
  Future<SaveLocation?> _chooseFile(String filename, String type) async {
    if (fixedDirectory case final dir? when dir.isNotEmpty) return SaveLocation('$dir/$filename');
    // A browser saves to its downloads.
    if (kIsWeb) return SaveLocation(filename);
    final ext = filename.contains('.') ? filename.split('.').last : '';
    return chooseSaveFile(
      filename,
      types: [if (ext.isNotEmpty) XTypeGroup(label: ext.toUpperCase(), extensions: [ext])],
      // Android names a document by its type; one it does not know keeps the name it is given.
      mediaType: type == dpxType ? '' : type,
    );
  }

  Future<SaveLocation?> _chooseFolder() async {
    if (fixedDirectory case final dir? when dir.isNotEmpty) return SaveLocation(dir);
    return chooseSaveFolder(confirmButtonText: 'Export');
  }

  /// What the engine answers to `write`, once what it wrote is where the person chose, with
  /// the name it has there where that is not its own. A write that fails leaves nothing behind,
  /// but for `partial`: Export All keeps the photographs it wrote before it stopped.
  Future<(EngineReply, String?)> _written(SaveLocation to, Future<EngineReply> Function() write,
      {bool partial = false}) async {
    final EngineReply answer;
    try {
      answer = await write();
    } catch (_) {
      if (partial) {
        await to.finish().catchError((_) => null);
      } else {
        await to.discard();
      }
      rethrow;
    }
    return (answer, await to.finish());
  }
}
