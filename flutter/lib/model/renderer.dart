// What the engine develops, and when. One request is in flight at a time (the engine thread runs
// them in order), and only the newest edit waiting is developed next. A newer edit cancels a
// full-size develop in progress, but not a slider's draft: where a draft takes longer than the
// hand takes to move again (a phone's GPU), cancelling each would leave the picture still until
// the slider was let go.
//
//   1. preview  the whole photograph at the size it is shown (smaller while a slider moves)
//   2. detail   when magnified and settled, only the visible region at full resolution
//   3. background, while nothing else waits: the histogram, the film rows and the presets
//
// With a native presenter the develops go straight to the screen as frames; otherwise they come
// back as PNGs.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show TargetPlatform, ValueNotifier, defaultTargetPlatform;

import '../engine/engine.dart';
import '../engine/presenter.dart';
import 'catalogue.dart';
import 'crop_geometry.dart';
import 'document.dart';
import 'draft_pace.dart';
import 'edit.dart';
import 'histogram.dart';
import 'print_frame.dart' show framedSizeFromPlan, photographInFrame;
import 'view.dart';

/// What the renderer reads from the editor and tells it.
abstract interface class RenderHost {
  PhotoDocument? get active;
  ViewState get view;
  Json? stockById(String? id);
  List<Json> get stocks;

  /// Whether the developed picture's tones are drawn: by the Histogram panel, or behind the
  /// tone curve.
  bool get histogramShown;

  /// Temporary side-by-side Halide vs Vogel viewfinder comparison mode.
  bool get engineCompare;

  /// Active render engine ID (`halide` or `vogel`), included in preview and detail signatures (§4.6).
  String get activeRenderEngine;

  /// The film rows on screen ('' for Normal): only their pictures develop.
  Set<String> get shownFilmRows;

  /// The output media on screen, by medium id: only their pictures develop.
  Set<String> get shownMediumRows;

  /// Options the shown picture's develops carry beyond the edit (cropMode, stage, difference,
  /// showMask, printFrame); small pictures never carry them.
  Json renderOptions(PhotoDocument doc);

  /// The preset rows' edits, by preset id, while the Presets tab shows them.
  Map<String, Json> presetEdits(PhotoDocument doc);
  void rendered();
  void renderFailed(String message);
  void measured(HistogramData? histogram);
  void syncHdrState(Json answerJson);
}

class Renderer {
  Renderer({required this.engine, required this.catalogue, required this.host, this.presenter});

  final EngineConnection engine;
  final Catalogue catalogue;
  final RenderHost host;
  final NativePresenter? presenter;

  /// The edge a slider's develops are held to while it moves (~2x fewer pixels than full
  /// preview for 120fps drag responsiveness; snaps to full resolution on release).
  static const interactiveEdge = 860;

  /// A phone's: its GPU takes a film's develop at a quarter of the time with a quarter of the
  /// pixels, and a moving picture on a small screen shows the difference least.
  static const phoneInteractiveEdge = 600;

  /// How large a magnified photograph's drafts may be.
  final _pace = DraftPace(interactiveEdge);

  static bool get _phone => switch (defaultTargetPlatform) {
        TargetPlatform.android || TargetPlatform.iOS => true,
        _ => false,
      };
  static int get _draftEdge => _phone ? phoneInteractiveEdge : interactiveEdge;

  /// A glance's: larger than a slider's, since it stands alone until the full size comes.
  static const glanceEdge = 1600;

  /// The longest preview develop; past it the detail layer carries the resolution.
  static const maxPreviewEdge = 4096;

  bool _running = false;
  bool _foreground = false;
  bool _draft = false;
  bool _dirty = false;
  bool _interactive = false;
  bool _glancing = false;
  Timer? _background;
  Timer? _deferred;

  /// Set while a long call (an export) has the engine: a cancel would stop it, not a develop.
  bool holdCancel = false;

  /// Set while a movie plays or is scrubbed (video.dart): the background pictures wait. Its frames
  /// develop as drafts do, so the one in flight finishes and the newest time waits behind it.
  bool playing = false;

  /// Which photograph's frame each native layer holds now.
  final Map<String, int> _layerOwner = {};

  bool get busy => _running || _dirty;

  /// Reactive indicator of active render work (foreground or background) so the toolbar
  /// loader updates without rebuilding the full editor tree.
  final ValueNotifier<bool> working = ValueNotifier(false);

  /// Whether the picture on show is not yet the one asked for, at its full size.
  final ValueNotifier<bool> behind = ValueNotifier(false);

  void _syncWorking() {
    final active = _running || _dirty;
    if (working.value != active) working.value = active;
  }

  /// Rows came into view while the background was past the film rows.
  bool _moreShown = false;

  /// Film rows came into view: their pictures develop once nothing else waits.
  void developShown() {
    if (off || _dirty) return;
    if (_running) {
      _moreShown = true;
      return;
    }
    _background?.cancel();
    _background = Timer(const Duration(milliseconds: 100), _runBackground);
  }

  /// Foreground develops placed on screen so far, for timing checks.
  int developed = 0;

  /// The shown preview's develop answer (its size, time and backend), for the viewer's status.
  Json? lastPreview;

  /// Whether `layer` holds a frame of `doc`, so the viewer may draw it.
  bool shows(String layer, PhotoDocument doc) => _layerOwner[layer] == doc.handle;

  /// Whether a developed picture of `doc` can be drawn, be it of an older edit.
  bool hasPicture(PhotoDocument doc) => presenter != null
      ? doc.preview != null && shows('preview', doc)
      : doc.previewImage != null;

  /// Set where no picture is on show: the app hidden behind another app's panel
  /// (panel_session.dart), which asks for the pictures it shows itself. Nothing develops for
  /// the screen.
  bool off = false;

  /// Asks for the picture to follow the edit or the view. `interactive` while a control moves.
  /// With `glance`, a look at another film among many: a window so large that the picture takes a
  /// while shows it smaller first.
  void schedule({bool interactive = false, bool glance = false}) {
    _deferred?.cancel();
    _deferred = null;
    if (off) return;
    _interactive = interactive;
    _glancing = glance;
    _dirty = behind.value = true;
    _syncWorking();
    _background?.cancel();
    if (_running) {
      if ((!_foreground || !_draft) && !holdCancel) engine.cancel();
      return;
    }
    _run();
  }

  /// Coalesces rapid discrete orientation changes (rotate / flip clicks) into a single render
  /// once the burst settles, while the canvas animates immediately at 120 fps. If the edit
  /// returns to the already-rendered signature (e.g. double flip or full 360° turn), the
  /// subsequent preview check exits with zero GPU work.
  void scheduleDeferred(Duration delay) {
    if (off) return;
    _background?.cancel();
    _deferred?.cancel();
    _deferred = Timer(delay, () {
      _deferred = null;
      schedule();
    });
  }

  /// Cancels any pending coalesced render timer (e.g. on dispose or shutdown).
  void cancelDeferred() {
    _deferred?.cancel();
    _deferred = null;
  }

  Future<void> _run() async {
    _running = true;
    _syncWorking();
    try {
      while (_dirty) {
        _dirty = false;
        final doc = host.active;
        if (doc == null) break;
        final interactive = _interactive;
        _foreground = true;
        try {
          if (_glancing) {
            _glancing = false;
            if (presenter != null && _previewEdge(doc, false) > glanceEdge * 1.25) {
              await _preview(doc, true, glance: true);
              if (_dirty) continue;
            }
          }
          _draft = interactive;
          await _preview(doc, interactive);
          _draft = false;
          if (!_dirty && !interactive) await _detail(doc);
        } on FotufilmCancelled {
          // A newer request is waiting.
        } catch (e) {
          host.renderFailed('$e');
        } finally {
          _foreground = _draft = false;
        }
      }
    } finally {
      _running = behind.value = false;
      _syncWorking();
    }
    _background = Timer(const Duration(milliseconds: 110), _runBackground);
  }

  // ── Foreground ────────────────────────────────────────────────────────────────────────────

  int _previewEdge(PhotoDocument doc, bool interactive, {bool whole = false}) {
    // The picture delivered: cropped, or the crop tool's whole frame.
    final photo = developedSize(doc, host.renderOptions(doc));
    final long = math.max(photo.width, photo.height).round();
    final view = host.view;
    // The preview is the fitted picture; magnified, the detail layer carries the pixels. A
    // `whole` picture (a print frame's) has no detail layer, so its preview carries them.
    final scale = view.magnified(photo) && !whole ? view.fitScale(photo) : view.scale(photo);
    final (wPx, hPx) = view.pixelSize(photo, atScale: scale);
    final shown = math.max(wPx, hPx);
    final settled = math.min(long, math.min(maxPreviewEdge, math.max(256, shown)));
    if (!interactive) return settled;
    // Only a native presenter shows a draft without encoding it, so only there is a large one
    // quick; the preview keeps its own size elsewhere.
    if (presenter != null && !_phone && !whole && view.magnified(photo)) {
      final (w, h) = view.pixelSize(photo);
      return math.min(_pace.edge(photo.width, photo.height), math.min(long, math.max(w, h)));
    }
    return math.min(_draftEdge, settled);
  }

  /// The long edge the last playing frame took.
  int _playingEdge = 0;

  /// The long edge a playing movie develops at: Playback Quality's `limit`, and no more pixels than
  /// the screen shows of the picture. It keeps its size while the picture shrinks a little, as a
  /// panel opening beside it makes it, for each new size is prepared for.
  int _playEdge(PhotoDocument doc, int limit) {
    final photo = developedSize(doc, host.renderOptions(doc));
    final (w, h) = host.view.pixelSize(photo);
    final shown = math.min(limit, math.max(256, math.max(w, h)));
    if (shown > _playingEdge || shown < _playingEdge * .8) _playingEdge = shown;
    return math.min(limit, _playingEdge);
  }

  /// Resolves the exact pixel-snapped region on screen covered by the host's integer-cropped
  /// `detail` tile (`detailBounds = [u, v, uw, vh]`), avoiding sub-pixel shift or stretch.
  ui.Rect _detailDisplayRegion(
    EngineReply answer,
    ui.Size photo,
    double scale,
    ui.Rect fallback,
  ) {
    final raw = answer.json['detailBounds'];
    if (raw is List && raw.length == 4) {
      final u = (raw[0] as num?)?.toDouble();
      final v = (raw[1] as num?)?.toDouble();
      final uw = (raw[2] as num?)?.toDouble();
      final vh = (raw[3] as num?)?.toDouble();
      if (u != null &&
          v != null &&
          uw != null &&
          vh != null &&
          u.isFinite &&
          v.isFinite &&
          uw > 0 &&
          vh > 0) {
        final dpr = host.view.devicePixelRatio > 0 ? host.view.devicePixelRatio : 1.0;
        final (vpW, vpH) = host.view.pixelSize(photo, atScale: scale);
        final x0 = (u * vpW).round();
        final y0 = (v * vpH).round();
        final x1 = ((u + uw) * vpW).round();
        final y1 = ((v + vh) * vpH).round();
        if (x1 > x0 && y1 > y0) {
          return ui.Rect.fromLTRB(x0 / dpr, y0 / dpr, x1 / dpr, y1 / dpr);
        }
      }
    }
    return fallback;
  }

  Json _request(PhotoDocument doc, Json edit, {int? maxEdge, bool draft = false}) =>
      renderRequest(
        catalogue: catalogue,
        handle: doc.handle,
        edit: edit,
        stock: host.stockById(edit['stock'] as String?),
        maxEdge: maxEdge,
        draft: draft,
      );

  /// The edit a shown picture is developed with: the photograph's, or the one the options carry
  /// instead (the crop tool's, without the crop, or a film's being tried).
  static Json _editShown(PhotoDocument doc, Json options) => (options['edit'] as Json?) ?? doc.edit;

  /// What a shown picture is developed from: that edit, the active engine, and the view's other
  /// options.
  String _signature(PhotoDocument doc, Json options) {
    final others = Json.of(options)..remove('edit');
    return '${host.activeRenderEngine}|${jsonEncode(_editShown(doc, options))}'
        '${others.isEmpty ? '' : jsonEncode(others)}';
  }

  /// What `doc` shows once its edit is developed, for a frame's `signature` to be held against.
  String signatureOf(PhotoDocument doc) => _signature(doc, host.renderOptions(doc));

  /// Whether the picture on show is `doc` as its edit prints it: not another photograph's, nor
  /// the undeveloped picture it came with.
  bool showsDeveloped(PhotoDocument doc) => presenter != null
      ? shows('preview', doc) && doc.preview?.signature == signatureOf(doc)
      : doc.previewImage != null && doc.previewSignature == signatureOf(doc);

  /// The presenter's scope: frames for the crop tool, a stage, or another orientation never
  /// auto-swap behind Dart's back before layout and spring transforms rebase together.
  static String _scope(PhotoDocument doc, Json options) {
    final edit = _editShown(doc, options);
    final rot = (((edit['rotation'] as num?) ?? 0).toInt() % 4 + 4) % 4;
    final flip = edit['flip'] == true ? 1 : 0;
    return 'photo:${doc.handle}|${options['cropMode'] == true ? 'crop' : 'photo'}|${options['stage'] ?? ''}|o$rot$flip';
  }

  Future<void> _preview(PhotoDocument doc, bool interactive, {bool glance = false}) async {
    final options = host.renderOptions(doc);
    final signature = _signature(doc, options);
    if (!interactive) _pace.settle();
    final whole = options.containsKey('printFrame');
    final edge =
        glance ? glanceEdge : _previewEdge(doc, interactive, whole: whole);
    final effectiveEdit = _editShown(doc, options);
    final shown = _Shown(
      developedSize(doc, options),
      options['cropMode'] == true,
      ((effectiveEdit['rotation'] as num?) ?? 0).toInt() % 4,
      effectiveEdit['flip'] == true,
    );
    if (host.engineCompare) {
      await _previewEngineCompare(doc, interactive, options, signature, edge, shown);
      return;
    }
    final presenter = this.presenter;
    if (presenter != null) {
      final current = doc.preview;
      if (!interactive && current != null && current.signature == signature &&
          math.max(current.width, current.height) == edge && shows('preview', doc)) {
        return;
      }
      final request = {
        ..._request(doc, effectiveEdit, maxEdge: edge, draft: interactive),
        ...options,
        if (options['maxEdge'] case final int limit) 'maxEdge': _playEdge(doc, limit),
      };
      final answer = await engine.call('render', {
        ...request,
        // A playing movie may leave its original out (video.dart).
        'original': options['original'] ?? true,
        'present': {'slot': 'preview', 'scope': _scope(doc, options)},
      });
      doc..shownRequest = request..shownAnswer = answer.json;
      if (answer.json case {'width': final int w, 'height': final int h, 'elapsed': final num ms}
          when interactive && !glance) {
        _pace.note(w, h, ms.toDouble());
      }
      await _place(doc, answer, 'preview', signature, shown: shown);
    } else {
      if (!interactive && doc.previewSignature == signature && doc.previewEdge == edge) return;
      // A native engine plays a movie here as it does for a presenter: no larger than it is shown,
      // its original only while comparing, and as pixels, which need no PNG around each frame.
      final plays = engine.opensPaths && options['previewQuality'] == 'playback';
      final request = {
        ..._request(doc, effectiveEdit, maxEdge: edge, draft: interactive),
        ...options,
        if (plays)
          if (options['maxEdge'] case final int limit) 'maxEdge': _playEdge(doc, limit),
      };
      final answer = await engine.call('render', {
        ...request,
        'original': !plays || options['original'] != false,
        if (plays) 'pixels': 'rgba8',
        if (doc.originalKey != null) 'haveOriginal': doc.originalKey,
      });
      doc..shownRequest = request..shownAnswer = answer.json;
      final preview = answer.bytes('preview');
      if (preview != null) {
        final fmt = answer.json['previewFormat'] as String?;
        final w = (answer.json['width'] as num?)?.toInt();
        final h = (answer.json['height'] as num?)?.toInt();
        if (fmt == 'rgba8' && w != null && h != null && preview.length >= w * h * 4) {
          doc
            ..previewRgba = preview
            ..previewRgbaWidth = w
            ..previewRgbaHeight = h;
        } else {
          doc
            ..previewRgba = null
            ..previewRgbaWidth = 0
            ..previewRgbaHeight = 0;
        }
        doc.previewImage = await decodeImagePayload(
          preview,
          format: fmt,
          width: w,
          height: h,
        );
      }
      final original = answer.bytes('original');
      if (original != null) {
        doc.originalImage = await decodeImagePayload(
          original,
          format: answer.json['originalFormat'] as String?,
          width: (answer.json['originalWidth'] as num?)?.toInt(),
          height: (answer.json['originalHeight'] as num?)?.toInt(),
        );
      }
      doc.originalKey = answer.json['originalKey'] as String? ?? doc.originalKey;
      if (doc.detailImageSignature != signature) {
        doc
          ..detailImage = null
          ..detailImageRegion = null
          ..detailImageDisplayRegion = null
          ..detailImageScale = null
          ..detailImageSignature = null;
      }
      shown.apply(doc, answer.json);
      doc.previewSignature = interactive ? null : signature;
      doc.previewEdge = interactive ? 0 : edge;
      lastPreview = answer.json;
      developed++;
      host.syncHdrState(answer.json);
      host.rendered();
    }
  }

  /// The visible region of a magnified photograph at the screen's own resolution.
  Future<void> _detail(PhotoDocument doc) async {
    final presenter = this.presenter;
    final view = host.view;
    final photo = developedSize(doc, host.renderOptions(doc));
    if (host.engineCompare) {
      await _detailEngineCompare(doc, photo);
      return;
    }
    // The engine frames only a whole picture, never a region of it.
    if (!view.magnified(photo) || host.renderOptions(doc).containsKey('printFrame')) {
      doc.detail = null;
      if (doc.detailImage != null) {
        doc
          ..detailImage = null
          ..detailImageRegion = null
          ..detailImageDisplayRegion = null
          ..detailImageScale = null
          ..detailImageSignature = null;
        host.rendered();
      }
      return;
    }
    final scale = view.scale(photo);
    final region = view.visibleRegion(photo);
    if (region.isEmpty) return;
    final dpr = view.devicePixelRatio;
    final options = host.renderOptions(doc);
    final signature = _signature(doc, options);
    if (presenter == null) {
      if (doc.detailImage != null &&
          doc.detailImageSignature == signature &&
          doc.detailImageScale == scale &&
          doc.detailImageRegion == region) {
        return;
      }
      final (vpW, vpH) = view.pixelSize(photo, atScale: scale);
      final px = _PixelRect(region.left * dpr, region.top * dpr, region.width * dpr, region.height * dpr);
      final answer = await engine.call('render', {
        ..._request(doc, _editShown(doc, options)),
        ...options,
        'original': false,
        'viewport': {
          'width': vpW,
          'height': vpH,
          'region': {'x': px.x, 'y': px.y, 'width': px.width, 'height': px.height},
        },
      });
      final bytes = answer.bytes('preview');
      if (bytes != null) {
        doc
          ..detailImage = await decodeImagePayload(
            bytes,
            format: answer.json['previewFormat'] as String?,
            width: (answer.json['width'] as num?)?.toInt(),
            height: (answer.json['height'] as num?)?.toInt(),
          )
          ..detailImageSignature = signature
          ..detailImageScale = scale
          ..detailImageRegion = region
          ..detailImageDisplayRegion = _detailDisplayRegion(answer, photo, scale, region);
        host.rendered();
      }
      return;
    }
    final current = doc.detail;
    if (current != null && current.signature == signature && current.scale == scale &&
        current.region == region && shows('detail', doc)) {
      return;
    }
    final (vpW, vpH) = view.pixelSize(photo, atScale: scale);
    final px = _PixelRect(region.left * dpr, region.top * dpr, region.width * dpr, region.height * dpr);
    final answer = await engine.call('render', {
      ..._request(doc, _editShown(doc, options)),
      ...options,
      'original': true,
      'viewport': {
        'width': vpW,
        'height': vpH,
        'region': {'x': px.x, 'y': px.y, 'width': px.width, 'height': px.height},
      },
      'present': {'slot': 'detail', 'scope': '${_scope(doc, options)}|$region@$scale'},
    });
    final displayRegion = _detailDisplayRegion(answer, photo, scale, region);
    await _place(doc, answer, 'detail', signature,
        region: region, displayRegion: displayRegion, scale: scale);
  }

  /// Shows a presented frame and its original, then lays the frame out. When a preview frame's
  /// orientation or size changed on an already-shown photograph, stage it so [PhotoCanvas] commits
  /// the Metal swap inside Flutter's exact `CATransaction` (zero 1-frame settle flash).
  Future<void> _place(PhotoDocument doc, EngineReply answer, String layer, String signature,
      {ui.Rect? region, ui.Rect? displayRegion, double? scale, _Shown? shown}) async {
    final presented = answer.json['presented'] as Map?;
    if (presented == null) return;
    final frame = (presented['frame'] as num).toInt();
    final original = (presented['original'] as num?)?.toInt() ?? 0;
    final syncWithLayout = layer == 'preview' &&
        shown != null &&
        doc.shownSize != null &&
        shows('preview', doc) &&
        (doc.shownRotation != shown.rotation ||
            doc.shownFlip != shown.flip ||
            doc.shownSize != shown.size);
    if (syncWithLayout) {
      await presenter!.stage(frame, original: original);
      doc.pendingPreviewSyncFrame = frame;
    } else {
      if (layer == 'preview') doc.pendingPreviewSyncFrame = null;
      await presenter!.show(frame, original: original);
    }
    _layerOwner[layer] = doc.handle;
    if (original != 0) _layerOwner['$layer.original'] = doc.handle;
    final placed = PresentedFrame(
      id: frame,
      signature: signature,
      width: (answer.json['width'] as num).toInt(),
      height: (answer.json['height'] as num).toInt(),
      region: region,
      displayRegion: displayRegion,
      scale: scale,
    );
    if (layer == 'preview') {
      lastPreview = answer.json;
      doc.preview = placed;
      shown?.apply(doc, answer.json);
      host.syncHdrState(answer.json);
    } else {
      doc.detail = placed;
    }
    developed++;
    host.rendered();
  }

  /// Temporary dual-engine preview render (Halide left, Vogel right) with no silent fallback.
  Future<void> _previewEngineCompare(
    PhotoDocument doc,
    bool interactive,
    Json options,
    String signature,
    int edge,
    _Shown shown,
  ) async {
    if (!interactive &&
        doc.compareSignature == signature &&
        doc.compareEdge == edge &&
        doc.compareHalideImage != null &&
        doc.compareVogelImage != null) {
      return;
    }
    final request = {..._request(doc, _editShown(doc, options), maxEdge: edge, draft: interactive), ...options};
    final halideAnswer = await engine.call('render', {
      ...request,
      'renderEngine': 'halide',
      'original': true,
      if (doc.originalKey != null) 'haveOriginal': doc.originalKey,
    });
    final halideBytes = halideAnswer.bytes('preview');
    final halideImage = halideBytes != null ? await decodePng(halideBytes) : null;
    final original = halideAnswer.bytes('original');
    if (original != null) doc.originalImage = await decodePng(original);
    doc.originalKey = halideAnswer.json['originalKey'] as String? ?? doc.originalKey;
    doc.compareHalideMs = (halideAnswer.json['renderMilliseconds'] as num?)?.toDouble();
    if (halideImage != null) doc.compareHalideImage = halideImage;

    // Render Vogel strictly without fallback; clear stale Vogel frame on error so differences are honest.
    final EngineReply vogelAnswer;
    try {
      vogelAnswer = await engine.call('render', {
        ...request,
        'renderEngine': 'vogel',
        'original': true,
        if (doc.originalKey != null) 'haveOriginal': doc.originalKey,
      });
    } catch (_) {
      doc.compareVogelImage = null;
      doc.compareVogelMs = null;
      doc.compareSignature = null;
      rethrow;
    }
    final vogelBytes = vogelAnswer.bytes('preview');
    final vogelImage = vogelBytes != null ? await decodePng(vogelBytes) : null;
    doc.compareVogelMs = (vogelAnswer.json['renderMilliseconds'] as num?)?.toDouble();
    if (vogelImage != null) doc.compareVogelImage = vogelImage;

    doc
      ..shownRequest = request
      ..shownAnswer = vogelAnswer.json
      ..compareSignature = interactive ? null : signature
      ..compareEdge = interactive ? 0 : edge;
    if (doc.compareDetailSignature != signature) {
      doc
        ..compareHalideDetailImage = null
        ..compareVogelDetailImage = null
        ..compareDetailSignature = null
        ..compareDetailRegion = null
        ..compareDetailScale = null;
    }
    shown.apply(doc, vogelAnswer.json);
    lastPreview = vogelAnswer.json;
    developed++;
    host.rendered();
  }

  /// Temporary dual-engine magnified viewport render so 100%-400% swipe stays pixel-sharp.
  Future<void> _detailEngineCompare(PhotoDocument doc, ui.Size photo) async {
    final view = host.view;
    final options = host.renderOptions(doc);
    if (!view.magnified(photo) || options.containsKey('printFrame')) {
      if (doc.compareHalideDetailImage != null || doc.compareVogelDetailImage != null) {
        doc
          ..compareHalideDetailImage = null
          ..compareVogelDetailImage = null
          ..compareDetailSignature = null
          ..compareDetailRegion = null
          ..compareDetailScale = null;
        host.rendered();
      }
      return;
    }
    final scale = view.scale(photo);
    final region = view.visibleRegion(photo);
    if (region.isEmpty) return;
    final dpr = view.devicePixelRatio;
    final signature = _signature(doc, options);
    if (doc.compareDetailSignature == signature &&
        doc.compareDetailScale == scale &&
        doc.compareDetailRegion == region &&
        doc.compareHalideDetailImage != null &&
        doc.compareVogelDetailImage != null) {
      return;
    }
    final px = _PixelRect(region.left * dpr, region.top * dpr, region.width * dpr, region.height * dpr);
    final baseRequest = {
      ..._request(doc, _editShown(doc, options)),
      ...options,
      'original': true,
      if (doc.originalKey != null) 'haveOriginal': doc.originalKey,
      'viewport': {
        'width': (photo.width * scale * dpr).round(),
        'height': (photo.height * scale * dpr).round(),
        'region': {'x': px.x, 'y': px.y, 'width': px.width, 'height': px.height},
      },
    };
    final halideAnswer = await engine.call('render', {...baseRequest, 'renderEngine': 'halide'});
    final halideBytes = halideAnswer.bytes('preview');
    final halideImage = halideBytes != null ? await decodePng(halideBytes) : null;
    final vogelAnswer = await engine.call('render', {...baseRequest, 'renderEngine': 'vogel'});
    final vogelBytes = vogelAnswer.bytes('preview');
    final vogelImage = vogelBytes != null ? await decodePng(vogelBytes) : null;
    if (halideImage != null && vogelImage != null) {
      doc
        ..compareHalideDetailImage = halideImage
        ..compareVogelDetailImage = vogelImage
        ..compareDetailSignature = signature
        ..compareDetailRegion = region
        ..compareDetailScale = scale;
      host.rendered();
    }
  }

  // ── Background ────────────────────────────────────────────────────────────────────────────

  Future<void> _runBackground() async {
    final doc = host.active;
    if (doc == null || _running || playing) return;
    _running = true;
    _syncWorking();
    _moreShown = false;
    try {
      if (host.histogramShown) {
        await _histogram(doc);
      } else {
        // Nothing draws it: what shows it next waits for the tones of the picture then shown.
        host.measured(null);
      }
      // A slider held still has its picture measured; the small pictures wait until it is let go.
      if (doc.history.group == null) {
        await _presetThumbnails(doc);
        await _filmThumbnails(doc);
        await _mediumThumbnails(doc);
      }
    } catch (_) {
      // Small pictures are a convenience; the next settle tries again.
    } finally {
      _running = false;
      _syncWorking();
    }
    if (_dirty) {
      _run();
    } else if (_moreShown) {
      developShown();
    }
  }

  bool _stale(PhotoDocument doc) => _dirty || host.active != doc;

  Future<void> _histogram(PhotoDocument doc) async {
    // Prefer the engine's GPU 384-bin extended-linear float SDR+HDR histogram + clipping counters.
    if (!host.engineCompare) {
      try {
        final answer = await engine.call('hdrHistogram');
        final bins = answer.bytes('bins');
        if (bins != null) {
          final parsed = HistogramData.fromHostHdrHistogram(answer.json, bins);
          if (parsed != null) {
            host.measured(parsed);
            return;
          }
        }
      } catch (_) {
        // Older/web fallback engines without `hdrHistogram` fall through to pixel sampling.
      }
    }
    // The tones are the photograph's alone, as the engine measures them, whatever frames it.
    final part = photographInFrame(doc.shownAnswer?['framePlan'] as Map?);
    if (!host.engineCompare && presenter == null && doc.previewRgba != null) {
      host.measured(HistogramData.measureRgba(
        doc.previewRgba!,
        doc.previewRgbaWidth,
        doc.previewRgbaHeight,
        displayP3: engine.picturesAreDisplayP3,
        part: part,
      ));
      return;
    }
    ui.Image? image;
    if (host.engineCompare && doc.compareVogelImage != null) {
      image = doc.compareVogelImage;
    } else if (presenter != null) {
      final answer = await engine.call('presentedImage');
      final bytes = answer.bytes('preview');
      if (bytes != null) image = await decodePng(bytes);
    } else {
      image = doc.previewImage;
    }
    if (image != null) {
      host.measured(
          await HistogramData.measure(image, displayP3: engine.picturesAreDisplayP3, part: part));
    }
  }

  /// Each film row on screen: the photograph on that film, without grain or halation. Rows out
  /// of view wait until they scroll in; the set is read again after each picture, so rows that
  /// came into view meanwhile are not missed.
  Future<void> _filmThumbnails(PhotoDocument doc) async {
    final set = doc.filmThumbnails;
    final base = Map<String, dynamic>.of(doc.edit)..remove('stock');
    set.renew(jsonEncode(base));
    // '' is Normal, the row without a film. A negative is read only as a film that has a
    // negative.
    final negative = doc.edit['negative'] != null;
    final keys = [
      '',
      for (final s in host.stocks)
        if (!negative || s['readsNegative'] == true) s['id'] as String,
    ];
    while (!_stale(doc)) {
      final shown = host.shownFilmRows;
      final key = keys.where((k) => shown.contains(k) && !set.fresh.contains(k)).firstOrNull;
      if (key == null) return;
      await _thumbnail(doc, set, key, thumbnailEdit(doc.edit, key.isEmpty ? null : key), 160);
    }
  }

  /// Each output medium on screen: the photograph on its film, printed on that medium.
  Future<void> _mediumThumbnails(PhotoDocument doc) async {
    final set = doc.mediumThumbnails;
    set.renew(jsonEncode(Map<String, dynamic>.of(doc.edit)
      ..remove('medium')
      ..remove('mediumFollowsFilm')));
    while (!_stale(doc)) {
      final key = host.shownMediumRows.where((k) => !set.fresh.contains(k)).firstOrNull;
      if (key == null) return;
      final edit = thumbnailEdit(doc.edit, doc.edit['stock'] as String?)
        ..['medium'] = key
        ..['mediumFollowsFilm'] = false;
      await _thumbnail(doc, set, key, edit, 160);
    }
  }

  /// Each preset row: the photograph with the preset pasted on, without grain or halation.
  Future<void> _presetThumbnails(PhotoDocument doc) async {
    final edits = host.presetEdits(doc);
    if (edits.isEmpty) return;
    final set = doc.presetThumbnails;
    set.renew(jsonEncode(doc.edit));
    for (final MapEntry(:key, :value) in edits.entries) {
      if (_stale(doc)) return;
      if (set.fresh.contains(key)) continue;
      await _thumbnail(doc, set, key, thumbnailEdit(value, value['stock'] as String?), 160);
    }
  }

  // A quarter of the frame each way, from the middle.
  Future<void> _thumbnail(
      PhotoDocument doc, ThumbnailSet set, String key, Json edit, int maxEdge) async {
    try {
      final answer = await engine.call('render', {
        ..._request(doc, edit, maxEdge: maxEdge, draft: true),
        'original': false,
      });
      final bytes = answer.bytes('preview');
      if (bytes != null) {
        set.put(
          key,
          await decodeImagePayload(
            bytes,
            format: answer.json['previewFormat'] as String?,
            width: (answer.json['width'] as num?)?.toInt(),
            height: (answer.json['height'] as num?)?.toInt(),
          ),
        );
      }
      host.rendered();
    } on FotufilmCancelled {
      // The shown picture came first: the row develops after it.
      rethrow;
    } catch (_) {
      // The row keeps what it showed.
    }
    set.fresh.add(key);
  }
}

/// What a preview is of, noted when it is asked for and put on the document once it shows.
class _Shown {
  const _Shown(this.size, this.uncropped, this.rotation, this.flip);
  final ui.Size size;
  final bool uncropped;
  final int rotation;
  final bool flip;

  void apply(PhotoDocument doc, [Json? answer]) {
    doc.shownSize = size;
    doc.shownUncropped = uncropped;
    doc.shownRotation = rotation;
    doc.shownFlip = flip;
    doc.shownFramedSize = framedSizeFromPlan(answer?['framePlan'] as Json?, size);
  }
}

class _PixelRect {
  _PixelRect(double x, double y, double width, double height)
      : x = x.floor(),
        y = y.floor(),
        width = width.ceil(),
        height = height.ceil();
  final int x, y, width, height;
}

/// Decodes a render payload: direct zero-PNG RGBA8 upload when the browser engine supplies raw
/// pixels (`format == 'rgba8'`), falling back to PNG decoding for native hosts / print frames.
Future<ui.Image> decodeImagePayload(
  Uint8List bytes, {
  String? format,
  int? width,
  int? height,
}) {
  if (format == 'rgba8' &&
      width != null &&
      height != null &&
      width > 0 &&
      height > 0 &&
      bytes.length >= width * height * 4) {
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      bytes,
      width,
      height,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );
    return completer.future;
  }
  return decodePng(bytes);
}

Future<ui.Image> decodePng(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  codec.dispose();
  return frame.image;
}
