// The editor's state and actions: the engine and its films, the open photographs and their edit
// histories, and the workspace (panels, zoom, histogram). What the engine develops and when is the
// Renderer's business (renderer.dart).
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding;

import '../app/host_window.dart';
import '../engine/engine.dart';
import '../engine/presenter.dart';
import 'app_dialogs.dart';
import 'auto_adjust.dart';
import 'band_sets.dart';
import 'catalogue.dart';
import 'crop.dart';
import 'crop_geometry.dart';
import 'document.dart';
import 'edit.dart';
import 'edit_history.dart';
import 'export.dart';
import 'file_arrival.dart';
import 'film_packs.dart';
import 'film_suggestion.dart';
import 'film_types.dart';
import 'frame_boundary_debug.dart';
import 'gallery.dart';
import 'histogram.dart';
import 'kept_edits.dart';
import 'lens.dart';
import 'library_files.dart' show libraryFilesAvailable;
import 'negatives.dart';
import 'panel_layout.dart';
import 'photo_library.dart';
import 'photo_strip.dart';
import 'pipeline.dart';
import 'plugins.dart';
import 'presets.dart';
import 'print_frame.dart';
import 'print_timing.dart';
import 'tone_curve.dart';
import 'renderer.dart';
import 'round_trip.dart';
import 'saved_edits.dart' show newPhotoEdit;
import 'scan_session.dart';
import 'section_folds.dart';
import 'portrait.dart';
import 'selective.dart';
import 'settings.dart';
import 'vogel_intro.dart';
import 'whats_new.dart';
import 'startup.dart';
import 'strip_selection.dart';
import 'updates.dart';
import 'video.dart';
import 'view.dart';

export 'catalogue.dart' show Json;
export 'document.dart';
export 'film_types.dart';
export 'gallery.dart';
export 'photo_library.dart';
export 'photo_strip.dart';
export 'round_trip.dart';
export 'settings.dart';
export 'view.dart';
export 'video.dart';

/// The inspector's panels: the three stages a photograph is edited in, in the order its tabs stack
/// them, the roll's tab for scanned negatives, and the canvas tools the toolbar opens
/// (negative_document.dart `documentPanelIds`). A scanned negative has the same three under its
/// own names and with its reading first: Negative, Adjust, Print ([Panel.titleFor]).
enum Panel {
  light('light', 'Capture', 'expose'),
  film('film', 'Film & Lab', 'film'),
  print('print', 'Print', 'print'),
  roll('roll', 'Roll', 'negative'),
  crop('crop', 'Crop', 'crop'),
  selective('selective', 'Selective', 'selective'),
  portrait('portrait', 'Portrait', 'portrait'),
  pipeline('pipeline', 'Pipeline', 'pipeline'),
  frameDebug('frameDebug', 'Frame Debug', 'crop');

  const Panel(this.id, this.title, this.icon);
  final String id, title, icon;

  /// The inspector's stages for every photograph, in the order light takes through them.
  static const tabs = [light, film, print];

  /// The panel `id` names. Development and grain had a tab of their own, Develop, before they
  /// joined the film's: its id still opens them.
  static Panel? byId(String id) {
    final now = id == 'develop' ? film.id : id;
    return values.where((p) => p.id == now).firstOrNull;
  }

  /// The canvas tools: they take the inspector over and change what the viewer shows.
  bool get isTool => this == crop || this == selective || this == portrait || this == pipeline || this == frameDebug;

  /// The panel's name over a photograph or, with `negative`, a scanned negative, whose film is
  /// what its scan is read as and whose light acts on its print. `short` is the name where
  /// there is little room for one: a phone's row, the compact layout's rail.
  String titleFor({required bool negative, bool short = false}) => switch (this) {
        light when negative => 'Adjust',
        film when negative => 'Negative',
        film when short => 'Film',
        _ => title,
      };
}

class EditorModel extends ChangeNotifier implements RenderHost {
  EditorModel(this.catalogue, {AppSettings? settings, this._galleryFolder})
      : settings = settings ?? AppSettings.memory() {
    // The features attach now: they add to the render options before anything develops, and
    // listen to edits before the first one.
    [crop, selective, portrait, pipeline, frameDebug, negatives, printFrame, printTiming, keptEdits, auto, library, video, gallery,
      roundTrips];
    renderOptionSources.add(_hdrInspectRenderOptions);
  }

  /// The crop tool (crop.dart).
  late final crop = CropTool(this);

  /// Movies: the playhead and the transport (video.dart).
  late final video = VideoPlayer(this);

  final Catalogue catalogue;

  /// Export, Export All, Export Original and Copy Photo (export.dart).
  late final exporter = ExportTool(this);

  /// Photographs another app sent to be developed and takes back (round_trip.dart).
  late final roundTrips = RoundTrips(this);

  /// Preferences and remembered things, kept on this device.
  final AppSettings settings;

  // ── Features ──────────────────────────────────────────────────────────────────────────────
  late final history = EditHistory(this);
  late final selection = StripSelection(this);
  late final presets = Presets(this);
  late final keptEdits = KeptEdits(this);
  late final auto = AutoAdjustment(this);
  late final printTiming = PrintTimingTool(this);
  late final filmSuggestion = FilmSuggestion(this);
  EngineConnection? engine;
  NativePresenter? presenter;
  Renderer? renderer;
  String? startupError;
  /// Active render engine ID (`halide` or `vogel`) so detail/preview signatures invalidate on switch.
  @override
  String get activeRenderEngine => _activeRenderEngine;
  String _activeRenderEngine = 'halide';

  /// Whether the Vogel GPU engine is currently active (gates Vogel-only features such as
  /// Lab-Grade Digital Reference v2 defaults and interactive PrintMeterGrid Meter Region).
  bool get isVogelEngine => _activeRenderEngine == 'vogel';

  /// True where the host has Vogel alone (Android, and the browser): what only Halide reads (the
  /// grain and halation models, Accurate / Fast, Inspect pipeline) is hidden, and there is no
  /// engine to choose.
  bool get isVogelOnly => renderEngines.length == 1 && isVogelEngine;

  /// True in the browser, whose engine is a smaller host than the native one: Regional tone, Lab
  /// Scan Dodging and HDR photo exports are hidden there.
  bool get isBrowser => engine?.opensPaths == false;

  /// Whether per-stage pipeline inspection sidecars are supported by the active engine.
  bool get supportsPipelineStages => !isVogelOnly && engine?.capabilities['pipelineStages'] != false;

  /// Whether photo exports support HDR on this host.
  bool get supportsPhotoHDR =>
      !isBrowser &&
      (engine?.capabilities['hdrExport'] == true ||
          ((engine?.capabilities['imageExportTypes'] as List?) ?? const [])
              .any(hdrStillTypes.contains));

  /// Whether Accurate / Fast photo quality selection applies to this engine.
  bool get supportsPhotoQuality => !isVogelOnly;

  /// Active engine backend label reported by the host (e.g. `Halide/Metal`, `Vogel/Metal`, `Vogel/WebGPU`).
  String? backendName;

  /// Available render engines reported by `capabilities['renderEngines']`.
  List<Json> get renderEngines =>
      ((engine?.capabilities['renderEngines'] as List?) ?? const []).cast<Json>();

  bool get ready => renderer != null && stocks.isNotEmpty;

  /// The photo library, and the strip of open and waiting photos.
  late final library = PhotoLibrary(this);
  late final strip = PhotoStripModel(this);

  /// The photographs kept in the app, on a phone (gallery.dart); `galleryFolder` names where,
  /// in place of the device's own.
  late final gallery = Gallery(this, folder: _galleryFolder);
  final String? _galleryFolder;

  // ── App services (Settings, film packs, plug-ins, updates, the panels' layout) ────────────
  late final dialogs = AppDialogs();
  late final filmPacks = FilmPacks(this);
  late final plugins = Plugins(this);
  late final updates = Updates(this);
  late final vogelIntro = VogelIntro(this);
  late final whatsNew = WhatsNew(this);
  late final layout = PanelLayout(this);
  final startup = ValueNotifier(StartupState.initial);

  /// Whether the engine has work in hand or waiting.
  bool get busy => (renderer?.busy ?? false) || status != null || _viewSettle != null;

  // ── Films ─────────────────────────────────────────────────────────────────────────────────

  /// The engine's films (`prepare`'s catalogue), in the order the library lists them.
  @override
  List<Json> stocks = [];
  final Map<String, Json> _stockById = {};

  @override
  Json? stockById(String? id) => id == null ? null : _stockById[id];

  /// The film rows on screen (FilmLibrary), the only ones whose pictures develop: a row develops
  /// once it scrolls into view.
  /// Under the photo library none are on screen.
  @override
  Set<String> get shownFilmRows => library.open ? const {} : _shownFilmRows.keys.toSet();
  final Map<String, int> _shownFilmRows = {};

  /// Counted, since a row rebuilt for another film may let go of its old one after a new row
  /// took it.
  void showFilmRow(String id, bool shown) => _showRow(_shownFilmRows, id, shown);

  /// The output media on screen (PhoneMedia), as [shownFilmRows] is for films.
  @override
  Set<String> get shownMediumRows => library.open ? const {} : _shownMediumRows.keys.toSet();
  final Map<String, int> _shownMediumRows = {};
  void showMediumRow(String id, bool shown) => _showRow(_shownMediumRows, id, shown);

  void _showRow(Map<String, int> rows, String id, bool shown) {
    final count = (rows[id] ?? 0) + (shown ? 1 : -1);
    if (count > 0) {
      rows[id] = count;
    } else {
      rows.remove(id);
    }
    if (shown) renderer?.developShown();
  }

  /// The film types the library offers, and the one it shows.
  List<FilmType> filmTypes = const [FilmType.all];
  FilmType filmType = FilmType.all;

  // ── Photographs ───────────────────────────────────────────────────────────────────────────

  final List<PhotoDocument> documents = [];
  int activeIndex = -1;

  @override
  PhotoDocument? get active =>
      activeIndex >= 0 && activeIndex < documents.length ? documents[activeIndex] : null;
  Json get edit => active?.edit ?? _emptyEdit;
  late final Json _emptyEdit = defaultEdit(catalogue);
  Json? get selectedStock => stockById(edit['stock'] as String?);

  /// The default edit on film `id`, printing on the film's own medium.
  Json blankEdit(String? id) =>
      defaultEdit(catalogue, id, stockById(id)?['filmMedium'] as String?);

  /// The picture on show at full size: the cropped photograph, or the crop tool's whole frame.
  /// Until one is on show, the one asked for.
  ui.Size get photoSize => active == null
      ? ui.Size.zero
      : printFrame.shown(active!, developedSize(active!, renderOptions(active!)));

  // ── Workspace ─────────────────────────────────────────────────────────────────────────────

  Panel panel = Panel.film;

  /// The inspector's tabs for the shown photograph (negative-document.js `documentPanels`).
  List<Panel> get inspectorTabs => negatives.tabs(Panel.tabs);

  /// A panel's name over the shown photograph ([Panel.titleFor]).
  String panelTitle(Panel panel, {bool short = false}) =>
      panel.titleFor(negative: isNegative(edit), short: short);

  /// Which of the inspector's sections are folded (section_folds.dart).
  late final folds = SectionFolds(settings);

  /// Whether the films and presets are listed: in the Film & Lab stage, or in the compact layout
  /// in a dock of their own.
  bool filmOpen = false;

  /// Whether the films and presets have the sidebar left of the photograph, instead of opening
  /// under the Film & Lab stage's card.
  bool get filmsBeside => !layout.compact && settings.get<bool>('filmsBeside') == true;

  /// Whether the sidebar left of the picture is open: the library's folders beside a scanned
  /// negative, or the films and presets beside a photograph where they are kept there.
  bool sidebarOpen = true;
  bool inspectorOpen = true;

  /// Whether every panel around the picture is put away: the sidebar, the inspector with its rail
  /// and the photo strip. Each keeps whether it is open, and comes back that way.
  bool panelsHidden = false;

  /// Whether the inspector is on show, rather than its rail or nothing.
  bool get inspectorShown => inspectorOpen && !panelsHidden;

  /// Whether the photo strip is on show, once it has photos to go between.
  bool get stripShown => settings.get<bool>('photoStrip') != false && !panelsHidden;
  bool histogramOpen = false;

  /// Whether the Lightroom-style HDR histogram card is docked at the top of the right inspector.
  bool get histogramDocked => settings.get<bool>('histogramDocked') ?? true;
  bool get histogramCollapsed => settings.get<bool>('histogramCollapsed') ?? false;
  /// Whether the output tone curve graph is shown beneath the histogram (off by default).
  bool get toneCurveShown => settings.get<bool>('showToneCurve') ?? false;
  int _dockedHistogramRefs = 0;

  void attachDockedHistogram(bool attached) {
    final before = histogramShown;
    _dockedHistogramRefs = math.max(0, _dockedHistogramRefs + (attached ? 1 : -1));
    // It comes as the inspector is built, which no notice may interrupt.
    if (!before && histogramShown) scheduleMicrotask(() => renderer?.schedule());
  }

  @override
  bool get histogramShown =>
      histogramOpen ||
      (_dockedHistogramRefs > 0 && histogramDocked && !histogramCollapsed) ||
      toneCurve.charted;

  // ── View-only HDR inspection & live display headroom (never saved in edit or undo) ───────
  bool previewSDR = false;
  bool hdrZoneOverlay = false;
  bool shadowClipOverlay = false;
  bool highlightClipOverlay = false;
  bool hdrActive = false;
  double displayHeadroom = 1.0;
  double displayHeadroomStops = 0.0;
  bool displayHeadroomExact = true;
  double targetHeadroomStops = 3.0;

  /// True when Print → HDR Output is enabled on the current photograph.
  bool get printHdrEnabled => (edit['profile'] as Map?)?['printHdrEnabled'] == true;

  /// True when the active output medium supports Print HDR (all positive media + No Film).
  bool get supportsPrintHdr {
    final medium = (edit['medium'] ?? selectedStock?['defaultMedium'] ?? 'screen') as String;
    return medium != 'negative' && medium != 'cineon-log';
  }

  Json _hdrInspectRenderOptions(PhotoDocument _) =>
      (previewSDR || hdrZoneOverlay || shadowClipOverlay || highlightClipOverlay)
          ? {
              'hdrInspect': {
                'previewSDR': previewSDR,
                'hdrZoneOverlay': hdrZoneOverlay,
                'shadowClipOverlay': shadowClipOverlay,
                'highlightClipOverlay': highlightClipOverlay,
              },
            }
          : const {};

  void setPreviewSDR(bool value) {
    if (previewSDR == value) return;
    _set(() => previewSDR = value);
    renderer?.schedule();
  }

  void setHdrZoneOverlay(bool value) {
    if (hdrZoneOverlay == value) return;
    _set(() => hdrZoneOverlay = value);
    renderer?.schedule();
  }

  void setShadowClipOverlay(bool value) {
    if (shadowClipOverlay == value) return;
    _set(() => shadowClipOverlay = value);
    renderer?.schedule();
  }

  void setHighlightClipOverlay(bool value) {
    if (highlightClipOverlay == value) return;
    _set(() => highlightClipOverlay = value);
    renderer?.schedule();
  }

  void setHistogramDocked(bool docked) {
    settings.set('histogramDocked', docked);
    if (docked) {
      histogramOpen = false;
      settings.set('histogramCollapsed', false);
    } else {
      histogramOpen = true;
    }
    notifyListeners();
    renderer?.schedule();
  }

  void toggleHistogramCollapsed() {
    final next = !histogramCollapsed;
    settings.set('histogramCollapsed', next);
    notifyListeners();
    if (!next) renderer?.schedule();
  }

  void toggleToneCurve() {
    settings.set('showToneCurve', !toneCurveShown);
    notifyListeners();
  }

  bool presetsTab = false;
  bool get autoAdjust => auto.active;
  bool comparing = false;
  // Temporary debug-only side-by-side viewfinder comparison (Halide left, Vogel right).
  @override
  bool engineCompare = false;
  double engineCompareSplit = 0.5;
  bool get canCompareEngines => kDebugMode && renderEngines.length > 1;
  bool exporting = false;
  String search = '';
  String? status;
  HistogramData? histogram;

  /// The banner over the photograph. A new message drops the Retry of the one before.
  String? get error => _error;
  set error(String? message) {
    _error = message;
    _retry = null;
  }
  String? _error;

  /// What the banner's Retry does again: opening the files that failed, or developing the
  /// photograph again. Null offers no Retry.
  Future<void> Function()? _retry;
  bool get canRetry => _retry != null;

  void retry() {
    final again = _retry;
    _set(() => error = null);
    again?.call();
  }

  /// Opening runs a file at a time; Cancel stops it after the one being read, which is let go.
  int _imports = 0, _cancelledImports = 0;

  /// The status is an opening's, which Cancel stops.
  bool get importing => status != null && _importStatus == status;
  String? _importStatus;

  /// How much of the file being opened has come from a slow disk, 0 to 1; null while unknown.
  double? get importPart => importing ? _importPart : null;
  double? _importPart;

  /// Reads a file ahead of the engine, for [importPart]; null leaves files to the engine alone.
  @visibleForTesting
  Future<Future<void> Function()?> Function(String path,
      {required bool whole,
      required void Function(double? part) onPart,
      required bool Function() cancelled,
      required Future<double?> Function(String path) downloaded})? readAhead;

  void cancelImport() {
    _cancelledImports = _imports;
    _set(() => status = null);
    library.endHandoff();
  }

  /// Runs `work`, what opening `name` waits for before its file is read, and says so meanwhile:
  /// on a cloud or network disk it can take as long as the file. Null once Cancel stopped it.
  Future<T?> beforeOpening<T>(String name, Future<T> Function() work) async {
    final run = ++_imports;
    _importPart = null;
    _set(() => status = _importStatus = 'Opening $name…');
    try {
      final answer = await work();
      return run <= _cancelledImports ? null : answer;
    } finally {
      if (run == _imports) _set(() => status = null);
    }
  }

  @override
  final ViewState view = ViewState();

  /// Capture's lens correction, and the Print panel's frame and receiver band sets.
  late final lens = LensCorrection(this);
  late final printFrame = PrintFrame(this);
  late final toneCurve = ToneCurve(this);
  late final bandSets = BandSets(catalogue, settings);

  /// What the foreground develops ask the engine for beyond the edit: the crop tool's uncropped
  /// frame, a pipeline stage, the selection's mask. Features add to it through
  /// [renderOptionSources].
  @override
  Json renderOptions(PhotoDocument doc) => {
        for (final source in renderOptionSources) ...source(doc),
      };
  late final List<Json Function(PhotoDocument doc)> renderOptionSources = [
    (doc) => identical(doc, _tried?.$1) ? {'edit': _tried!.$2} : const {},
  ];

  /// An edit the shown photograph is developed with while a film or preset is looked at in a list
  /// of them. Its own edit, its history and what is kept of it stay as they are.
  (PhotoDocument, Json)? _tried;

  /// What `doc` is shown with: the edit being tried on it, or its own.
  Json shownEdit(PhotoDocument doc) => identical(doc, _tried?.$1) ? _tried!.$2 : doc.edit;

  /// Shows the photograph with `edit`, or null, with its own again.
  void tryEdit(Json? edit) {
    final doc = active;
    if (doc == null || (edit == null && _tried == null)) return;
    if (edit != null && sameEdit(edit, shownEdit(doc))) return;
    _set(() => _tried = edit == null ? null : (doc, edit));
    renderer?.schedule(glance: true);
  }

  // ── Canvas tools ──────────────────────────────────────────────────────────────────────────

  late final selective = SelectiveTool(this)..addListener(notifyListeners);

  /// Portrait mode (portrait.dart).
  late final portrait = PortraitTool(this)..addListener(notifyListeners);
  late final pipeline = PipelineTool(this)..addListener(notifyListeners);
  late final frameDebug = FrameBoundaryDebugTool(this)..addListener(notifyListeners);


  // ── Features ──────────────────────────────────────────────────────────────────────────────

  /// Scanned negatives: importing them, their reading, their roll and Show Negative.
  late final negatives = NegativeScans(this);

  /// A scan session: a tethered camera's live view and focus, over the library
  /// (scan_session.dart).
  late final scan = ScanSession(this);

  // ── RenderHost ────────────────────────────────────────────────────────────────────────────

  @override
  void rendered() => notifyListeners();

  @override
  void renderFailed(String message) {
    // Without a film there may be nothing to develop; that is not worth a banner.
    final doc = active;
    if (doc == null || doc.edit['stock'] != null || doc.preview == null) {
      error = message;
      _retry = () async => renderer?.schedule();
    }
    notifyListeners();
  }

  /// The Presets tab's rows, while it is shown: each preset pasted onto the photograph.
  @override
  Map<String, Json> presetEdits(PhotoDocument doc) => {
        if (filmsShown && presetsTab)
          for (final preset in presets.visible)
            preset.id: ?presets.shownWith(preset, doc.edit),
      };

  @override
  void syncHdrState(Json answer) {
    final active = answer['hdrActive'] as bool?;
    final disp = (answer['displayHeadroom'] as num?)?.toDouble();
    final dispStops = (answer['displayHeadroomStops'] as num?)?.toDouble();
    final dispExact = answer['displayHeadroomExact'] as bool?;
    final targetStops = (answer['targetHeadroomStops'] as num?)?.toDouble();
    var changed = false;
    if (active != null && active != hdrActive) {
      hdrActive = active;
      changed = true;
    }
    if (disp != null && (disp - displayHeadroom).abs() > 1e-3) {
      displayHeadroom = disp;
      changed = true;
    }
    if (dispStops != null && (dispStops - displayHeadroomStops).abs() > 1e-3) {
      displayHeadroomStops = dispStops;
      changed = true;
    }
    if (dispExact != null && dispExact != displayHeadroomExact) {
      displayHeadroomExact = dispExact;
      changed = true;
    }
    if (targetStops != null && (targetStops - targetHeadroomStops).abs() > 1e-3) {
      targetHeadroomStops = targetStops;
      changed = true;
    }
    if (changed) notifyListeners();
  }

  @override
  void measured(HistogramData? data) {
    if (identical(histogram, data)) return;
    histogram = data;
    notifyListeners();
  }

  // ── Start-up ──────────────────────────────────────────────────────────────────────────────

  /// The engine this session develops on: a host's only engine, else the one chosen in Settings,
  /// else Vogel, the default, where the host offers it.
  @visibleForTesting
  Future<void> adoptRenderEngine(EngineConnection engine) async {
    final offered = ((engine.capabilities['renderEngines'] as List?) ?? const []).cast<Json>();
    if (offered.length == 1) {
      // Single-engine host (e.g., Slang/Vogel-only browser build): adopt it directly and
      // ignore any legacy persisted engine preference so existing sessions migrate seamlessly.
      final only = offered.first['id'] as String?;
      if (only != null && only.isNotEmpty) _activeRenderEngine = only;
      // A native host's only engine starts here, so a device that cannot run it says so at once.
      if (only == 'vogel' && engine.opensPaths) {
        startup.value = StartupState.preparing('Vogel');
        try {
          final started = await engine.call('setRenderEngine', {'engine': only});
          backendName = started.json['backendName'] as String? ?? backendName;
        } catch (e) {
          throw StateError('Fotufilm needs a graphics chip with Vulkan 1.1, and could not use '
              'the one in this device.\n$e');
        }
      }
    } else {
      // Vogel is the default; an engine someone picked in Settings is their choice, and only
      // a choice is held to strictly. The default on a host that cannot run Vogel stays on the
      // host's own engine rather than refusing to start. (Asked before `get`, which remembers
      // the default it read.)
      final chosen = settings.isStored('renderEngine');
      final wantedEngine = settings.get<String>('renderEngine');
      if (wantedEngine != null && wantedEngine != 'halide') {
        final wanted = offered.where((entry) => entry['id'] == wantedEngine).firstOrNull;
        if (wanted == null) {
          // Strict no-fallback (§4.5): surface explicit error instead of silently running Halide.
          if (chosen) {
            error =
                "Selected render engine '$wantedEngine' is not available in this build (no fallback to Halide).";
          }
        } else {
          final label = wanted['label'] as String? ?? wantedEngine;
          startup.value = StartupState.preparing(label.split(' (').first);
          try {
            final switched = await engine.call('setRenderEngine', {'engine': wantedEngine});
            _activeRenderEngine = switched.json['renderEngine'] as String? ?? wantedEngine;
            backendName = switched.json['backendName'] as String? ?? backendName;
          } catch (e) {
            // Strict no-fallback: keep the user's choice and surface the exact engine failure.
            if (chosen) {
              error = '$e';
            } else {
              debugPrint('Vogel could not start, so this session develops on Halide: $e');
            }
          }
        }
      }
    }
  }

  Future<void> start({bool headless = false}) async {
    if (headless) filmSuggestion.paused = true;
    try {
      startup.value = StartupState.connecting;
      final engine = await connectEngine();
      await adoptRenderEngine(engine);
      startup.value = StartupState.loadingFilms;
      await loadStocks(engine);
      final address = engine.address;
      if (!headless) {
        presenter = address != null
            ? await NativePresenter.attach(address)
            : await NativePresenter.attachWeb();
      }
      this.engine = engine;
      if (engine.opensPaths && libraryFilesAvailable) readAhead = bringIn;
      renderer = Renderer(engine: engine, catalogue: catalogue, host: this, presenter: presenter);
      if (presenter != null && address == null) {
        displayHeadroom = presenter!.displayHeadroom;
        displayHeadroomStops = presenter!.displayHeadroomStops;
        displayHeadroomExact = presenter!.displayHeadroomExact;
      }
      // A screen with more or less light above white takes the photograph developed for it.
      presenter?.onHeadroomChange = () {
        if (address == null && presenter != null) {
          displayHeadroom = presenter!.displayHeadroom;
          displayHeadroomStops = presenter!.displayHeadroomStops;
          displayHeadroomExact = presenter!.displayHeadroomExact;
          notifyListeners();
        }
        renderer?.schedule();
      };
      startup.value = StartupState.ready;
    } catch (e) {
      startupError = '$e';
      startup.value = StartupState.failed;
    }
    notifyListeners();
    if (engine != null && !headless) {
      // 2.0's question about Vogel comes first, then What's New; the other offers wait for both.
      vogelIntro.launch(then: () {
        whatsNew.launch(then: () {
          filmPacks.launch();
          plugins.launch();
          updates.launch();
        });
      });
      filmSuggestion.refresh();
    }
  }

  /// The engine's films (`prepare`'s catalogue), again after a film pack changes them.
  Future<void> loadStocks([EngineConnection? via]) async {
    final prepared = await (via ?? engine!).call('prepare');
    backendName = prepared.json['backend'] as String? ?? backendName;
    final preparedEngine = prepared.json['renderEngine'] as String?;
    if (preparedEngine != null && preparedEngine.isNotEmpty) {
      _activeRenderEngine = preparedEngine;
    }
    final ids = ((prepared.json['stocks'] as List?) ?? const []).cast<String>().toSet();
    stocks = [
      for (final entry in ((prepared.json['catalogue'] as List?) ?? const []).cast<Json>())
        if (ids.contains(entry['id'])) entry,
    ]..sort((a, b) => _sortName(a).compareTo(_sortName(b)));
    _stockById
      ..clear()
      ..addEntries(stocks.map((s) => MapEntry(s['id'] as String, s)));
    filmTypes = FilmType.offered(stocks);
    notifyListeners();
    renderer?.schedule();
  }

  /// Switches the active rendering engine immediately with strict no-fallback semantics.
  /// Clears cached preview signatures so the active photograph re-renders on the selected engine.
  Future<void> setRenderEngine(String id) async {
    final engine = this.engine;
    if (engine == null) return;
    try {
      final reply = await engine.call('setRenderEngine', {'engine': id});
      _activeRenderEngine = reply.json['renderEngine'] as String? ?? id;
      backendName = reply.json['backendName'] as String? ?? reply.json['backend'] as String?;
      if (!isVogelEngine && printTiming.selectingMeterRegion) {
        printTiming.cancel();
      }
      error = null;
      for (final doc in documents) {
        doc.preview = null;
        doc.detail = null;
        doc.previewSignature = null;
        doc.previewEdge = 0;
      }
      notifyListeners();
      renderer?.schedule();
    } catch (e) {
      error = '$e';
      _retry = () => setRenderEngine(id);
      notifyListeners();
    }
  }

  /// Films by name, ignoring a maker's prefix so Aerochrome sits with the A's.
  static String _sortName(Json stock) => (stock['name'] as String)
      .replaceFirst(RegExp(r'^(Kodak|Fujifilm|Fuji|Ilford) '), '')
      .toLowerCase();

  // ── Opening and closing ───────────────────────────────────────────────────────────────────

  /// Opens photographs the system named by path (the Finder, the command line, the driver); one
  /// brings its folder into the strip. Film packs among them are installed instead, and another
  /// app's request opens the photographs it names (round_trip.dart).
  Future<void> openPaths(List<String> paths) async {
    final packs = paths.where(isFilmPack).toList();
    if (packs.isNotEmpty) await filmPacks.importPaths(packs);
    for (final request in paths.where(isRoundTripRequest)) {
      await roundTrips.receive(request);
    }
    final photos =
        paths.where((path) => !isFilmPack(path) && !isRoundTripRequest(path)).toList();
    if (photos.isEmpty) return;
    await strip.open([for (final path in photos) PhotoFile(path.split('/').last, path: path)]);
  }

  /// Opens photographs: by path where the engine reads files itself, otherwise by their bytes.
  /// `negative` opens them as scanned negatives, read as a film (negatives.dart).
  Future<void> openFiles(List<PhotoFile> files, {bool negative = false, String? scanLight}) async {
    final engine = this.engine;
    if (engine == null || files.isEmpty) return;
    // What went wrong with the photograph before is not said of these.
    error = null;
    // A new photograph starts on the film the shown one is on, as the web editor's do.
    final stock = edit['stock'] as String?;
    final run = ++_imports;
    bool cancelled() => run <= _cancelledImports;
    final failed = <PhotoFile>[];
    final failures = <String>[];
    for (final file in files) {
      if (cancelled()) break;
      final key = file.path ?? file.name;
      // A negatives folder's photos are negatives however they are opened.
      var asNegative = negative || file.negative;
      final existing = documents.indexWhere((d) => d.path == key);
      if (existing >= 0) {
        _activate(existing);
        continue;
      }
      status = _importStatus = 'Opening ${file.name}…';
      _importPart = null;
      notifyListeners();
      Future<void> Function()? close;
      try {
        close = await _readAhead(engine, file, run);
        if (cancelled()) break;
        var answer = await _import(engine, file, negative: asNegative);
        if (cancelled()) {
          await _letGo(engine, answer);
          break;
        }
        // A photograph opened before starts from the edit it was left with.
        final identity = file.identity ?? answer.json['identity'] as String?;
        final start = keptEdits.startingEdit(identity, stock, headroom: _headroom(answer.json));
        // One left as a scanned negative is read as one again.
        if (!asNegative && start.saved && isNegative(start.edit)) {
          await _letGo(engine, answer);
          asNegative = true;
          answer = await _import(engine, file, negative: true);
          if (cancelled()) {
            await _letGo(engine, answer);
            break;
          }
          strip.readAs(key, negative: true);
        }
        if (file.path case final path?) library.arrived(path);
        final json = answer.json;
        final waiting = strip.frames.peek(key);
        // A new scan starts as a negative, as its roll reads; one opened before keeps the edit
        // it was left with, and one that waited in the strip the edit it showed there.
        final doc = await _document(
            key,
            file,
            answer,
            identity,
            waiting != null
                ? copyEdit(waiting.edit)
                : asNegative
                    ? negatives.openingEdit(key, start, json['negative'] as Json?, scanLight: scanLight)
                    : start.edit);
        keptEdits.opened(doc, saved: start.saved);
        // What its roll changed while it was away is kept with it.
        if (start.saved && !sameEdit(doc.edit, start.edit)) keptEdits.keep(doc);
        filmSuggestion.opened(doc, saved: start.saved);
        documents.add(doc);
        gallery.opened(doc);
        _activate(documents.length - 1);
      } catch (e) {
        failed.add(file);
        failures.add('${file.name} could not be opened. $e');
      } finally {
        await close?.call();
      }
    }
    if (failed.isNotEmpty) {
      error = failures.join(' ');
      _retry = () => openFiles(failed, negative: negative, scanLight: scanLight);
    }
    // A later opening's status stays.
    if (run == _imports) status = null;
    notifyListeners();
  }

  /// Reads `file` ahead for the opening `run`, and answers what closes it once it is imported.
  /// The engine is free for the photographs already open meanwhile.
  Future<Future<void> Function()?> _readAhead(
      EngineConnection engine, PhotoFile file, int run) async {
    final path = file.path;
    if (!engine.opensPaths || path == null) return null;
    int? percent(double? part) => part == null ? null : (part * 100).floor();
    return readAhead?.call(path,
        whole: !isVideoName(path),
        cancelled: () => run <= _cancelledImports,
        downloaded: HostWindow.downloadedPart,
        onPart: (part) {
          if (run != _imports || percent(part) == percent(_importPart)) return;
          _set(() => _importPart = part);
        });
  }

  Future<EngineReply> _import(EngineConnection engine, PhotoFile file,
          {required bool negative}) async =>
      engine.opensPaths && file.path != null
          ? await engine.call('importPath', {'path': file.path, 'negative': negative})
          // A library photo in a browser has a path and no bytes: the bridge reads it.
          : await engine.call('importFile', {'name': file.name, 'path': file.path, 'negative': negative},
              file.read == null ? null : await file.read!());

  Future<void> _letGo(EngineConnection engine, EngineReply imported) =>
      engine.call('release', {'handle': (imported.json['handle'] as num).toInt()});

  static double _headroom(Json imported) =>
      ((imported['hdr'] as Map?)?['headroom'] as num?)?.toDouble() ?? 1;

  /// The photograph an import answered with, on `edit`.
  Future<PhotoDocument> _document(
      String path, PhotoFile file, EngineReply imported, String? identity, Json edit) async {
    final json = imported.json, preview = imported.bytes('preview');
    return PhotoDocument(
      path: path,
      handle: (json['handle'] as num).toInt(),
      width: (json['naturalWidth'] as num).toInt(),
      height: (json['naturalHeight'] as num).toInt(),
      identity: identity,
      file: file,
      raw: json['original'] != null,
      headroom: _headroom(json),
      history: History(edit),
    )
      ..negativeScan = json['negative'] as Json?
      ..descriptor = json
      ..importPicture = preview == null ? null : await decodePng(preview);
  }

  /// Whether the shown photograph can be read the other way (`readAsNegative`): a still whose
  /// file is known, and not a frame filed in one of the gallery's rolls, which are negatives.
  bool get canReadAsNegative {
    final doc = active;
    return engine != null &&
        !exporting &&
        status == null &&
        doc?.file != null &&
        !doc!.isMovie &&
        !gallery.filed(doc);
  }

  /// What lies where on the frame, which reading the file another way leaves as it was.
  static const _framing = [
    'rotation', 'flip', 'straighten', 'perspectiveV', 'perspectiveH', 'cropShape', 'crop', 'ratio', //
    'lens',
  ];

  /// Reads the shown photograph's file again as a scanned negative or, with `negative` false, as
  /// a photograph: a scan another app sent opens as a picture of the film until this says
  /// otherwise. The engine decodes the two differently, so the file is imported again and takes
  /// the photograph's place. It starts as a new one read that way would, or as it was last read
  /// that way since it was opened, with the crop, orientation and lens correction of now.
  Future<void> readAsNegative(bool negative) async {
    final engine = this.engine, from = active;
    if (engine == null || from == null || !canReadAsNegative) return;
    if (isNegative(from.edit) == negative) return;
    endEdit();
    final source = from.file!;
    // A rename in the library moved the file since it was opened.
    final file = PhotoFile(source.name,
        path: source.path == null ? null : from.path,
        read: source.read,
        negative: negative,
        identity: source.identity);
    final run = ++_imports;
    bool gone() => run <= _cancelledImports || !documents.contains(from);
    status = _importStatus = 'Opening ${from.name}…';
    _importPart = null;
    notifyListeners();
    try {
      final answer = await _import(engine, file, negative: negative);
      if (gone()) {
        await _letGo(engine, answer);
      } else {
        final film = from.edit['stock'] as String?;
        final kept = from.otherReading;
        final start = (
          edit: kept != null
              ? copyEdit(kept)
              : newPhotoEdit(catalogue, settings,
                  stockById(film)?['negativeOnly'] == true ? null : film, stocks,
                  headroom: _headroom(answer.json)),
          saved: kept != null,
        );
        final edit = negative
            ? negatives.openingEdit(from.path, start, answer.json['negative'] as Json?)
            : start.edit;
        final doc = await _document(from.path, file, answer, from.identity, edit);
        if (gone()) {
          await _letGo(engine, answer);
        } else {
          _replace(from, doc, saved: kept != null);
          await _release(from);
        }
      }
    } catch (e) {
      if (!gone()) {
        error = '${from.name} could not be opened. $e';
        _retry = () async {
          if (active == from) await readAsNegative(negative);
        };
      }
    }
    if (run == _imports) status = null;
    notifyListeners();
  }

  /// Puts `doc`, the file of `from` read the other way, in its place.
  void _replace(PhotoDocument from, PhotoDocument doc, {required bool saved}) {
    doc.otherReading = copyEdit(from.edit);
    // The two decode to one frame, unless a file's own orientation is read by only one of them.
    if ((from.width > from.height) == (doc.width > doc.height)) {
      final now = copyEdit(from.edit);
      for (final field in _framing) {
        doc.history.present[field] = now[field];
      }
    }
    // What waits to be kept of `from` is kept before what replaces it.
    keptEdits
      ..flush()
      ..opened(doc, saved: true)
      ..keep(doc);
    filmSuggestion.opened(doc, saved: saved);
    final index = documents.indexOf(from);
    documents[index] = doc;
    strip.readAs(doc.path, negative: isNegative(doc.edit));
    gallery.readAgain(from, doc);
    if (index == activeIndex) _activate(index);
  }

  void _activate(int index) {
    activeIndex = index;
    if (!_stageChosen && !panel.isTool) panel = startingPanel;
    // Free background film/preset/format thumbnail textures on inactive open documents so
    // browsing multi-frame rolls keeps Flutter GPU texture memory low.
    for (var i = 0; i < documents.length; i++) {
      if (i != index) documents[i].clearThumbnails();
    }
    viewGlide?.stop();
    view
      ..zoom = null
      ..pan = ui.Offset.zero;
    comparing = false;
    histogram = null;
    notifyListeners();
    renderer?.schedule();
  }

  void selectDocument(int index) {
    if (index == activeIndex) return;
    endEdit();
    _activate(index);
  }

  Future<void> closeDocument(int index) async {
    final doc = documents.removeAt(index);
    if (index < activeIndex || activeIndex >= documents.length) activeIndex--;
    if (activeIndex < 0 && documents.isNotEmpty) activeIndex = 0;
    if (documents.isEmpty) histogram = null;
    comparing = false;
    roundTrips.closed(doc.path);
    notifyListeners();
    await _release(doc);
    renderer?.schedule();
  }

  /// Lets go of a photograph no longer among the open ones.
  Future<void> _release(PhotoDocument doc) async {
    doc.disposeImages();
    // A photograph an export still develops stays loaded until it is done.
    if (exporter.needs(doc.handle)) {
      exporter.releaseAfter(doc.handle);
    } else {
      await engine?.call('release', {'handle': doc.handle});
    }
  }

  // ── Editing (web/src/editor-state.js historyReducer) ─────────────────────────────────────

  bool get canUndo => active?.history.past.isNotEmpty ?? false;
  bool get canRedo => active?.history.future.isNotEmpty ?? false;
  PhotoDocument? _editedCacheDoc;
  Json? _editedCachePresent;
  bool _editedCacheValue = false;
  bool get edited {
    final doc = active;
    if (doc == null) return false;
    final present = doc.edit;
    if (identical(_editedCacheDoc, doc) && identical(_editedCachePresent, present)) {
      return _editedCacheValue;
    }
    final value = !sameEdit(present, resetOf(doc));
    _editedCacheDoc = doc;
    _editedCachePresent = present;
    _editedCacheValue = value;
    return value;
  }

  /// What Reset All Edits leaves of `doc`: a new photograph's edit on its film, and a scanned
  /// negative still read as one, on its roll's Scan Setup and measurement (`resetPhotoEdit`).
  Json resetOf(PhotoDocument doc) => resetPhotoEdit(
      blankEdit(doc.edit['stock'] as String?), doc.edit,
      separates: measuredCamera(doc.negativeScan), vogel: isVogelEngine);

  /// Told of each change to a photograph's history, so features follow edits (kept edits, Auto
  /// Adjust).
  final List<void Function(EditChange change)> editListeners = [];

  /// A photograph's history changed (`kind`: edit, undo, redo, goTo or replace) from `before`:
  /// the picture follows and the features are told. When `renderDelay` is given, the engine
  /// render is coalesced so rapid discrete steps (rotate / flip clicks) share one develop.
  void historyChanged(
    PhotoDocument doc,
    String kind,
    Json before, {
    bool restoring = false,
    Duration? renderDelay,
  }) {
    notifyListeners();
    if (renderDelay != null) {
      renderer?.scheduleDeferred(renderDelay);
    } else {
      renderer?.schedule(interactive: doc.history.group != null);
    }
    final change = EditChange(doc, kind, before, restoring: restoring);
    for (final listener in [...editListeners]) {
      listener(change);
    }
  }

  void showError(String message) => _set(() => error = message);

  /// Replaces the edit with a whole one (a paste, a preset, Load Edits), as one step.
  void restore(Json edit) {
    endEdit();
    error = null;
    patch(edit, restoring: true);
  }

  /// Changes the edit. Changes under one `group` (a slider being dragged) make one step.
  void patch(Json changes, {String? group, bool restoring = false, Duration? renderDelay}) {
    final doc = active;
    if (doc == null) return;
    final h = doc.history;
    final next = copyEdit(h.present)..addAll(changes);
    if (sameEdit(next, h.present)) return;
    if (group == null || h.group != group) {
      h.past.add(h.present);
      h.future.clear();
    }
    final before = h.present;
    h.present = next;
    h.group = group;
    historyChanged(doc, 'edit', before, restoring: restoring, renderDelay: renderDelay);
  }

  /// A change made in one step: a picker, a switch or a button.
  void change(Json changes, {Duration? renderDelay}) {
    endEdit();
    patch(changes, renderDelay: renderDelay);
  }

  /// Ends a grouped change (a slider let go), so the picture develops at full size.
  void endEdit() {
    final doc = active;
    if (doc == null || doc.history.group == null) return;
    doc.history.group = null;
    renderer?.schedule();
  }

  void setParam(String key, double value) =>
      patch({'params': {...(edit['params'] as Map), key: value}}, group: 'param-$key');

  /// Several adjustments moved together (the grade pad's two axes), as one step.
  void setParams(Map<String, double> values, String group) =>
      patch({'params': {...(edit['params'] as Map), ...values}}, group: group);

  void setProfile(String field, Object? value, {bool grouped = true}) {
    final profile = Map<String, dynamic>.from(edit['profile'] as Map);
    if (value == null) {
      profile.remove(field);
    } else {
      profile[field] = value;
      // Moving Paper Exposure turns the simulated printer on, so the slider responds without
      // first flipping Simulated Printer above it.
      if (field == 'printerExposure' && profile['printerEnabled'] != true) {
        profile['printerEnabled'] = true;
      }
    }
    // Reach sets the pair couplings, so explicit ones give way (profile-settings.js).
    if (field == 'couplerReach') {
      profile.remove('couplerRedGreen');
      profile.remove('couplerGreenBlue');
    }
    if (grouped) {
      patch({'profile': profile}, group: 'profile-$field');
    } else {
      change({'profile': profile});
    }
  }

  /// What choosing film `id` changes of the edit.
  Json _onStock(String? id) => {'stock': id, 'medium': mediumOnFilm(edit, stockById(id))};

  /// The shown photograph's edit on film `id`, to try.
  Json editOnStock(String? id) => copyEdit(edit)..addAll(_onStock(id));

  void chooseStock(String? id) {
    if (active == null) return;
    change(_onStock(id));
    // A negative's film is its whole roll's while the Negative panel says so.
    if (negatives.filmOnWholeRoll) negatives.filmOnRoll();
  }

  void undo() => _step(back: true);
  void redo() => _step(back: false);

  void _step({required bool back}) {
    final h = active?.history;
    if (h == null || (back ? h.past : h.future).isEmpty) return;
    final before = h.present;
    if (back) {
      h.future.insert(0, h.present);
      h.present = h.past.removeLast();
    } else {
      h.past.add(h.present);
      h.present = h.future.removeAt(0);
    }
    h.group = null;
    historyChanged(active!, back ? 'undo' : 'redo', before);
  }

  void resetEdit() {
    if (active != null) change(resetOf(active!));
  }

  void newGrainPattern() => change({'seed': math.Random().nextInt(0x7fffffff) + 1});

  /// Auto Adjust's mode on or off (auto_adjust.dart).
  void toggleAutoAdjust() => auto.toggle();

  // ── Workspace actions ─────────────────────────────────────────────────────────────────────

  void _set(VoidCallback update) {
    update();
    notifyListeners();
  }

  /// The stage a photograph opens on until one is chosen: its film's where it has a film, which
  /// for a scanned negative is its reading, and the light's where there is no film to set yet.
  Panel get startingPanel =>
      edit['stock'] != null || isNegative(edit) ? Panel.film : Panel.light;

  /// Whether a stage has been chosen since the editor opened: from then on the inspector stays
  /// on the one last chosen, photograph after photograph.
  bool _stageChosen = false;

  void setPanel(Panel next) {
    if (next == Panel.pipeline && !supportsPipelineStages) return;
    if (!next.isTool) _stageChosen = true;
    setPanelsHidden(false);
    _showPanel(next);
  }

  void _showPanel(Panel next) {
    if (next == panel && inspectorOpen) return;
    final leaving = panel;
    _set(() {
      if (!panel.isTool) _lastTab = panel;
      panel = next;
      inspectorOpen = true;
      // Another stage puts the films away. The compact layout's docks follow its rail.
      if (!layout.compact && next != Panel.film) filmOpen = false;
    });
    // A tool changes what the shown picture is developed with.
    if (leaving.isTool || next.isTool) renderer?.schedule();
  }

  Panel _lastTab = Panel.film;

  /// Opens a canvas tool, or closes it back to the stage it was opened from.
  void toggleTool(Panel tool) => panel == tool ? leaveTool() : setPanel(tool);

  /// Leaves a canvas tool for the stage it was opened from, as its Done does.
  void leaveTool() {
    if (panel.isTool) _showPanel(_lastTab);
  }

  /// The stage a canvas tool goes back to.
  Panel get toolReturnsTo => _lastTab;

  /// Whether the films and presets are on show: under the Film & Lab stage's card, in the sidebar,
  /// or in the compact layout's dock. A scanned negative's film is chosen in its reading.
  bool get filmsShown =>
      !panelsHidden &&
      !isNegative(edit) &&
      (filmsBeside
          ? active != null && sidebarOpen
          : filmOpen && (layout.compact || (inspectorOpen && panel == Panel.film)));

  /// Whether a scanned negative's folders are on show beside it.
  bool get foldersShown =>
      !panelsHidden && !layout.compact && isNegative(edit) && sidebarOpen;

  /// Whether the picture has the sidebar beside it.
  bool get sidebarShown => foldersShown || (filmsBeside && filmsShown);

  void toggleFilm() {
    _set(() => filmOpen = !filmOpen);
    // The preset rows' pictures develop in the background.
    if (filmOpen && presetsTab) renderer?.schedule();
  }

  void toggleSidebar() {
    _tried = null;
    _set(() => sidebarOpen = !sidebarOpen);
    renderer?.schedule();
  }

  /// Keeps the films and presets in the sidebar, or puts them back under the Film & Lab stage's
  /// card; either way they are on show there.
  void setFilmsBeside(bool value) {
    _tried = null;
    settings.set('filmsBeside', value);
    final photograph = active != null && !isNegative(edit);
    if (!value && photograph) setPanel(Panel.film);
    _set(() {
      filmOpen = !value && photograph;
      if (value && photograph) sidebarOpen = true;
    });
    renderer?.schedule();
  }

  /// Whether there is a photograph to clear the panels from, or panels to bring back. A phone's
  /// editor has none of them.
  bool get canHidePanels => !gallery.phone && (active != null || panelsHidden);

  /// Puts every panel away, or brings back those that were open.
  void setPanelsHidden(bool value) {
    if (value == panelsHidden) return;
    endEdit();
    _tried = null;
    _set(() => panelsHidden = value);
    // The films' and presets' pictures develop while they are on show.
    renderer?.schedule();
  }

  /// Shows or hides the photo strip, for the next visit too. While every panel is away it brings
  /// them back, the strip with them.
  void toggleStrip() {
    final shown = stripShown;
    settings.set('photoStrip', !shown);
    _set(() {});
    if (!shown) setPanelsHidden(false);
  }

  void toggleInspector() {
    _set(() => inspectorOpen = !inspectorOpen);
    // A tool shows its picture only while the inspector does.
    if (panel.isTool) renderer?.schedule();
  }

  void setPresetsTab(bool value) {
    _set(() => presetsTab = value);
    // The preset rows' pictures develop in the background.
    renderer?.schedule();
  }
  void setSearch(String value) => _set(() => search = value);
  void setFilmType(FilmType value) => _set(() => filmType = value);
  void dismissError() => _set(() => error = null);

  /// A feature's model (lib/model/<area>.dart) changed what the workspace shows.
  void notify() => notifyListeners();

  void setComparing(bool value) {
    if (comparing == value || active == null) return;
    _set(() => comparing = value);
  }

  /// Temporary toggle for side-by-side swipe comparison between Halide and Vogel.
  void toggleEngineCompare() {
    if (!canCompareEngines || active == null) return;
    _set(() {
      engineCompare = !engineCompare;
      error = null;
      if (engineCompare) comparing = false;
    });
    renderer?.schedule();
  }

  /// Moves the vertical swipe split between Halide (left) and Vogel (right), 0..1.
  void setEngineCompareSplit(double fraction) {
    final clamped = fraction.clamp(0.0, 1.0);
    if ((engineCompareSplit - clamped).abs() < 1e-4) return;
    _set(() => engineCompareSplit = clamped);
  }

  void toggleHistogram() {
    _set(() => histogramOpen = !histogramOpen);
    if (histogramOpen) renderer?.schedule();
  }

  // ── View ──────────────────────────────────────────────────────────────────────────────────

  double get scale => view.scale(photoSize);
  double get fitScale => view.fitScale(photoSize);
  double get displayZoom => view.displayZoom(photoSize);
  double get fitZoom => view.fitZoom(photoSize);
  bool get zoomed => view.zoom != null;

  /// The view moved: the picture follows at once, and develops for it once it stops moving,
  /// so a pinch or a window resize does not start a develop for every frame.
  Timer? _viewSettle;
  void _viewChanged() {
    viewMoves.moved();
    // The commands and their menus read only which end of its reach the zoom is at; the rest of
    // the window hears once the view is still, so a pinch rebuilds the canvas and not the panels.
    final reach = zoomReach;
    if (reach != _toldReach) {
      _toldReach = reach;
      notifyListeners();
    }
    _viewSettle?.cancel();
    _viewSettle = Timer(const Duration(milliseconds: 120), () {
      _viewSettle = null;
      notifyListeners();
      renderer?.schedule();
    });
  }

  /// Follows the view alone, on every step of a pinch, a scroll or a glide.
  final viewMoves = ViewMoves();

  /// The view's zoom against fit and the largest.
  String get zoomReach => !zoomed
      ? 'fit'
      : displayZoom >= ViewState.maxZoom * .999
          ? 'max'
          : 'zoomed';
  String _toldReach = 'fit';

  /// The canvas on show, which moves the view smoothly for a command.
  ViewGlide? viewGlide;

  /// Takes the canvas's size while it is being laid out, so the photograph is placed for it in
  /// the same frame, and tells the rest after the frame, which layout may not.
  void layOutViewer(ui.Size size, double dpr) {
    if (_setViewer(size, dpr)) {
      SchedulerBinding.instance.addPostFrameCallback((_) => _viewChanged());
    }
  }

  void updateViewer(ui.Size size, double dpr) {
    if (_setViewer(size, dpr)) _viewChanged();
  }

  bool _setViewer(ui.Size size, double dpr) {
    if (size == view.viewer && dpr == view.devicePixelRatio) return false;
    viewGlide?.stop();
    view
      ..viewer = size
      ..devicePixelRatio = dpr
      ..clampPan(photoSize);
    return true;
  }

  /// Whether a tool has the viewer showing the whole frame, fitted, with its handles over it:
  /// the crop, or a scanned negative's picture area.
  bool get framing => crop.showing || negatives.selectingArea;

  /// Magnifies to `value` around the viewer's centre, or fits the photograph when null.
  void setZoom(double? value) {
    // The crop tool shows the whole frame, fitted.
    if (value != null && framing) return;
    viewGlide?.stop();
    _moveView(_viewAt(value));
  }

  /// `setZoom` as a command does it, around `focal` (viewer coordinates) where given: the
  /// photograph glides there.
  void glideZoom(double? value, {ui.Offset? focal}) {
    if (value != null && framing) return;
    final end = _viewAt(value, focal: focal);
    if (viewGlide?.to(end) ?? false) return;
    _moveView(end);
  }

  /// The view magnified to `value` around `focal`, or fitted.
  ViewState _viewAt(double? value, {ui.Offset? focal}) {
    final end = view.copy();
    if (value == null) {
      return end
        ..zoom = null
        ..pan = ui.Offset.zero;
    }
    return end..zoomAround(photoSize, value, focal ?? view.viewer.center(ui.Offset.zero));
  }

  void _moveView(ViewState to) => moveView(to.zoom, to.pan);

  /// Puts the view at `zoom` and `pan`: a step of a glide.
  void moveView(double? zoom, ui.Offset pan) {
    view
      ..zoom = zoom
      ..pan = pan;
    _viewChanged();
  }

  /// Magnifies to `value`, keeping the point under `focal` (viewer coordinates) still.
  void zoomAround(double value, ui.Offset focal) {
    if (framing) return;
    viewGlide?.stop();
    view.zoomAround(photoSize, value, focal);
    _viewChanged();
  }

  void panBy(ui.Offset delta) {
    if (view.zoom == null) return;
    viewGlide?.stop();
    view
      ..pan += delta
      ..clampPan(photoSize);
    _viewChanged();
  }

  /// The magnification the next step is from: where a glide is going, not where it has got to.
  double get _steppedZoom => (viewGlide?.end ?? view).displayZoom(photoSize);

  void zoomIn() => glideZoom(
      ViewState.steps.firstWhere((s) => s > _steppedZoom * 1.001, orElse: () => ViewState.maxZoom));

  void zoomOut() {
    final next = ViewState.steps.lastWhere((s) => s < _steppedZoom * 0.999, orElse: () => fitZoom);
    glideZoom(next <= fitZoom ? null : next);
  }
}

/// A change to a photograph's history, as features are told of it.
class EditChange {
  const EditChange(this.doc, this.kind, this.before, {this.restoring = false});
  final PhotoDocument doc;

  /// edit, undo, redo, goTo or replace (a film the app chose, not a step to undo).
  final String kind;
  final Json before;

  /// A whole edit put in place: a paste, a preset, Load Edits.
  final bool restoring;
}

/// A photograph to open: its name, and its path where there is a file system, or its bytes.
class PhotoFile {
  PhotoFile(this.name, {this.path, this.read, this.negative = false, this.identity});
  final String name;
  final String? path;
  final Future<Uint8List> Function()? read;

  /// A scanned negative, imported as one (a library negatives folder).
  final bool negative;

  /// What the file's edit is kept under, where that is already known: the gallery's copy of a
  /// photograph opened before. Without a digest of its bytes (Android, and a movie anywhere) the
  /// engine knows a copy by its own date, as another file.
  final String? identity;
}
